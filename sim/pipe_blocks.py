"""One lane of a 128b/130b PIPE partner (Base 5.0 sections 4.2.2 and 4.2.4)."""


class BlockCodec:
    SEEDS = (0x1dbfbc, 0x0607bb, 0x1ec760, 0x18c0db, 0x010f12, 0x19cfc9, 0x0277ce, 0x1bb807)

    def __init__(self, speed, precode, lane):
        self.seed = self.SEEDS[lane % 8]
        self.speed = speed
        self.precode = speed == 5 and precode
        self.previous = 1
        self.position = 0
        self.sds_pattern = b"\xe1" + bytes([0x87 if speed == 5 else 0x55])*15
        self.skp = 0x99 if speed == 5 else 0xaa
        run = 1 << (speed-3)
        self.idle_exit = (bytes(run) + b"\xff"*run)*(8//run)
        self.register = self.seed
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

    def line(self, value, width, receive):
        # §4.2.2.5. Encode with prefix XOR in powers of two, decode from
        # adjacent wire bits. Bit 0 is always first on the wire.
        if not self.precode:
            return value
        if receive:
            result = value ^ (value << 1 | self.previous)
            self.previous = value >> (width-1)
        else:
            result = value ^ self.previous
            shift = 1
            while shift < width:
                result ^= result << shift
                shift *= 2
            self.previous = (result >> (width-1)) & 1
        return result & ((1 << width)-1)

    def train(self, packet, receive=False):
        identifier = {0x1e: 0x4a, 0x2d: 0x45}[packet[0]]
        mask = self.mask(16)
        self.previous = 1
        result = bytearray()
        for i, byte in enumerate(packet):
            if i == 12:
                # Running disparity at the end of symbol 11 determines
                # which, if any, of 14 and 15 bypass scrambling.
                tail = (0x20, 0x08) if self.balance > 0 else (0xdf, 0xf7)
                disparity = abs(self.balance)
            value = byte
            if i >= 14 and disparity > (31 if i == 14 else 15):
                if receive:
                    assert byte == tail[i-14], ("DC balance", i, packet.hex())
                    value = identifier
                else:
                    value = tail[i-14]
            elif i:
                value = (self.line(byte, 8, True) ^ mask[i] if receive
                         else self.line(byte ^ mask[i], 8, False))
            result.append(value)
            wire = byte if receive else value
            self.balance = min(511, max(-511, self.balance + 2*wire.bit_count()-8))
        self.data = False
        return bytes(result)

    def exit(self):
        if self.data:
            self.balance = 0
        self.register = self.seed
        self.data = False
        return self.idle_exit

    def sds(self):
        self.mask(16)
        self.parity = 0
        return self.sds_pattern

    def word(self, data, receive=False, symbols=4):
        if not self.position:
            self.previous = 1
        self.position = (self.position+symbols) % 16
        mask = int.from_bytes(self.mask(symbols), "little")
        width = 8*symbols
        scrambled = self.line(data, width, True) if receive else data ^ mask
        self.parity ^= scrambled.bit_count() & 1
        self.data = True
        return scrambled ^ mask if receive else self.line(scrambled, width, False)

    def skip(self, control=False, margin=0x9c38):
        upper = self.parity if self.data else 1 ^ (self.register >> 22)
        self.data = False
        if control:
            # Base 5.0 section 4.2.7.2. Divide d(x) * x^5 by x^5 + x^2 + 1.
            bits = margin & 0x7f | (margin >> 8) << 7
            crc = bits << 5
            for bit in range(14, -1, -1):
                if crc & (32 << bit):
                    crc ^= 0x25 << bit
            parity = (bits.bit_count() + crc.bit_count()) & 1
            tail = bytes([0x78, crc | self.parity*0xe0, margin & 127 | parity << 7, margin >> 8])
        else:
            tail = b"\xe1" + (upper << 23 | self.register).to_bytes(3, "big")
        if control or self.speed == 3:
            self.parity = 0
        return bytes([self.skp])*12 + tail
