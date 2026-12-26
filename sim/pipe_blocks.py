"""One lane of a 128b/130b PIPE partner (Base 5.0 sections 4.2.2 and 4.2.4)."""


class BlockCodec:
    SEED = 0x1dbfbc  # Lane 0
    SDS = b"\xe1" + b"\x55"*15

    def __init__(self, speed):
        self.speed = speed
        run = 1 << (speed-3)
        self.idle_exit = (bytes(run) + b"\xff"*run)*(8//run)
        self.register = self.SEED
        self.balance = self.parity = 0
        self.data = False

    def mask(self, count):
        # Polynomial long division in GF(2). The serialized quotient gives
        # the mask and the remainder is the state advertised in a SKP.
        result = bytearray()
        for _ in range(count):
            dividend = self.register << 8
            byte = 0
            for i in range(8):
                if dividend & (1 << (30-i)):
                    byte |= 1 << i
                    dividend ^= 0xa10125 << (7-i)
            self.register = dividend
            result.append(byte)
        return result

    def train(self, packet, receive=False):
        identifier = {0x1e: 0x4a, 0x2d: 0x45}[packet[0]]
        mask = self.mask(16)
        mask[0] = 0
        result = bytearray()
        for i, byte in enumerate(packet):
            if i == 12:
                # Running disparity at the end of symbol 11 determines
                # which, if any, of 14 and 15 bypass scrambling.
                tail = (0x20, 0x08) if self.balance > 0 else (0xdf, 0xf7)
                disparity = abs(self.balance)
            value = byte ^ mask[i]
            if i >= 14 and disparity > (31 if i == 14 else 15):
                if receive:
                    assert byte == tail[i-14], ("DC balance", i, packet.hex())
                    value = identifier
                else:
                    value = tail[i-14]
            result.append(value)
            wire = byte if receive else value
            self.balance = min(511, max(-511, self.balance + 2*wire.bit_count()-8))
        self.data = False
        return bytes(result)

    def exit(self):
        if self.data:
            self.balance = 0
        self.register = self.SEED
        self.data = False
        return self.idle_exit

    def sds(self):
        self.mask(16)
        self.parity = 0
        return self.SDS

    def word(self, data, receive=False):
        result = data ^ int.from_bytes(self.mask(4), "little")
        self.parity ^= (data if receive else result).bit_count() & 1
        self.data = True
        return result

    def skip(self, control=False):
        upper = self.parity if self.data else 1 ^ (self.register >> 22)
        self.data = False
        if control:
            # No Command (Base 5.0, §4.2.13): CRC=19h, even margin parity=0.
            tail = bytes([0x78, 0x19 | self.parity*0xe0, 0x38, 0x9c])
        else:
            tail = b"\xe1" + (upper << 23 | self.register).to_bytes(3, "big")
        if control or self.speed == 3:
            self.parity = 0
        return b"\xaa"*12 + tail
