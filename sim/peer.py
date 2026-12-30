"""Exercise either controller role with an independent link partner."""
from collections import deque
from itertools import product
from pathlib import Path
from threading import Timer
import argparse
import asyncio
import os
import subprocess
import zlib

from host_probe import Host
from pipe_blocks import BlockCodec
from cocotbext.pcie.core.dllp import Dllp, DllpType as D, crc16
from cocotbext.pcie.core.tlp import Tlp, TlpType as T, PcieId, CplStatus, TlpAttr

ROOT = PcieId(0, 1, 0)
EP = PcieId(2, 0, 0)
BASE = 0x1_90000000
SDP = b"\xf0\xac"


def stp(length, seq):
    # Base 5.0 section 4.2.2.3.1. Frame CRC covers the DW count.
    crc = sum(((length & m).bit_count() & 1) << i
              for i, m in enumerate((0x4D7, 0x6BC, 0x35E, 0x1AF)))
    parity = (length & 0x765).bit_count() & 1
    assert (length.bit_count() + crc.bit_count() + parity) % 2 == 0
    return bytes([(length << 4 | 15) & 255, length >> 4 | parity << 7,
                  crc << 4 | seq >> 8, seq & 255])


def digest_body(packet, td=True, tail=True, flip=False):
    body = bytearray(packet.pack())
    if td:
        body[2] |= 0x80
    if tail:
        invariant = body.copy()
        invariant[0] |= 1
        invariant[2] |= 0x40
        body.extend((zlib.crc32(invariant) ^ flip).to_bytes(4, "little"))
    return body


def frame(packet, seq, legacy, nullify=False):
    number = seq.to_bytes(2, "big")
    crc = zlib.crc32(number + packet) ^ (0xffffffff if nullify else 0)
    trailer = crc.to_bytes(4, "little")
    if legacy:
        return b"\xfb" + number + packet + trailer + (b"\xfe" if nullify else b"\xfd")
    return stp(len(packet) // 4 + 2, seq) + packet + trailer + (b"\xc0"*4 if nullify else b"")


def command(op, address, data=0, target=EP, words=1):
    return (op << 38 | (words-1) << 42 | address << 48 |
            data << 112 | int(target) << 144)


class Message(Tlp):
    """Expected no-data messages, keyed by Fmt/Type (Base 5.0 §2.2.8)."""
    headers = {0x30: (T.MSG_TO_RC, EP, None),   # ERR_COR, ERR_NONFATAL, ERR_FATAL
               0x33: (T.MSG_BCAST, ROOT, 0x19), # PME_Turn_Off
               0x35: (T.MSG_GATHER, EP, 0x1b)}  # PME_TO_Ack

    def __init__(self, route, code=None):
        super().__init__()
        self.route = route
        self.fmt_type, self.requester_id, self.code = self.headers[route]
        if self.code is None:
            assert code in (0x30, 0x31, 0x33)
            self.code = code

    def pack(self):
        # The external TLP codec has no Message header serializer.
        return (bytes([self.route, 0, 0, 0]) + int(self.requester_id).to_bytes(2, "big") +
                bytes([0, self.code]) + bytes(8))


class Link:
    def __init__(self, process, gen, payload, dlf):
        self.payload = payload
        self.dlf = dlf
        self.scale_code = int(dlf == "scaled")
        self.pd_scale = 4 if self.scale_code and payload == 4096 else 1
        self.proc = process
        self.legacy = gen < 3
        self.offset = 0
        self.seq = self.dut_seq = 0
        self.captured_id = PcieId(0)
        self.buf = bytearray()
        self.dllps = []
        self.tlps = deque()
        self.bad = self.writes = self.expected_fault = 0
        self.np_accesses = []
        self.results = deque()
        self.flags = 0
        self.timeouts, self.waiting_timeout = 0, False
        initial_pd = 8*payload//16
        if not self.scale_code:
            initial_pd = min(2047, initial_pd)
        self.limits = {D.UPDATE_FC_P: (8, initial_pd), D.UPDATE_FC_NP: (8, 8)}
        self.expected = self.limits.copy()
        self.grant = {D.UPDATE_FC_P: (1, payload//16), D.UPDATE_FC_NP: (1, 1)}

    def exchange(self, word):
        self.proc.stdin.write(f"{word:x}\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line or line.startswith("FATAL"):
            raise RuntimeError(line or "Simulator stopped during a packet")
        raw, flags, writes, result, self.csr = line.split()
        self.flags, self.writes = int(flags, 16), int(writes)
        app, self.flags = divmod(self.flags, 1 << 41)
        access, app = divmod(app, 4)
        self.posted_valid, self.pending = divmod(app, 2)
        if access:
            header, data = divmod(access, 1 << 32)
            kind, address = divmod(header, 1 << 64)
            self.np_accesses.append((self.writes, kind & 2 != 0, kind & 1 != 0, address, data, kind >> 2))
        if int(result, 16):
            self.writes_at_result = self.writes
            self.results.append(int(result, 16))
        self.bad += (self.flags >> 3) & 1
        fault = ((self.flags >> 27) & 255) | ((self.flags >> 40) & 1) << 8
        if fault:
            assert fault == self.expected_fault, (fault, self.expected_fault)
            self.expected_fault = 0
        if self.flags & 0x10000:
            assert self.waiting_timeout, "unexpected replay timeout"
            self.timeouts += 1
        return 0 if self.flags & 0x80 else int(raw, 16)

    def tick(self, word=0):
        self.accept(self.exchange(word))

    def accept(self, raw):
        if not self.buf and not raw:
            return
        keys = raw >> 32
        self.buf.extend((raw & 0xffffffff).to_bytes(4, "little"))
        if self.legacy:
            if len(self.buf) == 4:
                assert keys == 1 and self.buf[0] in (0xfb, 0x5c)
                return
            if not keys:
                return
            assert keys == 8 and self.buf[-1] == 0xfd
            control = self.buf[0] == 0x5c
            body = self.buf[1:-1] if control else self.buf[3:-5]
            seq = int.from_bytes(self.buf[1:3], "big")
        else:
            assert not keys
            control = self.buf[:2] == SDP
            count = 2 if control else (int.from_bytes(self.buf[:2], "little") >> 4) & 2047
            assert control or 5 <= count <= self.payload//4+7, self.buf.hex()
            if len(self.buf) < count * 4:
                return
            body = self.buf[2:] if control else self.buf[4:-4]
            seq = (self.buf[2] & 15) << 8 | self.buf[3]
        if control:
            d = Dllp.unpack_crc(body)
            if d.type in self.limits:
                returned = self.credit_limit(d, d.type == D.UPDATE_FC_P)
                # UpdateFC zero is an ordinary wrapped counter, even
                # though zero in the initial advertisement means infinite.
                h, data = self.limits[d.type]
                period = 4096*(self.pd_scale if d.type == D.UPDATE_FC_P else 1)
                limit = h+(returned[0]-h)%256, data+(returned[1]-data)%period
                assert all(value <= bound for value, bound in zip(limit, self.expected[d.type])), d
                self.limits[d.type] = limit
            self.dllps.append(d)
        else:
            assert self.buf == frame(body, seq, self.legacy), "STP or LCRC"
            packet = Message(body[0], body[7]) if body[0] in Message.headers else Tlp.unpack(body)
            assert packet.check() and packet.pack() == body, packet
            self.tlps.append((seq, packet))
        self.buf.clear()

    def send(self, data, command=0):
        # On x1 an idle may end at any byte of the four-symbol PIPE beat.
        start = self.offset
        self.offset = (start+1) % 4
        data = bytes(start) + data + bytes((-start) % 4)
        for i in range(0, len(data), 4):
            keys = 0
            if self.legacy:
                if i == 0:
                    keys = 1 << start
                if i+4 == len(data):
                    keys = 1 << ((start-1) % 4)
            self.tick(keys << 34 | command | int.from_bytes(data[i:i+4], "little"))

    def dllp_frame(self, packet):
        return b"\x5c"+packet+b"\xfd" if self.legacy else SDP+packet

    def control(self, dllp, command=0):
        self.send(self.dllp_frame(dllp.pack_crc()), command)

    def until(self, condition):
        # A single 4 KiB Completion on x1 spans more than 1024 words.
        for _ in range(1024+self.payload//4):
            if condition():
                return
            self.tick()
        raise TimeoutError(f"Port stalled, flags={self.flags:x}, last DLLP={self.dllps[-1:]}")

    def credit_limit(self, d, posted):
        scale = self.pd_scale if posted else 1
        assert (d.vc, d.hdr_scale, d.data_scale) == (0, self.scale_code, 2 if scale == 4 else self.scale_code), d
        return d.hdr_fc, d.data_fc*scale

    def advertise(self, kind, pair, command=0):
        d = Dllp()
        d.type = kind
        d.hdr_fc, d.data_fc = pair[:2]
        d.hdr_scale, d.data_scale = pair[2:] or (self.scale_code, self.scale_code)
        self.control(d, command)

    def init_acks(self, phase, following=None):
        # Base 5.0 3.6.2.2. Keep the peer in this phase until each
        # response has crossed PIPE. A bad CRC takes precedence over DLPE.
        self.until(lambda: any(d.type == phase for d in self.dllps))
        self.control(Dllp.create_ack(0xfff))
        broken = bytearray(Dllp.create_ack(0).pack_crc())
        broken[-1] ^= 1
        for fault, packet in ((16, broken), (36, Dllp.create_ack(0).pack_crc()),
                              (36, Dllp.create_nak(0).pack_crc())):
            self.expected_fault = fault
            self.send(self.dllp_frame(packet))
            self.until(lambda: not self.expected_fault)
            self.tick()  # a second error from the same DLLP must not satisfy the next probe
            assert not self.flags & 1 and not self.tlps
        if following is not None:
            assert not any(d.type == following for d in self.dllps)
        print(f"PIPE {phase.name}: no error for Ack FFF, one Bad DLLP and two Data Link Protocol Errors")

    def exchange_features(self, initiate, check_acks=False):
        feature = Dllp()
        feature.type, feature.feature_support = D.DATA_LINK_FEATURE, self.scale_code
        if initiate:
            self.control(feature)
        self.until(lambda: self.dllps)
        first = self.dllps[0]
        assert first.type == D.DATA_LINK_FEATURE and first.feature_support == 1
        if not initiate:
            self.control(feature)
        self.until(lambda: any(d.feature_ack for d in self.dllps))
        if check_acks:
            self.init_acks(D.DATA_LINK_FEATURE, D.INIT_FC1_P)
        feature.feature_ack = True
        self.control(feature)

    def initialize(self, initiate=False, check_acks=False):
        if self.dlf != "skip":
            self.exchange_features(initiate, check_acks)
        for kinds in ((D.INIT_FC1_P, D.INIT_FC1_NP, D.INIT_FC1_CPL),
                      (D.INIT_FC2_P, D.INIT_FC2_NP, D.INIT_FC2_CPL)):
            for index, kind in enumerate(kinds):
                # InitFC1-P also releases an EP waiting for its first
                # downstream DLLP when Feature exchange is skipped.
                if check_acks and kind in (D.INIT_FC1_NP, D.INIT_FC2_P):
                    self.init_acks(kinds[0], D.INIT_FC2_P if index else None)
                self.advertise(kind, (*self.grant.values(), (0, 0))[index])
            self.until(lambda: any(d.type == kinds[-1] for d in self.dllps))
            for kind, expected in zip(kinds, (*self.limits.values(), (0, 0))):
                d = next(d for d in self.dllps if d.type == kind)
                assert self.credit_limit(d, kind == kinds[0]) == expected, d
        self.until(lambda: self.flags & 1)

    def charge(self, packet):
        # Only the original non-Completion TLP spends finite credits.
        if not packet.is_completion():
            pool = D.UPDATE_FC_P if packet.is_posted() else D.UPDATE_FC_NP
            headers, data = self.expected[pool]
            self.expected[pool] = headers+1, data+packet.get_data_credits()

    def request(self, packet, inject=False, *, body=None):
        assert packet.check()
        wire = frame(packet.pack() if body is None else body, self.seq, self.legacy)
        if inject:
            damaged = bytearray(wire)
            damaged[21] ^= 0x10
            self.send(damaged)
            self.until(lambda: self.dllps[-1].type == D.NAK)
            assert self.dllps[-1].seq == (self.seq-1) % 4096 and self.bad == 1 and not self.writes
        self.charge(packet)
        for _ in range(2 if inject else 1):
            start = len(self.dllps)
            self.send(wire)
            self.until(lambda: any(d.type == D.ACK and d.seq == self.seq for d in self.dllps[start:]))
        self.seq = (self.seq+1) % 4096

    def receive(self, retry=False):
        self.until(lambda: self.tlps)
        seq, pkt = self.tlps.popleft()
        assert seq == self.dut_seq
        if retry:
            self.control(Dllp.create_nak((seq-1) % 4096))
            self.until(lambda: self.tlps)
            again, copy = self.tlps.popleft()
            assert again == seq and copy.pack() == pkt.pack()
        self.control(Dllp.create_ack(seq))
        self.dut_seq = (seq+1) % 4096
        return pkt

    def release(self, packet, held=0):
        # Recycle a single header, including any associated data credits.
        pool = D.UPDATE_FC_P if packet.is_posted() else D.UPDATE_FC_NP
        h, data = self.grant[pool]
        self.grant[pool] = h+1, data+packet.get_data_credits()
        self.advertise(pool, self.grant[pool], held)

    def cfg(self, offset, value=None, first=False, target=EP, hold=0, be=15):
        req = Tlp()
        req.fmt_type = T.CFG_READ_0 if value is None else T.CFG_WRITE_0
        req.requester_id, req.completer_id, req.tag = ROOT, target, 0x302
        req.set_addr_be(offset, 4)
        req.first_be = be
        if value is not None:
            req.set_data(value.to_bytes(4, "little"))
            self.captured_id = target
        self.request(req)
        if hold:
            # Leave the PMCSR Completion unacknowledged past the
            # initiator's entry delay, then force a data-link replay.
            self.until(lambda: self.tlps)
            for _ in range(hold):
                self.tick()
            assert not any(d.type == D.PM_ENTER_L1 for d in self.dllps)
        c = self.receive(retry=first)
        assert c.fmt_type == (T.CPL_DATA if value is None else T.CPL)
        assert c.status == CplStatus.SC and c.tag == req.tag and c.requester_id == ROOT
        assert c.completer_id == self.captured_id, c
        assert c.byte_count == 4 and c.lower_address == 0
        return int.from_bytes(c.data, "little")

    def trigger(self, bit, fields=0):
        for _ in range(64):
            self.tick(1 << (31+bit) | fields)
            if self.flags & (1 << bit):
                return self.receive()
        raise TimeoutError("application request stalled")

    def result(self, address, data, words, count=4, lower=0, status=CplStatus.SC, last=True, poisoned=False):
        self.until(lambda: self.results)
        actual = self.results.popleft()
        header = ((address & 0xffff) << 48 | poisoned << 44 | last << 43 | int(status) << 40 |
                  words << 24 | count << 8 | lower)
        width = self.payload*8
        assert actual == (header << width | data), f"response for {address:#x}, header {actual >> width:016x}"


class PipeHost(Host):
    """An independent host scans only the bus immediately below its Root Port."""
    def config_dw(self, dev, addr, mask, word):
        if dev.device:
            return 0xffffffff
        self.accesses[1] += 1
        return self.port.cfg(addr, word, target=dev, be=mask)

    async def run(self):
        # Reserve vector zero so a hardwired MSI data value cannot pass.
        other, = self.msi_alloc_vectors(1)
        ep = await self.probe(EP.bus)
        link = self.port
        assert link.captured_id == ep.pcie_id
        status = await ep.config_read_word(0x72)
        assert status & 0x3ff == (link.lanes << 4 | link.speed)

        # Use the address assigned by the enumerator, with memory
        # decoding and bus mastering enabled by configuration TLPs.
        address = ep.bar_addr[0]+0x780
        payload = bytes(range(128))
        write = Tlp()
        write.fmt_type, write.requester_id = T.MEM_WRITE_64, ROOT
        write.set_addr_be_data(address, payload)
        link.request(write)
        read = Tlp()
        read.fmt_type, read.requester_id, read.tag = T.MEM_READ_64, ROOT, 0x2a1
        read.set_addr_be(address, len(payload))
        link.request(read)
        c = link.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
        assert c.completer_id == ep.pcie_id and c.requester_id == ROOT
        assert c.byte_count == len(payload) and c.lower_address == 0 and c.data == payload

        vector = ep.msi_vectors[0]
        irq = link.trigger(1)
        assert irq.fmt_type == T.MEM_WRITE and irq.requester_id == ep.pcie_id
        assert irq.address == vector.addr and irq.first_be == 15 and not irq.last_be
        assert irq.data == vector.data.to_bytes(4, "little") and not vector.event.is_set()
        await self.mem_address_space.write(irq.address, irq.data)
        assert vector.event.is_set() and not other.event.is_set()
        link.release(irq)
        link.until(lambda: link.limits == link.expected)
        print(f"PIPE host: {len(payload)} bytes through BAR0, MSI at {irq.address:#x}, data {vector.data:#x}")


class Gen1Codec:
    """Generate the next eight mask bits using the output recurrence of section 4.2.1.3."""
    def __init__(self):
        self.reset()

    def reset(self, advanced=0):
        self.bits = 0x17ff  # First 16 serial bits after COM, Appendix C.1
        for _ in range(advanced):
            self.next_byte()

    def next_byte(self):
        b = self.bits
        following = (b ^ (b >> 3) ^ (b >> 4) ^ (b >> 5)) & 255
        self.bits = b >> 8 | following << 8
        return b & 255

    def transform(self, words, symbols=4):
        # All active Gen1/2 lanes share the same phase in this model.
        result = words.copy()
        for i in range(symbols):
            mask = self.next_byte() << (8*i)
            for lane, value in enumerate(words):
                if not value & (1 << (32+i)):
                    result[lane] ^= mask
        return result


class ElasticChannel:
    """Receive-side SKP adjustment and lane delay in L0 (PIPE 5.1 section 8.14)."""
    def __init__(self, link, *, spacing=1, limits=False):
        self.lanes, self.width = link.lanes, link.symbols
        self.legacy = link.speed < 3
        self.skp = 0x11c if self.legacy else link.encoder.skp
        # Each tuple is the common on-wire length in SKP units and
        # the local PHY adjustment. Two Retimers can leave 1 or 5.
        self.edits = ((4, 1), (2, -1), (3, 1), (3, -1), (3, 0))
        if self.legacy or limits:
            self.edits += ((5, 1), (1, -1))
        if link.speed >= 4:
            # Seven sets swap Standard and Control on the second pass.
            self.edits *= 2
        self.delay = [spacing*(i % (2 if self.legacy else 4)) for i in range(self.lanes)]
        self.queue = [deque([(0, 1)]*(d*self.width)) for d in self.delay]
        self.count = self.skip_left = 0
        self.paired = False
        self.pair_words = []
        self.tail_mark = self.prefix = 0
        self.extremes = set()

    def transfer(self, word, packed, *, adjust=True):
        header = word >> 162 & 3
        first = (packed & 255) | (packed >> 32 & 1) << 8
        start = first == 0x1bc if self.legacy else header == 1 and first == self.skp
        if start and adjust:
            groups, edit = self.edits[self.count] if self.count < len(self.edits) else (3, 0)
            self.count += 1
            self.skip_left = 4 if self.legacy else 12
            for lane, fifo in enumerate(self.queue):
                # At the two extremes, adjust only the last logical lane.
                if isinstance(edit, tuple):
                    delta = edit[lane]
                else:
                    delta = edit if groups not in (1, 5) or lane == self.lanes-1 else 0
                status = 1 if delta > 0 else 2 if delta < 0 else 0
                length = 1+groups+delta if self.legacy else 4*(groups+delta)
                if not self.legacy and length in (0, 24):
                    # PIPE 5.1 8.14. Report the edit on SKP_END(_CTL).
                    # When all SKPs disappear, the block starts there too.
                    self.tail_mark = status << 3 | (0 if length else header << 1)
                    status = 0
                if length:
                    fifo.append((first, status << 3 | header << 1))
                    fifo.extend([(self.skp, 0)]*(length-1))

        # Replace only the nominal SKP prefix. The final four symbols
        # of a 128b/130b set carry lane-specific parity and margin data.
        data = 0
        word &= ~(3 << 162)
        for lane, fifo in enumerate(self.queue):
            src = packed >> (36*lane)
            for j in range(self.width):
                sym = src >> (8*j) & 255 | (src >> (32+j) & 1) << 8
                if self.skip_left:
                    assert sym == (first if start and not j else self.skp)
                elif self.tail_mark and lane == self.lanes-1:
                    fifo.append((sym, self.tail_mark))
                    self.tail_mark = 0
                else:
                    fifo.append((sym, header << 1 if not j else 0))
            flags = 0
            for j in range(self.width):
                sym, mark = fifo.popleft()
                flags |= mark
                data |= ((sym & 255) << (8*j) | (sym >> 8) << (32+j)) << (36*lane)
            if self.legacy and self.width == 4 and lane == self.lanes-1 and flags >> 3 == 2:
                # Check COM SKP COM followed by K.STP (x1) or D (x2).
                symbols = data >> (36*lane)
                self.paired |= (symbols == 0xf_fbbc_1cbc if self.lanes == 1 else
                                symbols & 0xf_00ff_ffff == 0x7_00bc_1cbc)
            if not self.legacy and lane == self.lanes-1:
                # Count delivered SKP bytes from this lane's block start.
                if flags & 6:
                    self.prefix = 0
                payload = data >> (36*lane)
                if payload & 255 == self.skp:
                    self.prefix += self.width
                elif flags >> 3:
                    self.extremes.add((payload & 255, flags, self.prefix))
            word |= flags << (168+36*self.lanes+5*lane)
        if self.paired and self.lanes == 2 and len(self.pair_words) < 5:
            self.pair_words.append(data)
        if self.skip_left:
            self.skip_left -= self.width
        if self.legacy and word >> (171+36*self.lanes+5*(self.lanes-1)) & 3 == 2:
            self.removal = word, data
        return word, data


class PipeLink(Link):
    """Only PIPE symbols and electrical signals drive training."""
    PAD, TS1, TS2 = 0xf7, 0x4a, 0x45
    SKP, EIOS = 0x1c1c1cbc, 0x7c7c7cbc
    EXIT2 = bytes([0xbc] + [0xfc]*14 + [0x4a])
    IDLE = 1 << 160
    BURST = 96

    def __init__(self, proc, gen, payload, dlf):
        super().__init__(proc, gen, payload, dlf)
        self.target, self.goal, self.speed = gen, gen, 1
        self.tx, self.rx = Gen1Codec(), Gen1Codec()
        self.partial_ts = bytearray()
        self.os_bytes = 0
        self.partial_dw = bytearray()
        self.partial_keys = 0
        self.last, self.consecutive = None, 0
        self.counts = {}
        self.skips = self.sent = self.detects = self.idles = 0
        self.eios = self.exits = 0
        self.recovery = self.waking = self.power_check = self.watch_p0 = False
        self.quiet = None
        self.elastic = None
        self.pm_expected = None
        self.time = self.cfg_end = 0
        self.idle_q = None
        self.tx_wait = 0
        self.intervals = []
        self.adjacent = 0
        self.offering = self.irq_left = 0
        self.hold_req = self.stall = 0
        self.result_limit = None
        self.resize_ctl = deque()
        self.ack_times = None
        self.idle_marks = None

    def observe(self, ts):
        self.idles = 0
        assert ts[3] and ts[4] & 2 and ts[7] in (self.TS1, self.TS2), ts.hex()
        assert ts[7:] == bytes([ts[7]])*9 and (ts[6] == ts[7] or ts[6] & 0x80)
        if self.direct and not self.recovery:
            assert ts[5] >> 6 == 1 and ts[4] & 32, ts.hex()
        self.record(ts)
        if self.recovery and ts[7] == self.TS2:
            if self.late_gen3 and ts[6] == self.TS2:
                assert not self.eq_ts2, "standard TS2 after EQ TS2"
                self.standard_ts2 += 1
            elif self.goal == 3 and self.root:
                assert ts[6] == 0xa0, ts.hex()
                if self.late_gen3:
                    assert self.offered_at_com >= 8, "EQ TS2 before eight partner TS2s"
                    self.eq_ts2 = self.consecutive
            if self.goal == 5:
                assert ts[6] == 0xa0 | self.pre_rx, ts.hex()
        self.rx.reset(15)

    def record(self, ts, other_lanes=b""):
        key = ts[10], ts[1], ts[2], ts[4] >> 7
        identity = ts[4:10] + other_lanes
        same = self.last == key and self.identity == identity
        self.consecutive = self.consecutive+1 if same else 1
        self.identity = identity
        self.counts[key] = self.counts.get(key, 0)+1
        self.last = key
        if key[0] == self.TS2 and self.recovery:
            assert key == self.expected_cfg and ts[4] & (1 << self.goal), ts.hex()
            self.best_ts2 = max(self.best_ts2, self.consecutive)
            if self.os_start > self.cfg_end:
                self.after_first += 1

    def wire(self, word, payload=None, idle_at=0):
        # Ordered sets and outgoing packets are built in groups of four
        # symbols. The inline word command is sampled on the last PCLK.
        if word & (3 << 160):  # idle is sampled every PCLK, a header pause costs one data slot
            for _ in range(1 if word & self.IDLE else self.divider):
                self.clock(word, 0)
            return
        if payload is None:
            value = word & 0xffffffff | (word >> 34 & 15) << 32
            payload = [value]*self.lanes
        b = self.symbols
        header_mask = 3 << 162 | self.zero_header
        for offset in range(0, 4, b):
            packed = 0
            for lane, value in enumerate(payload):
                data = value >> (8*offset) & ((1 << (8*b))-1)
                keys = value >> (32+offset) & ((1 << b)-1)
                packed |= (data | keys << 32) << (36*lane)
            inputs = word & header_mask if not offset else 0
            if offset+b == 4:
                inputs |= word & ~header_mask
            for _ in range(self.divider-1):
                self.clock(1 << 161, 0)
            if self.elastic:
                adjust = not self.legacy or word & 0xffffffff == self.SKP
                inputs, packed = self.elastic.transfer(inputs, packed, adjust=adjust)
            self.clock(inputs, packed)
            if offset < idle_at <= offset+b:
                self.idle_q = 0

    def clock(self, word, packed):
        self.time += self.symbols/self.divider
        if self.offering:
            word |= 1 << 33 | command(1, self.remote_base+4*self.offer, 0xd7000000+self.offer)
        if self.irq_left:
            word |= 1 << 32
        detecting = self.flags & 0x20
        if self.resize_ctl:
            word |= self.resize_ctl.popleft()
        if self.result_limit == len(self.results):
            word |= 1 << (166+36*self.lanes)
        raw = self.exchange(word | packed << 164 | self.hold_req | self.stall)
        if self.watch_p0:
            assert not self.flags & (15 << 17), "left P0 before Recovery"
            if self.flags & 0x80:
                assert self.eios == 1 and self.flags & 0x40, "idle without valid EIOS"
            elif self.eios:
                # Wait for a valid TxElecIdle sample, then allow 8 ns
                # to enter electrical idle and at least 20 ns in idle.
                if self.idle_q:
                    assert self.idle_q >= 4*28, "early restart after EIOS"
                else:
                    assert not self.flags & 0x40, "data after EIOS"
        if self.power_check and self.speed >= 3 and self.flags & (1 << 40):
            # Sample before decoding this PCLK's transmitted word.
            self.fault_time = self.time
            self.eios_started = bool(self.eios or self.rx_blocks[0][:1] == b"\x66")
        if self.late_gen3 and self.recovery:
            assert self.flags & 0x11 == 0x11, "Link or DL dropped during speed change"
        if self.quiet is not None and (self.quiet or self.flags & (1 << 26)):
            # From the first Gen1 L0 beat through retraining, keep LinkUp,
            # DL_Active low and the transmitter out of Electrical Idle.
            assert self.flags & 0x91 == 0x10
            if self.expected_fault:
                assert self.flags & (1 << 26), "left L0 before DLLP timeout"
            if self.flags & (1 << 26):
                self.quiet += 1
        if self.irq_left and self.flags & 2:
            self.irq_left -= 1
        if self.hold_req and self.flags & 4:
            self.freed = len(self.results)
            self.accepted_at = self.time
            self.hold_req = 0
        if self.offering and self.flags & 4:
            self.offer += 1
            self.offering -= 1
        if self.waking and self.wake_start is None and self.flags & (1 << 26):
            self.wake_start = self.time-self.symbols+1
        if self.elastic and not self.recovery:
            assert self.flags & (1 << 26), "left L0 during elastic buffer adjustment"
        if self.power_check or self.elastic:
            if self.flags & (1 << 26):
                self.last_l0 = self.time
            assert not self.flags & (1 << 24), "unexpected parity mismatch"
            assert self.flags & 0x11 == 0x11, "Link or DL dropped"
            assert not self.flags & (1 << 21) or (self.flags >> 17) & 15 == 3, "early PCLK stop"
        if self.flags & 0x100:
            assert self.invert, "unexpected polarity inversion"
            self.corrected = True
        else:
            assert not self.corrected, "polarity correction lost"
        self.detects += int(not detecting and bool(self.flags & 0x20))
        if self.flags & 0x80:
            # Clock handoff can occur within the remaining EIOS symbols.
            if self.flags & 0x1000:
                self.speed = 1 + ((self.flags >> 9) & 7)
                self.divider = self.ratios[self.speed-1]
                if self.speed >= 3:
                    self.reset_blocks()
            if self.idle_q is not None:
                self.idle_q += (16*self.symbols >> (self.speed-1)) // self.divider  # quarter ns
            assert not (self.tx_wait or self.partial_ts or self.os_bytes or self.partial_dw)
            if self.speed >= 3:
                assert self.in_count % 16 == 0 and not any(self.rx_blocks), "idle inside a block"
                # Tx framing restarts after idle, including an interrupted PM entry.
                self.in_count = self.tx_wait = 0
            assert self.speed != 5 or not self.exits % 2, "idle inside Gen5 EIEOSQ"
            self.last = None
            return
        if self.tx_wait:
            assert not self.flags & 0x8040, "data or block start between PIPE transfers"
            self.tx_wait -= 1
            return
        self.tx_wait = self.divider-1
        words = [(raw >> (36*i)) & 0xfffffffff for i in range(self.lanes)]
        if self.speed >= 3:
            self.receive_word(words)
            return
        assert self.flags & 0x40
        if not (self.partial_ts or self.os_bytes or words[0] & (1 << 32) and words[0] & 255 == 0xbc):
            self.last = None
            decoded = words if self.plain else self.rx.transform(words, self.symbols)
            self.idles = self.idles+self.symbols if not self.buf and not any(decoded) else 0
            self.accept_beat(decoded)
            return
        # A COM starts an ordered set even if it falls in the middle
        # of a four-symbol group on the transmitting peer.
        if not self.os_bytes:
            if not self.partial_ts:
                self.os_start = self.time
                if self.late_gen3 and self.recovery:
                    self.offered_at_com = self.offered
            self.os_word = [0]*self.lanes
        for lane, value in enumerate(words):
            self.os_word[lane] |= ((value & 0xffffffff) << (8*self.os_bytes) |
                                   (value >> 32) << (32+self.os_bytes))
        self.os_bytes = (self.os_bytes+self.symbols) % 4
        if self.os_bytes:
            return
        words = self.os_word
        keys, data = words[0] >> 32, words[0] & 0xffffffff
        first = data >> 16 & 255
        descending = self.renumber and not self.partial_ts and first == self.lanes-1
        for i, value in enumerate(words):
            offset = -i if descending else i if not self.partial_ts and not first else 0
            assert value == words[0]+(offset << 16), (i, words)
        if keys == 15 and data == self.SKP:
            assert not self.buf and not self.partial_ts
            self.rx.reset()
            self.note_skip()
        elif keys == 15 and data == self.EIOS:
            assert not self.buf and not self.partial_ts
            self.eios += 1
            self.last = None
        else:
            if not self.partial_ts:
                self.keys = 0
            self.keys |= keys << len(self.partial_ts)
            self.partial_ts.extend(data.to_bytes(4, "little"))
            if len(self.partial_ts) == 16:
                ts = self.partial_ts
                if ts == self.EXIT2:
                    assert self.keys == 0x7fff and self.speed == 2
                    self.exits += 1
                    self.after_first = 0
                    self.rx.reset(15)
                else:
                    assert self.keys == (1 | (ts[1] == self.PAD) << 1 | (ts[2] == self.PAD) << 2)
                    self.observe(ts)
                self.partial_ts.clear()

    def note_skip(self):
        self.skips += 1
        if self.idle_marks is not None:
            self.idle_marks.append(self.time)

    def delay_idle(self, cfg):
        if not self.wait_idle or self.speed != self.target:
            return
        # Keep transmitting TS2 beyond the DUT's first Idle symbols.
        # The link has no packets to postpone clock compensation here.
        high = self.speed >= 3
        # At Gen2 we have just sent 16 TS2s after the first reply.
        before = len(self.intervals)
        for i in range(1180 if high else 272):
            if self.speed == 2 and i % 32 == 16:
                self.ordered(self.EXIT2, 0x7fff)
            self.ts(*cfg)
            if i == 23:
                assert (self.sds_seen if high else self.idles >= 8), "no Idle from DUT"
                self.idle_marks = []
            if i >= 23:
                assert self.flags & 0x10 and len(self.intervals) == before, "traffic before partner Idle"
        marks = self.idle_marks
        self.idle_marks = None
        gaps = [b-a for a, b in zip(marks, marks[1:])]
        expected = self.skip_gaps if high else (1280,)
        assert len(marks) >= 3 and all(x in expected for x in gaps), (self.speed, marks)
        print(f"PIPE Gen{self.speed} delayed Idle: {len(marks)} SKPs, gaps {gaps} symbol times")

    def skip(self):
        if self.sent >= 320:
            self.wire((15 << 34) | self.SKP)
            self.tx.reset()
            self.sent -= 319

    def ordered(self, block, keys, disparity=-1):
        for i in range(0, 16, 4):
            symbols = int.from_bytes(block[i:i+4], "little")
            if self.invert and not self.corrected and i:
                symbols ^= 0xffff0000 if i == 4 else 0xffffffff
            first = symbols | ((keys >> i) & 15) << 32
            step = 0
            if i == 0:
                if block[2] == 0:
                    step = 1
                elif self.renumber and block[2] == self.lanes-1:
                    step = -1
            words = [first+(j*step << 16) for j in range(self.lanes)]
            if i == 4 and block[7] == self.TS2 and block[2] == 0 and not self.recovery:
                if self.disable == "partial":
                    words[-1] &= ~(8 << 8)
                if self.tail and not self.enhanced:
                    for lane in range(self.lanes-1):
                        words[lane] |= 0x40 << 8
            # Polling.Active needs all lanes, Polling.Configuration
            # needs any one. Preserve the data on each marked beat.
            fault = 0
            if i == disparity:
                for j in range(self.lanes if block[7] == self.TS2 else 1):
                    fault |= 3 << (171+36*self.lanes+5*j)
            self.wire(fault, words)
        self.tx.reset(15)
        self.sent += 4

    def rates(self, identifier, change):
        if self.late_gen3 and not self.recovery:
            return 1 << 1  # Gen1 only through Configuration.Complete
        cap = self.goal if change and not self.root else self.target
        value = ((2 << cap)-2) | (change << 7)
        if self.recovery and self.root == (identifier == self.TS1):
            value |= 0x40
        return value

    def ts(self, identifier, link, lane, change, retimers=0, disable=False, control=0, disparity=-1):
        self.skip()
        keys = 1 | (link == self.PAD) << 1 | (lane == self.PAD) << 2
        rates = self.rates(identifier, change)
        preset = identifier
        if change and self.goal >= 3 and not self.root:
            preset = 0x80 | self.initial << 3
        if change and self.goal == 5 and identifier == self.TS2:
            preset = 0x80 | self.initial << 3 | self.pre_tx
        ctrl = (0 if self.recovery else self.enhanced << 6) | retimers << 4 | control
        block = bytes([0xbc, link, lane, 32, rates, ctrl | disable << 3, preset] + [identifier]*9)
        self.ordered(block, keys, disparity)
        if self.late_gen3 and identifier == self.TS2 and change:
            self.offered += 1

    def respond(self, outbound, expected, count=2):
        for _ in range(128):
            if self.last == expected and self.consecutive >= count:
                return
            self.ts(*outbound)
        raise TimeoutError(f"expected TS {expected}, received {self.counts}")

    def train(self, root, invert, direct, pre_tx, pre_rx, lanes):
        self.lanes, self.size = lanes, 4*lanes
        self.zero_header = 1 << (168+41*lanes)
        self.divider = self.ratios[0]
        # 372 blocks include 6045 symbol times with their sync headers.
        low = 6045 // self.symbols * self.symbols
        self.skip_gaps = (low, low+self.symbols) if low < 6045 else (low,)
        self.root, self.invert, self.corrected = root, invert, False
        self.tail = {"short": 7, "edge": 8}.get(direct, 0)
        self.direct = direct in ("full", "edge", "no-eq")
        self.enhanced = 2 if direct == "no-eq" else int(direct == "full")
        self.pre_tx, self.pre_rx = pre_tx, pre_rx
        self.plain = self.disable in ("pair", "held", "mixed")
        for _ in range(8):
            self.wire(self.IDLE)
        poll = self.TS1, self.PAD, self.PAD, 0
        poll2 = self.TS2, self.PAD, self.PAD, 0
        if self.poll_variation:
            # Seven normal TS1s separated by one Compliance Receive TS1.
            for i in range(1056):
                PipeLink.ts(self, *poll, control=0x10 if i % 8 == 7 else 0)
            assert self.counts[poll] >= 1024 and poll2 not in self.counts

            def damaged_sets(training):
                # Never give the receiver eight clean sets. End on a
                # fault so the next alternating run starts from zero.
                for i in range(25):
                    at = (0, 8, 12, 4)[i//8] if i % 8 == 0 else -1
                    PipeLink.ts(self, *training, disparity=at)
                assert self.last == training, "Polling accepted a damaged training sequence"

            damaged_sets(poll)
            # Every subsequent TS1 qualifies, even as Loopback varies.
            for i in range(32):
                PipeLink.ts(self, *poll, control=(i % 2) << 2)
                if self.last == poll2:
                    break
            assert self.last == poll2, "qualifying TS1s did not advance Polling.Active"
            damaged_sets(poll2)
        else:
            for _ in range(1024):
                self.ts(*poll)
            self.respond(poll, poll2, 1)
        assert self.counts[poll] >= 1024 and self.detects == 1+int(self.lanes != self.pins)
        for i in range(16):
            PipeLink.ts(self, *poll2, control=(self.poll_variation and i % 2) << 2)
        assert self.corrected == self.invert
        # A Downstream Port supplies the Link and Lane numbers.
        self.number = 0 if root else 0x35
        offer = self.TS1, self.number, self.PAD, 0
        lane = self.TS1, self.number, 0, 0
        confirm = self.TS2, self.number, 0, 0
        if root:
            self.respond(poll, offer)
            self.respond(offer, lane)
        else:
            self.respond(offer, offer)
        if self.training_error:
            # Both ports have reached Configuration. Mark only Lane 0.
            PipeLink.ts(self, *lane, disparity=8)
        if root:
            self.respond(lane, confirm)
        else:
            if self.renumber:
                # Hold a first TS1 assignment until the EP returns two
                # copies, then change the numbering on the same wires.
                initial = self.TS1, self.number, self.lanes-1, 0
                self.respond(initial, initial)
            self.respond(lane, lane)
            if self.renumber:
                print(f"PIPE renumber x{self.lanes}: reversed assignment then ascending TS1 confirmed")
                self.renumber = False
            if self.retimers:
                # Only the last run qualifies. Include the first TS2 the
                # receiver sees while waiting for its Lane assignments.
                for flags in [0] + [1]*7 + [3]*7 + [1]*8:
                    PipeLink.ts(self, *confirm, retimers=flags)
                    assert not self.idles, "premature Idle during Retimer qualification"
            else:
                self.respond(confirm, confirm, 1)
        if not self.retimers:
            # A short request may finish well before the eighth matching set.
            for i in range(16):
                if i == 16-self.tail:
                    self.enhanced = 1  # final Lane starts advertising after the others
                disable = (self.disable == "held" or self.disable == "alternate" and i % 2 == 1
                           or self.disable == "single" and i == 4
                           or self.disable in ("pair", "partial", "foreign", "mixed") and i in (4, 5))
                number = self.number ^ (self.disable == "foreign" and disable)
                flag = int(self.margin_chain or self.disable == "mixed" and i == 4)
                PipeLink.ts(self, self.TS2, number, 0, 0, retimers=flag, disable=disable)
        self.delay_idle(confirm)
        if self.idle_guard and self.target == 1:
            self.disjoint_idle(confirm)
        self.until(lambda: self.idles >= 8)
        for _ in range(4):
            self.tick()
        assert self.flags & 0x10
        assert self.counts[poll2] >= 16 and self.counts[confirm] >= 16 and self.skips >= 3
        print(f"PIPE Gen1 trained: {self.counts[poll]} TS1, {self.counts[poll2]} TS2 in Polling, "
              f"Link {self.number} x{self.lanes}, {self.skips} SKP, polarity={int(self.corrected)}")

    def disjoint_idle(self, cfg):
        for _ in range(8):
            self.ts(*cfg)
        assert self.idles >= 8, "expected DUT Idle"
        # Every lane sees eight consecutive Idles, at different times.
        for i in range(16):
            stripe = bytes(int((lane == 0) == (i // 2 % 2)) for lane in range(self.lanes))
            self.data_word(stripe*4)
            assert not self.flags & (1 << 26), "L0 without eight common Idle times"
        print(f"PIPE Gen{self.speed} x{self.lanes}: held Idle across 64 disjoint symbol times")

    def exchange_ts2(self, cfg, required):
        # Count full received sets after the last symbol of our first TS2.
        self.sending_cfg = True
        self.ts(*cfg)
        self.cfg_end = self.time
        self.after_first = 0
        self.respond(cfg, cfg, 1)
        wanted = self.pre_tx
        for i in range(required):
            if self.vary_precode and self.goal == 5 and cfg[3]:
                # Supersede a qualified request, then send a short contrary tail.
                self.pre_tx = wanted ^ (i < 12 or i >= required-7)
            self.ts(*cfg)
        self.pre_tx = wanted
        assert self.best_ts2 >= 8
        if not cfg[3] and not self.waking:
            self.delay_idle(cfg)

    def enter_speed(self):
        self.recovery = True
        self.sending_cfg = False
        self.best_ts2 = self.after_first = self.eios = 0
        lock = self.TS1, self.number, 0, 1
        cfg = self.TS2, self.number, 0, 1
        self.expected_cfg = cfg
        initiate = not self.root or self.late_gen3
        if not initiate:
            self.until(lambda: self.last == lock)
        if self.speed >= 3:
            self.end_stream()
            self.tx_stream = False
            self.exit_sequence()
        if self.rc_trace is not None:
            # Simultaneous directed change. Model late receiver lock at
            # the peer, then qualify eight complete consecutive TS2 sets.
            for _ in range(32):
                if len(self.rc_trace) == 24:  # leading EIEOS + 23 TS
                    self.consecutive = 0
                if len(self.rc_trace) >= 32:
                    break
                self.ts(*lock)
            assert len(self.rc_trace) == 32 and self.last == cfg and self.consecutive == 8
            self.best_ts2 = 0  # reset the peer interval on its first RcvrCfg TS2
        else:
            # Only the initiator sets speed_change at first.
            # Its link partner may respond with either TS1 or TS2.
            for _ in range(128):
                if self.last in (lock, cfg) and self.consecutive >= 8:
                    break
                self.ts(self.TS1, self.number, 0, int(initiate))
            else:
                raise TimeoutError(f"speed agreement failed: {self.counts}")
        required = 32 if self.speed < 3 else 128
        self.exchange_ts2(cfg, required)
        if self.speed < 3:
            # COM and the first two IDLs qualify this clean EIOS.
            self.wire(15 << 34 | self.EIOS, idle_at=3)
        else:
            # EIOS qualifies after the first four symbols (§4.2.4.3).
            self.transmit([0x66666666]*self.lanes, 1)
            self.idle_q = 0
            for _ in range(3):
                self.transmit([0x66666666]*self.lanes, 1)
        for _ in range(128*self.divider):
            if self.eios:
                break
            self.wire(self.IDLE)
        # After the EIOS tail, TxElecIdle takes effect on a payload slot.
        # A block header can consume one more slot at high rates.
        slots = 1 + int(self.speed >= 3 and self.in_count == 64*self.symbols)
        for _ in range(slots*self.divider):
            if self.flags & 0x80:
                break
            self.wire(self.IDLE)
            assert self.flags & 0x80 or not self.flags & 0x40, "data instead of TxElecIdle after EIOS"
        assert self.eios == 1 and self.flags & 0xc0 == 0xc0, "missing TxElecIdle after EIOS"
        sent = self.after_first
        assert sent >= required, sent
        if self.rc_trace is not None:
            # Each entry is a complete, lane-checked OS. Compare the end
            # of the first transmitted TS2 to the DUT's 32nd TS tail.
            ids = [code for code, _ in self.rc_trace]
            assert ids[0] == 0 and ids[1] == 0x1e and ids[32] == 0x2d
            assert all(code in (0x1e, 0x2d) for code in ids[1:33])
            assert self.rc_trace[32][1] == self.cfg_end, "first peer TS2 missed local TS #32"
            expected = [0x2d]*32 + [0]
            groups, tail = divmod(sent-1, 32)
            assert ids[33:] == expected*groups + [0x2d]*(tail+1) + [0x66], ids[33:]
            print(f"PIPE Gen{self.speed}: peer TS2 on TS #32, {sent} TS2 and {groups} periodic EIEOS")
            self.rc_rates.append(self.speed)
            self.rc_trace = None
        while self.idle_q <= 4_000_000:
            self.wire(self.IDLE)
            if not self.flags & 0x80:
                break
        ns, self.idle_q = self.idle_q/4, None
        assert self.speed == self.goal and 800 <= ns <= 1_000_000, (self.speed, ns)
        self.sent = 0
        print(f"PIPE Gen{self.speed}: {sent} speed TS2 after partner TS2, {ns:g} ns idle")

    def speed_change(self):
        self.enter_speed()
        self.ordered(self.EXIT2, 0x7fff)
        assert self.exits == 1
        lock = self.TS1, self.number, 0, 0
        cfg = self.TS2, self.number, 0, 0
        self.expected_cfg = cfg
        self.best_ts2 = 0
        for _ in range(31):
            if self.last in (lock, cfg) and self.consecutive >= 8:
                break
            self.ts(*lock)
        else:
            raise TimeoutError(f"no Gen2 lock: {self.counts}")
        self.exchange_ts2(cfg, 16)
        if self.idle_guard:
            self.disjoint_idle(cfg)
        for _ in range(16):
            self.tick()
        self.recovery = False
        assert self.flags & 0x11 == 0x11 and self.after_first >= 16, self.counts

    def accept_beat(self, words):
        # Interleave byte positions first, then split the reconstructed
        # stream into the DWs consumed by the packet checker.
        size = self.symbols*self.lanes
        data = bytearray(size)
        keys = 0
        for lane, word in enumerate(words):
            data[lane::self.lanes] = (word & 0xffffffff).to_bytes(self.symbols, "little")
            if word >> 32:
                for i in range(self.symbols):
                    keys |= (word >> (32+i) & 1) << (lane+self.lanes*i)
        # On x1/x2 a DW may require several PCLKs. Idle symbols before a
        # packet do not contribute to its first DW.
        if size < 4 and (self.buf or self.partial_dw or any(data) or keys):
            if not self.partial_dw:
                self.dw_sample = self.time
            self.partial_keys |= keys << len(self.partial_dw)
            self.partial_dw.extend(data)
            if len(self.partial_dw) < 4:
                return
            data, keys, size = self.partial_dw, self.partial_keys, 4
            self.partial_dw, self.partial_keys = bytearray(), 0
        previous = 0
        end_offset = -1
        pad = 0xff7f7f7f7
        for i in range(0, size, 4):
            value = int.from_bytes(data[i:i+4], "little") | (keys >> i & 15) << 32
            start = value >> 32 == 1 and value & 255 in (0xfb, 0x5c)
            if i % self.lanes and (previous == pad or previous >> 32 == 8 and not start):
                assert value == pad, "missing PAD after END"
            elif self.speed >= 3 and value == self.EDS and not self.buf:
                assert self.in_count % 16 == 0 and i == size-4
                self.ended = True
            else:
                if not self.buf and value:
                    # A nonzero lane is legal only immediately after the previous frame.
                    assert i % self.lanes == 0 or end_offset == i, "start after idle outside lane 0"
                    if end_offset == i:
                        self.adjacent += 1
                    # A Sync Header compensation beat can split a narrow DW.
                    if self.symbols*self.lanes < 4:
                        self.frame_sample = self.dw_sample
                        self.frame_start = self.dw_sample-self.symbols+1
                    else:
                        self.frame_sample = self.time
                        self.frame_start = self.time-(size-1-i)//self.lanes
                packets, controls = len(self.tlps), len(self.dllps)
                if self.pm_expected and self.pm_count and self.idle_limit and not self.buf and not value:
                    # Count complete idle symbol times. A packet ending
                    # mid-stripe at x8/x16 occupies that symbol time.
                    if self.lanes <= 4 or not i % self.lanes:
                        self.pm_gap += max(1, min(size, 4)//self.lanes)
                        assert self.pm_gap <= self.idle_limit, self.pm_gap
                self.accept(value)
                if self.pm_expected:
                    assert len(self.tlps) == packets, "TLP during PM entry"
                if self.pm_expected and len(self.dllps) > controls:
                    if self.dllps[-1].type == self.pm_expected:
                        self.pm_count += 1
                        self.max_gap = max(self.max_gap, self.pm_gap)
                        self.pm_gap = 0
                    elif self.root and self.pm_count:
                        raise AssertionError("non-PM DLLP during PM_Request_Ack sequence")
                if len(self.tlps) > packets or len(self.dllps) > controls:
                    end_offset = i+4
                    end = self.time-(size-i-4)//self.lanes
                    self.intervals.append((self.frame_start, end))
                    if len(self.tlps) > packets:
                        self.tlp_start, self.tlp_end = self.frame_start, end
                        self.tlp_sample = self.frame_sample
                    elif self.waking and self.dllps[-1].type in self.limits:
                        self.wake_updates.setdefault(self.dllps[-1].type, self.frame_start)
                    elif self.dllps[-1].type == D.ACK:
                        self.ack_seq, self.ack_start = self.dllps[-1].seq, self.frame_start
                        if self.ack_times is not None:
                            self.ack_times.append((self.ack_seq, self.ack_start))
            previous = value

    def data_word(self, data, keys=0, command=0):
        striped = []
        for lane in range(self.lanes):
            value = int.from_bytes(data[lane::self.lanes], "little")
            if keys:
                for i in range(4):
                    value |= (keys >> (lane+self.lanes*i) & 1) << (32+i)
            striped.append(value)
        if self.speed < 3:
            self.wire(command, striped if self.plain else self.tx.transform(striped))
            self.sent += 1
        else:
            encoded = [codec.word(value) for codec, value in zip(self.encoders, striped)]
            self.transmit(encoded, 2, command)

    def tick(self, word=0):
        self.skip()
        self.data_word(bytes(self.size), command=word)

    def trigger(self, bit, fields=0):
        # One tick spans several PCLKs. Keep valid asserted until the
        # actual handshake, including clocks without a received PIPE word.
        if bit == 1:
            self.irq_left = 1
        else:
            self.hold_req = 1 << 33 | fields
        self.until(lambda: not self.irq_left and not self.hold_req)
        return self.receive()

    def send(self, data, command=0):
        self.send_frames([data], command)

    def send_frames(self, frames, command=0):
        self.skip()
        start = self.offset*self.lanes
        self.offset = (self.offset+1) % 4
        data = bytearray(start)
        keys = 0
        for i, packet in enumerate(frames):
            if self.legacy:
                keys |= 1 << len(data) | 1 << (len(data)+len(packet)-1)
            data.extend(packet)
            end = len(data)
            # At most one SDP per symbol time (Base 5.0 sections
            # 4.2.1.2 and 4.2.2.3.2). Fill unused lanes on x16.
            if len(packet) == 8 or self.legacy and i == len(frames)-1:
                pad = -end % self.lanes
                if self.legacy:
                    keys |= ((1 << pad)-1) << end
                data.extend([self.PAD if self.legacy else 0]*pad)
        data.extend(bytes(-len(data) % self.size))
        for i in range(0, len(data), self.size):
            self.data_word(data[i:i+self.size], keys >> i, command)
        self.peer_end = self.time-(len(data)-end)//self.lanes

    def memory_window(self):
        if self.root:
            self.tick(1 << 41 | command(0, 0x20, 0x80008000))
            self.tick(1 << 41 | command(0, 4, 6))
        else:
            self.cfg(0x10, BASE & 0xffffffff)
            self.cfg(0x14, BASE >> 32)
            self.cfg(4, 6)
        return 0x41000000 if self.root else BASE

    def register(self, offset, data=None):
        if not self.root:
            return self.cfg(offset, data)
        self.tick((int(data is not None) << 41) | command(0, offset, data or 0))
        return int(self.csr, 16)

    def messages(self):
        # Only the data-less DUT Messages use Message.pack. For incoming
        # packets vary route, TC, EP and payload independently (2.2.8).
        access = self.register
        ctl = 0x281e
        access(4, 0x400)  # Disable the bridge's own INTx assertion.
        access(0x68, 0xf0000 | ctl)
        count = 0

        def deliver(kind, code, tc=0, data=b"", poison=False, status=0, source=EP):
            nonlocal count
            pkt = Tlp()
            pkt.fmt_type = T((kind >> 5, kind & 31))
            pkt.requester_id = source if self.root else ROOT
            pkt.set_data(data)
            body = (bytes([kind, tc << 4, int(poison) << 6, len(data)//4]) +
                    int(pkt.requester_id).to_bytes(2, "big") + bytes([0, code]) + bytes(8) + data)
            self.expected_fault = {0: 0, 2: 1, 4: 4, 10: 0x81}[status]
            self.request(pkt, body=body)
            self.until(lambda: not self.expected_fault and self.limits == self.expected)
            if status and not self.root:
                report = self.receive()
                assert isinstance(report, Message) and report.code == (0x33 if status == 4 else 0x31)
                self.release(report)
            assert access(0x68) == ctl | status << 16
            if status:
                access(0x68, ctl | status << 16)
                assert access(0x68) == ctl
            assert not self.writes and not self.tlps and not self.bad
            count += 1

        for code in (0x40, 0x41, 0x43, 0x44, 0x45, 0x47, 0x48):
            deliver(0x34, code, tc=7)
        deliver(0x34, 0x7f)
        deliver(0x74, 0x7f, data=b"skip")
        deliver(0x34, 0x7e, status=10)
        deliver(0x34, 0x42, status=10)
        deliver(0x30, 0x48, status=10)
        deliver(0x34, 0x30, status=10)
        if self.root:
            # The four forwarded pins are independent of the bridge mask.
            def pins(mask):
                assert self.flags >> 35 == mask | int(mask != 0) << 4

            for pin in range(4):
                deliver(0x34, 0x20+pin)
                pins((2 << pin)-1)
            deliver(0x34, 0x21)
            deliver(0x34, 0x24, tc=1, status=4)
            deliver(0x30, 0x24, status=10)
            deliver(0x74, 0x24, data=b"data", status=10)
            pins(15)
            for pin in range(4):
                deliver(0x34, 0x24+pin)
                pins(15 ^ ((2 << pin)-1))
            deliver(0x34, 0x27)
            pins(0)

            # A masked local PME remains pending while a downstream
            # pin still propagates. The third PME must free its credit.
            access(0x7c, 8)
            deliver(0x30, 0x18, tc=1, status=4)
            assert access(0x80) == 0
            for i in range(3):
                deliver(0x30, 0x18, source=PcieId(2, 0, i))
                assert access(0x80) == (0x30200 if i else 0x10200)
            assert access(4) == 0x180400
            pins(0)
            deliver(0x34, 0x22)
            pins(4)
            access(4, 0)
            deliver(0x34, 0x26)
            assert self.flags >> 35 == 16
            access(0x80, 0x10000)
            assert access(0x80) == 0x10201 and self.flags >> 35 == 16
            access(0x80, 0x10000)
            assert not access(0x80) & 0x30000
            pins(0)
            deliver(0x30, 0x18, source=PcieId(2, 0, 2))
            assert access(0x80) == 0x10202 and self.flags >> 35 == 16
            access(0x80, 0x10000)
            assert access(4) == 0x100000
            pins(0)
        else:
            # Only bits 9:0 are copied. Check all other Capabilities bits.
            before = access(0x64)
            assert not before & (0x3ff << 18)
            deliver(0x74, 0x50, data=bytes.fromhex("5a fe ab cd"))
            updated = before | 0x25a << 18
            assert access(0x64) == updated
            deliver(0x74, 0x50, data=bytes(4), poison=True, status=2)
            deliver(0x74, 0x50, tc=2, data=bytes(4), status=4)
            deliver(0x74, 0x50, data=bytes(8), status=4)
            deliver(0x34, 0x50, status=10)
            deliver(0x73, 0x50, data=bytes(4), status=10)
            deliver(0x33, 0)
            deliver(0x34, 0x14)
            assert access(0x64) == updated
            deliver(0x74, 0x50, data=bytes(4))
            assert access(0x64) == before
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE Messages: {count} packets, routes, TC, error status and returned credits")

    def error_reports(self):
        # During Configuration a disparity fault must be recorded even
        # before error Messages are enabled (Tables 4-20 and 7-21).
        access = self.register
        pin = self.first_pin + (self.lanes-1 if self.reverse else 0)
        lane_status, device = access(0x128), access(0x68)
        assert (lane_status, device) == (1 << pin, 0x12810), (pin, hex(lane_status), hex(device))
        access(0x128, 1 << pin)
        access(0x68, device)
        assert access(0x128) == 0 and access(0x68) == 0x2810
        print(f"PIPE Configuration: Receiver Error on pin {pin}, both status bits cleared")

        # Base 5.0 Figure 6-3 and section 6.2.8.1. Local errors and
        # forwarded Messages take different paths through a Root Port.
        write = Tlp()
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.requester_id = EP if self.root else ROOT
        write.set_addr_be_data(self.memory_window()+0x280, b"test")
        codes = {1: 0x30, 2: 0x31, 4: 0x33}
        total = notices = 0
        for forwarded in range(1+int(self.root)):
            for level in (codes if forwarded else (1, 4)):
                for serr, enable, system, bridge in product((0, 1), (0, 1),
                        range(1+int(self.root)), range(1+forwarded)):
                    # Enable the other two classes in the masked cases.
                    ctl = 0x2810 | (level if enable else 7 ^ level)
                    cmd = 6 | serr << 8
                    access(4, cmd | 0x40000000)
                    access(0x68, ctl | 0xf0000)
                    if self.root:
                        access(0x1c, 0x40000000 | (access(0x1c) & 0xffff))
                        access(0x3c, bridge << 17)
                        access(0x7c, level if system else 7 ^ level)
                        assert not access(0x1c) & 0x40000000
                    assert access(4) == 0x100000 | cmd and access(0x68) == ctl
                    uncorrectable = level != 1
                    report = (not forwarded or bridge) and (enable or (uncorrectable and serr))
                    self.expected_fault = (int(report and system) << 1) | (4 if not forwarded and level == 4 else 0)
                    writes, bad = self.writes, self.bad
                    if forwarded:
                        self.request(Message(0x30, codes[level]))
                    elif level == 4:
                        # TD without a digest, but with a valid Link CRC.
                        body = bytearray(write.pack())
                        body[2] |= 0x80
                        self.request(write, body=body)
                    else:
                        wire = bytearray(frame(write.pack(), self.seq, self.legacy))
                        wire[-2 if self.legacy else -1] ^= 1
                        start = len(self.dllps)
                        self.send(wire)
                        self.until(lambda: any(d.type == D.NAK for d in self.dllps[start:]))
                        nak, = (d for d in self.dllps[start:] if d.type == D.NAK)
                        assert nak.seq == (self.seq-1) % 4096 and self.writes == writes
                        self.request(write)
                        self.until(lambda: self.writes == writes+1)
                        writes += 1
                        bad += 1
                    self.until(lambda: not self.expected_fault)
                    if report and not self.root:
                        msg = self.receive()
                        assert msg.fmt_type == T.MSG_TO_RC and msg.code == codes[level]
                        self.release(msg)
                    notices += int(report and (system or not self.root))
                    total += 1
                    assert access(0x68) == ctl | (0 if forwarded else level << 16)
                    signaled = int(report and serr and uncorrectable)
                    assert access(4) == 0x100000 | cmd | signaled << 30
                    if self.root:
                        assert access(0x1c) >> 16 == int(forwarded and uncorrectable) << 14
                    assert self.writes == writes and self.bad == bad and not self.tlps
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE errors: {total} control combinations, {notices} notifications, {self.bad} NAK recoveries")

    def poisoned_writes(self):
        # Base 5.0 sections 2.7.2, 6.2 and 7.5.3.5. The affected
        # registers are read back independently of the error indication.
        access = self.register

        address = self.memory_window()+0x400
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        write = Tlp()
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.requester_id = source
        write.set_addr_be_data(address, b"good")
        self.request(write)
        self.until(lambda: self.writes == 1)
        if not self.root:
            access(0x0c, 16)
        # Block the application read/I/O port. A poisoned I/O write
        # must complete as UR without ever waiting for this port.
        self.stall = 1 << (167+36*self.lanes)
        cases = ((False, False), (True, False))
        if self.root:
            cases += ((False, True), (True, True))
        for nonposted, system in cases:
            if self.root:
                access(0x7c, int(system) << 1)
            for serr, nonfatal in ((0, 0), (0, 1), (1, 0), (1, 1)):
                cmd = 6 | serr << 8
                ctl = 0x2810 | nonfatal << 1
                access(4, cmd | 0xc0000000)
                if self.root:
                    access(0x1c, 0x80000000 | (access(0x1c) & 0xffff))
                access(0x68, ctl | 0x000f0000)
                assert not access(4) & 0xc0000000 and not access(0x68) & 0xf0000
                if self.root:
                    assert not access(0x1c) & 0x80000000

                req = Tlp()
                req.requester_id, req.ep = source, True
                if nonposted:
                    req.fmt_type = T.IO_WRITE if self.root else T.CFG_WRITE_0
                    req.completer_id, req.tag = dest, 0x313
                    req.set_addr_be_data(0x1040 if self.root else 0x0c, b"bad!")
                else:
                    req.fmt_type = write.fmt_type
                    req.set_addr_be_data(address, b"bad!")
                report = bool(serr or nonfatal)
                self.expected_fault = 1 | int(system and report) << 1
                self.request(req)
                self.until(lambda: not self.expected_fault)
                # A Completion and an error Message can arrive in either order.
                notify = report and not self.root
                replies = [self.receive() for _ in range(int(nonposted)+int(notify))]
                if notify:
                    msg, = (t for t in replies if t.fmt_type == T.MSG_TO_RC)
                    assert msg.code == 0x31
                    self.release(msg)
                if nonposted:
                    cpl, = (t for t in replies if t.is_completion())
                    check_ur(cpl, req, dest, 0, 4)
                    if not self.root:
                        assert access(0x0c) == 16
                assert access(0x68) == ctl | 0x20000
                assert access(4) == (0x100000 | cmd | serr << 30 | int(not self.root) << 31)
                if self.root:
                    assert access(0x1c) >> 16 == 0x8000
                assert self.writes == 1 and not self.tlps and not self.flags & (1 << 23)

        self.stall = 0
        read = Tlp()
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.requester_id, read.tag = source, 0x30f
        read.set_addr_be(address, 4)
        self.request(read)
        rsp = self.receive()
        assert rsp.fmt_type == T.CPL_DATA and rsp.status == CplStatus.SC and rsp.tag == read.tag
        assert rsp.completer_id == dest and rsp.requester_id == source and rsp.data == b"good"
        self.until(lambda: self.limits == self.expected)
        assert not self.bad and not any(d.type == D.NAK for d in self.dllps)
        print(f"PIPE poison: {4*len(cases)} isolated non-fatal events, status, reporting and original data verified")

    def poison_length(self):
        # Base 5.0 2.2.2, 6.2.7.1 and Tables 7-4/7-11. The 128 B
        # receiver has a 37 DW slot. Check PCI status beyond that slot.
        address = self.memory_window()+0x400
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        pci = 0x1c if self.root else 4
        access = self.register

        def reject(body, parity, pending=False, corrupt=False):
            assert len(body) > 37*4
            wire = frame(body, self.seq, self.legacy)
            start = len(self.dllps)
            replies = []
            if corrupt:
                # Flip EP in transit. Retry the original clean header.
                damaged = bytearray(wire)
                damaged[5 if self.legacy else 6] ^= 0x40
                self.send(damaged)
                self.until(lambda: any(d.type == D.NAK for d in self.dllps[start:]))
                replies.append((D.NAK, (self.seq-1) % 4096))
            # The frame is ACKed but discarded before queue admission.
            self.expected_fault = 4
            self.send(wire)
            self.until(lambda: not self.expected_fault and self.ack_seq == self.seq)
            replies.append((D.ACK, self.seq))
            assert [(d.type, d.seq) for d in self.dllps[start:] if d.type in (D.ACK, D.NAK)] == replies
            self.seq = (self.seq+1) % 4096
            clean = 0x2810 | int(pending) << 21
            status = clean | 0x40000 | int(corrupt) << 16
            assert access(0x68) == status
            access(0x68, status)
            assert access(0x68) == clean
            value = access(pci)
            assert value & 0x81000000 == parity, hex(value)
            access(pci, value)
            assert not access(pci) & 0x81000000
            assert self.pending == pending and self.writes == 1 and not self.results and not self.tlps
            return wire

        write, read = Tlp(), Tlp()
        write.fmt_type, read.fmt_type = (T.MEM_WRITE, T.MEM_READ) if self.root else (T.MEM_WRITE_64, T.MEM_READ_64)
        write.requester_id = read.requester_id = source
        write.set_addr_be_data(address, b"keep")
        self.request(write)
        self.until(lambda: self.writes == 1)
        write.set_addr_be_data(address, b"lost"*35)
        reject(write.pack(), 0, corrupt=True)
        write.ep = True
        duplicate = reject(write.pack(), 0x80000000)
        # Replaying the same sequence after RW1C must leave both registers clear.
        start = len(self.dllps)
        self.send(duplicate)
        self.until(lambda: any(d.type == D.ACK for d in self.dllps[start:]))
        assert [(d.type, d.seq) for d in self.dllps[start:] if d.type in (D.ACK, D.NAK)] == [(D.ACK, (self.seq-1) % 4096)]
        assert not access(pci) & 0x81000000 and access(0x68) == 0x2810

        body = bytearray(write.pack())
        body[0] |= 3  # Reserved Type, otherwise complete data and EP.
        reject(body, 0)
        body[0] &= 0xe0
        body[2] |= 0x80
        reject(body, 0)  # Missing advertised digest, still longer than the slot.
        invariant = body.copy()
        invariant[0] |= 1
        body.extend(zlib.crc32(invariant).to_bytes(4, "little"))
        reject(body, 0x80000000)
        read.tag = 0x251
        read.set_addr_be(address, 4)
        self.request(read)
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
        assert c.requester_id == source and c.completer_id == dest and c.data == b"keep"

        remote = 0x80000000 if self.root else 0x42000000
        req = self.trigger(2, command(0, remote, words=35))
        assert req.fmt_type == T.MEM_READ and req.address == remote and req.requester_id == dest and req.length == 35
        self.release(req)
        answer = Tlp.create_completion_data_for_tlp(req, source)
        answer.set_data(b"lost"*35)
        answer.byte_count, answer.lower_address, answer.ep = 140, 0, True
        reject(answer.pack(), 0x80000000, pending=True)
        access(0x3c, 1 << 16) if self.root else access(4, 0x46)
        reject(answer.pack(), 0x81000000, pending=True)
        answer.ep = False
        for data, count in ((bytes(range(128)), 140), (bytes(range(128, 140)), 12)):
            answer.set_data(data)
            answer.byte_count = count
            self.request(answer)
            self.result(remote, int.from_bytes(data, "little"), len(data)//4, count, last=count == 12)
        assert not self.pending and access(0x68) == 0x2810 and not access(pci) & 0x81000000
        assert self.bad == 1 and self.writes == 1 and sum(d.type == D.NAK for d in self.dllps) == 1
        self.until(lambda: self.limits == self.expected)

    def prefix(self):
        # Base 5.0 2.2.10, 2.3 and 3.6.3.1. Both roles support 3-bit
        # Fmt but no prefixes. The DL still ACKs each intact frame.
        address = self.memory_window()+0x640
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        assert self.register(0x84) >> 20 & 3 == 1
        local, end = bytes.fromhex("8e000000"), bytes.fromhex("9e000000")

        def reject(pkt, prefix, retry=False):
            assert pkt.check()
            body = prefix + pkt.pack()
            wire = frame(body, self.seq, self.legacy)
            start = len(self.dllps)
            replies = []
            if retry:
                self.send(frame(body, self.seq, self.legacy, nullify=True))
                for _ in range((self.ack_limit(128)+35)//self.symbols):
                    self.tick()
                assert not self.bad and not any(d.type in (D.ACK, D.NAK) for d in self.dllps[start:])
                damaged = bytearray(wire)
                damaged[-2 if self.legacy else -1] ^= 1
                self.send(damaged)
                self.until(lambda: any(d.type == D.NAK for d in self.dllps[start:]))
                replies.append((D.NAK, (self.seq-1) % 4096))
            # Rejected frames never enter the FC queues. Do not charge
            # the expected credit counters used by Link.accept().
            self.expected_fault = 4
            self.send(wire)
            self.until(lambda: not self.expected_fault and self.ack_seq == self.seq)
            replies.append((D.ACK, self.seq))
            assert [(d.type, d.seq) for d in self.dllps[start:] if d.type in (D.ACK, D.NAK)] == replies
            self.seq = (self.seq+1) % 4096
            status = 0x42810 | int(retry) << 16 | int(pkt.is_completion()) << 21
            assert self.register(0x68) == status
            self.register(0x68, status)
            assert not self.tlps and not self.results

        if not self.root:
            for kind in (T.CFG_WRITE_0, T.CFG_READ_0):
                cfg = Tlp()
                cfg.fmt_type, cfg.requester_id, cfg.completer_id, cfg.tag = kind, ROOT, EP, 0x301
                cfg.set_addr_be(0x10, 4)
                if kind == T.CFG_WRITE_0:
                    cfg.set_data(bytes(4))
                reject(cfg, local)
                assert self.cfg(0x10) == (BASE & 0xffffffff) | 12

        write, read = Tlp(), Tlp()
        write.fmt_type, read.fmt_type = (T.MEM_WRITE, T.MEM_READ) if self.root else (T.MEM_WRITE_64, T.MEM_READ_64)
        write.requester_id = read.requester_id = source
        write.set_addr_be_data(address, b"keep")
        self.request(write)
        self.until(lambda: self.writes == 1 and self.limits == self.expected)
        write.set_addr_be_data(address, b"lost")
        if self.root:
            reject(write, local)
        reject(write, local+end, retry=True)
        read.tag = 0x251
        read.set_addr_be(address, 4)
        reject(read, end)
        assert not self.np_accesses and self.writes == 1
        self.request(read)
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
        assert c.requester_id == source and c.completer_id == dest
        assert c.byte_count == 4 and c.lower_address == address & 127 and c.data == b"keep"

        remote = 0x80000000 if self.root else 0x42000000
        req = self.trigger(2, command(0, remote))
        assert req.fmt_type == T.MEM_READ and req.address == remote and req.requester_id == dest
        self.release(req)
        answer = Tlp.create_completion_data_for_tlp(req, source)
        answer.set_data(b"lost")
        answer.byte_count, answer.lower_address = 4, 0
        reject(answer, end)
        assert self.pending
        answer.set_data(b"good")
        self.request(answer)
        self.result(remote, int.from_bytes(b"good", "little"), 1)
        self.until(lambda: not self.pending)
        assert self.register(0x68) == 0x2810 and self.bad == 1 and self.writes == 1
        self.until(lambda: self.limits == self.expected)

    def digest(self):
        # Base 5.0 sections 2.2.3 and 2.7.1. This profile does not
        # advertise ECRC checking. TD still has to match the size.
        base = self.memory_window()
        ctl = 0x5810 | (self.payload.bit_length()-8) << 5

        def device(value=None):
            return self.register(0x68, value)

        def deliver(packet, td=True, tail=True, flip=False):
            body = digest_body(packet, td, tail, flip)
            if td != tail:
                self.expected_fault = 4
            self.request(packet, body=body)
            if td != tail:
                self.until(lambda: not self.expected_fault)
                # Failed Completions keep Transactions Pending set
                # even when the host clears Fatal Error Detected.
                expected = ctl | int(packet.is_completion()) << 21
                assert device() == expected | 0x40000
                device(ctl | 0x40000)
                assert device() == expected
                assert not self.tlps and not self.results

        device(ctl)
        assert device() == ctl
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        write, read = Tlp(), Tlp()
        write.requester_id = read.requester_id = source
        write.fmt_type, read.fmt_type = ((T.MEM_WRITE, T.MEM_READ) if self.root else
                                         (T.MEM_WRITE_64, T.MEM_READ_64))
        read.tag = 0x322
        image = bytes((37*i + (i >> 8)*23) & 255 for i in range(self.payload))
        write.set_addr_be_data(base, image)
        read.set_addr_be(base, len(image))
        deliver(write)
        self.until(lambda: self.writes == 1)
        # Both forms of size mismatch must leave memory untouched.
        write.set_addr_be_data(base, bytes(64))
        for packet in (write, read):
            deliver(packet, tail=False)
            deliver(packet, td=False)
        deliver(read, flip=True)
        cpl = self.receive()
        assert cpl.fmt_type == T.CPL_DATA and cpl.status == CplStatus.SC
        assert cpl.tag == read.tag and cpl.requester_id == source and cpl.completer_id == dest
        assert cpl.byte_count == len(image) and cpl.lower_address == 0 and cpl.data == image
        assert self.writes == 1 and device() == ctl

        # A malformed Completion must leave the Tag live. On the valid
        # response, bytes beyond the last data DW must be zero.
        remote = 0x80000000 if self.root else 0x42000000
        req = self.trigger(2, command(0, remote, words=4))
        assert req.fmt_type == T.MEM_READ and req.address == remote and req.requester_id == dest
        self.release(req)
        answer = Tlp.create_completion_data_for_tlp(req, source)
        answer.set_data(image[:16])
        answer.byte_count, answer.lower_address = 16, 0
        deliver(answer, tail=False)
        deliver(answer, td=False)
        deliver(answer, flip=True)
        self.result(remote, int.from_bytes(image[:16], "little"), 4, 16)
        assert device() == ctl and not self.results
        self.until(lambda: self.limits == self.expected)
        assert not self.bad and not any(d.type == D.NAK for d in self.dllps)
        print(f"PIPE digest: {self.payload} B data, ignored ECRC changes, six TD errors and live Tag verified")

    def elastic_pair(self, write, cross=False):
        # Base 4.2.7.3. Start four symbols before the next deadline.
        # The write crosses two deadlines, so both sets follow END.
        # With five extra symbols, lane 1 still has END before COM SKP COM.
        # Eight instead align COM SKP COM D in one W32 beat (x1 ends in K.STP).
        self.until(lambda: self.elastic.count == 3 and self.sent == 319)
        assert len(self.elastic.queue[-1]) == self.elastic.delay[-1]*self.symbols+(5 if cross else 8)
        packet = frame(write.pack(), self.seq, True)
        assert write.check() and len(packet) % self.size == 0
        self.charge(write)
        self.offset = 0
        self.send(packet)
        self.seq = (self.seq+1) % 4096
        self.skip()
        self.skip()
        assert self.elastic.count == 5 and self.sent < 320
        # The next request's cumulative Ack also covers this write.
        self.offset = 0

    def training_stripe(self):
        # On lane 1 after a bare COM, address
        # bytes at offsets 8 and 10 of a 3DW header become TS bytes 6
        # and 7. The even payload bytes supply the remaining identifiers.
        codec = Gen1Codec()
        masks = bytes(codec.next_byte() for _ in range(15))
        code = self.TS2 if self.root else self.TS1
        if self.speed == 2:
            code ^= 0xff
        address = (0xc1000000 if code & 0x80 else 0x41000000) | (code ^ masks[6]) << 8
        data = bytearray(range(128))
        data[:16:2] = bytes(code ^ x for x in masks[7:])
        packet = Tlp()
        packet.requester_id = EP if self.root else ROOT
        packet.fmt_type = T.MEM_WRITE
        packet.set_addr_be_data(address, data)
        return packet, code

    def elastic_data(self, mode):
        pair = mode != "normal"
        cross = mode == "cross"
        alias = mode == "alias" or cross

        def symbols(words, lane):
            base = 36*lane
            return [(w >> (base+8*j) & 255) | (w >> (base+32+j) & 1) << 8
                    for w in words for j in range(4)]

        def completion(read, data):
            c = self.receive()
            assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
            assert c.requester_id == source and c.completer_id == dest and c.data == data
            assert c.byte_count == len(data) and c.lower_address == 0

        if alias:
            extra, code = self.training_stripe()
            address = extra.address & ~4095
            if self.root:
                self.memory_window()
            else:
                self.cfg(0x10, address)
                self.cfg(0x14, 0)
                self.cfg(4, 6)
        else:
            address = self.memory_window()
        if pair:
            self.register(0x68, 0x58b0)
            # A 3DW header on x2 needs one fewer data DW for an exact beat.
            size = 2048*self.lanes-(4 if (self.root or alias) and self.lanes == 2 else 0)
        else:
            address += 0x500
            size = 128
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        if cross:
            short, long = [], []

            class Crossing(ElasticChannel):
                write_at = None

                def transfer(channel, word, packed, *, adjust):
                    word, data = super().transfer(word, packed, adjust=adjust)
                    # Check both RxStatus edits on the actual beats containing COM.
                    status = word >> (171+36*2) & 0x63
                    if channel.count == 5 and len(short) < 5:
                        assert status == (2 << 5, 0, 2, 0, 0)[len(short)]
                        short.append(data)
                    if channel.count == 6 and len(long) < 4:
                        assert status == (1 << 5, 1, 0, 0)[len(long)]
                        long.append(data)
                    if self.writes == 3 and channel.write_at is None:
                        channel.write_at = len(self.buf)
                    return word, data

            self.elastic = Crossing(self, spacing=2)
            # Net edits per lane before the pair: +4/+5. Both lose the
            # last SKP. The next COM reaches lane 0 in slot 3.
            self.elastic.edits = ((5, 1), (4, 0), (4, 0), (1, 0), (1, (-1, -1)),
                                  (5, (1, 1)), (1, (0, -1)))
        else:
            self.elastic = ElasticChannel(self, spacing=2 if alias else 1, limits=True)
        if alias:
            # Delay lane zero by two words before SKP adjustments.
            self.elastic.delay.reverse()
            self.elastic.queue.reverse()
        if pair and not cross:
            self.elastic.edits = ((5, 1), (5, 1), (5, 0), (1, 0), (1, -1), (1, -1))
        sets = len(self.elastic.edits)
        writes = 1 if pair else sets
        for i in range(writes):
            payload = bytes((i*31+k+17*(k >> 8)) % 256 for k in range(size))
            write = Tlp()
            write.requester_id = source
            write.fmt_type = T.MEM_WRITE if self.root or alias else T.MEM_WRITE_64
            write.set_addr_be_data(address, payload)
            if pair:
                self.elastic_pair(write, cross)
                if alias:
                    self.request(extra)
                    words = short if cross else self.elastic.pair_words
                    lane0, lane1 = symbols(words, 0), symbols(words, 1)
                    if cross:
                        assert lane1[0] == 0x1fd
                        lane1 = lane1[1:]
                        assert lane0[8:12] == [0x1bc, 0x11c, 0x1bc, 0x1fb]
                    else:
                        assert lane0[6:11] == [0x1bc, 0x11c, 0x1bc, 0x11c, 0x1fb]
                    assert lane1[:3] == [0x1bc, 0x11c, 0x1bc] and all(s < 256 for s in lane1[3:])
                    assert (lane1[8] ^ code) & 0x80
                    assert lane1[9:18] == [code]*9
                    pos = extra.address-address
                    payload = payload[:pos]+extra.data+payload[pos+len(extra.data):]
                    print(f"PIPE lane 1: COM SKP COM, TS identifier {code:02x} x9, lane 0 STP at symbol {lane0.index(0x1fb)}")
            else:
                if self.legacy:
                    self.until(lambda: self.sent == 320)
                    self.offset = 0
                else:
                    for _ in range(1600):
                        self.tick()
                        if self.elastic.count > i:
                            break
                    else:
                        raise TimeoutError("missing SKP on the receive channel")
                self.request(write)
            read = Tlp()
            read.requester_id, read.tag = source, 0x310+i
            read.fmt_type = T.MEM_READ if self.root or alias else T.MEM_READ_64
            read.set_addr_be(address, len(payload))
            if cross:
                # The Ack can follow the long CplD. Let the next write's
                # cumulative Ack cover this read so the two can overlap.
                self.charge(read)
                self.send(frame(read.pack(), self.seq, True))
                self.seq = (self.seq+1) % 4096
                # After six SKPs the next STP shares a beat with SKP 5 and 6.
                self.until(lambda: self.sent == 320)
                self.offset = 0
                # Return a whole group of four scaled data credits.
                write.set_addr_be_data(address+0xf80, bytes(range(64)))
                self.request(write)
                assert self.elastic.write_at is not None and 8 < self.elastic.write_at < 0xf80
                extended = [0x1bc]+[0x11c]*6
                assert symbols(long, 0)[7:15] == extended+[0x1fb]
                lane1 = symbols(long, 1)
                assert lane1[:7] == extended and lane1[7] < 256
            else:
                self.request(read)
            completion(read, payload)
            if cross:
                read.tag += 1
                read.set_addr_be(write.address, 64)
                self.request(read)
                completion(read, write.data)
                print(f"PIPE END COM SKP COM, six SKPs across three beats, 64 B written at CplD byte {self.elastic.write_at}")
            assert self.writes == i+1+alias+cross and not self.bad and not self.elastic.skip_left
        self.until(lambda: self.limits == self.expected and self.elastic.count >= sets)
        assert not any(d.type == D.NAK for d in self.dllps)
        assert self.writes == writes+alias+cross and not self.tlps and not self.bad
        if pair and self.symbols == 4 and not cross:
            assert self.elastic.paired
        if not self.legacy:
            ends = (0xe1,) if self.speed == 3 else (0xe1, 0x78)
            assert self.elastic.extremes == {(head, flags, length) for head in ends
                                             for flags, length in ((8, 24), (18, 0))}
        assert pair or self.elastic.count == sets
        assert all(len(q) == d*self.symbols for q, d in zip(self.elastic.queue, self.elastic.delay))
        print(f"PIPE elastic: {sets} variable SKP sets, {writes*size+64*cross} bytes verified, delays {self.elastic.delay}")

    def credit_window(self):
        # The peer starts with PH=4, PD=32, NPH=16 and NPD=4. Count in
        # actual credit units here, independently of the wire scaling.
        self.memory_window()
        if self.root:
            self.register(0x1c, 0x1010)
            self.register(4, 7)
        self.until(lambda: self.limits == self.expected)
        source, dest = (ROOT, EP) if self.root else (EP, ROOT)
        self.remote_base = 0x80000000 if self.root else 0x42001000
        self.offer, self.offering = 0, 36

        def update(pool, headers, data, fault=None):
            posted = pool == D.UPDATE_FC_P
            h, d = (2, 3) if posted else (3, 2)
            fc = Dllp()
            fc.type = pool
            fc.hdr_fc = headers//(4 if posted else 16) if self.scale_code else headers
            fc.data_fc = data//(16 if posted else 4) if self.scale_code else data
            fc.hdr_scale, fc.data_scale = (h, d) if self.scale_code else (0, 0)
            if fault == "vc":
                fc.vc = 1
            # Even interpreting the illegal update at unity scale would
            # release the blocked request. A changed scale must not do so.
            if fault == "header":
                fc.hdr_fc, fc.hdr_scale = 32, 1
            if fault == "data":
                fc.data_fc, fc.data_scale = 64, 1
            if fault == "crc":
                self.expected_fault = 16
                raw = bytearray(fc.pack_crc())
                raw[-1] ^= 1
                self.send(self.dllp_frame(raw))
            else:
                if fault in ("header", "data"):
                    self.expected_fault = 68  # FC Protocol Error and Fatal
                self.control(fc)
            self.until(lambda: not self.expected_fault)

        def blocked(count):
            for _ in range(16):
                self.tick()
            assert self.offer == count and not self.tlps, (count, self.offer)

        # ACK and UpdateFC arrive separately. Replaying the first group
        # at PH=0 must consume no extra header or data.
        p, np = D.UPDATE_FC_P, D.UPDATE_FC_NP
        for start in range(0, 36, 4):
            if start:
                if start == 4:
                    for fault in ("vc", "crc", "header") if self.scale_code else ("vc", "crc"):
                        update(p, 8, 32, fault)
                        blocked(start)
                update(p, start+4, 32)
                if start == 32:
                    blocked(start)
                    if self.scale_code:
                        update(p, 36, 48, "data")
                        blocked(start)
                    update(p, 36, 48)
            self.until(lambda: len(self.tlps) >= 4)
            group = []
            for i in range(start, start+4):
                seq, packet = self.tlps.popleft()
                assert seq == self.dut_seq and packet.fmt_type == T.MEM_WRITE and packet.requester_id == source
                assert packet.address == self.remote_base+4*i and packet.data == (0xd7000000+i).to_bytes(4, "little")
                group.append((seq, packet.pack()))
                self.dut_seq = (seq+1) % 4096
            if start == 0:
                self.control(Dllp.create_nak((group[0][0]-1) % 4096))
                self.until(lambda: len(self.tlps) >= 4)
                assert [(n, t.pack()) for n, t in self.tlps] == group
                self.tlps.clear()
            self.control(Dllp.create_ack(group[-1][0]))
            blocked(start+4)

        # Root Ports additionally exhaust NP data using I/O Writes. The
        # fifth waits for data, and the seventeenth request for a header.
        for i in range(17):
            io = self.root and i < 5
            address = (0x1100 if io else self.remote_base+256)+4*i
            self.hold_req = 1 << 33 | command(5 if io else 0, address, i)
            if i == 16 or io and i == 4:
                blocked(36)
                assert self.hold_req
                h, d = (16, 8) if io else (32, 8 if self.root else 4)
                if self.scale_code:
                    update(np, h, d, "data" if io else "header")
                    blocked(36)
                    assert self.hold_req
                update(np, h, d)
            self.until(lambda: not self.hold_req)
            req = self.receive()
            assert req.requester_id == source and req.address == address and req.length == 1
            assert req.fmt_type == (T.IO_WRITE if io else T.MEM_READ)
            answer = Tlp.create_completion_for_tlp(req, dest, not io)
            answer.byte_count = 4
            if io:
                assert req.data == i.to_bytes(4, "little")
            else:
                answer.set_data((i+1).to_bytes(4, "little"))
                answer.lower_address = address & 127
            self.request(answer)
            self.result(address, 0 if io else i+1, int(not io), 4, answer.lower_address)

        # A corrupt update sets Correctable. Changed scales set Fatal.
        flags = 0x10000 | (0x40000 if self.scale_code else 0)
        assert self.register(0x68) == flags | 0x2810
        self.register(0x68, flags | 0x2810)
        assert self.register(0x68) == 0x2810
        self.until(lambda: self.limits == self.expected)
        assert not self.bad and not self.tlps and not any(d.type == D.NAK for d in self.dllps)
        print(f"PIPE credits: 36 writes, 4 replays at PH=0, 17 NP, {5 if self.root else 0} I/O Writes")

    def ack_short_writes(self, consumed):
        while self.tlps:
            seq, pkt = self.tlps.popleft()
            assert seq == self.dut_seq and pkt.fmt_type == T.MEM_WRITE
            assert pkt.requester_id == (ROOT if self.root else EP)
            assert pkt.address == self.remote_base+4*consumed
            assert pkt.length == 1 and pkt.first_be == 15 and pkt.last_be == 0
            assert pkt.data == (0xd7000000+consumed).to_bytes(4, "little")
            self.dut_seq += 1
            consumed += 1
        self.control(Dllp.create_ack(self.dut_seq-1))
        return consumed

    def busy_ack(self, write, index):
        # Split the original Posted credit grant over three recoveries.
        # Start measuring only after two reverse TLPs appeared on PIPE.
        self.remote_base = 0x80000000 if self.root else 0x42001000
        self.offering = self.BURST//3
        stop = index*self.offering
        consumed = self.offer = stop-self.offering
        self.until(lambda: len(self.tlps) >= 2)
        self.ack_times = []
        self.charge(write)
        self.send(frame(write.pack(), self.seq, True))
        end = self.peer_end  # The rolling ACKs below also update peer_end.
        while consumed < stop:
            self.until(lambda: len(self.tlps) >= min(4, stop-consumed))
            consumed = self.ack_short_writes(consumed)
        assert self.offer == consumed == stop and not self.offering
        self.until(lambda: any(n == self.seq for n, _ in self.ack_times))
        at = next(t for n, t in self.ack_times if n == self.seq)
        self.ack_times = None
        self.seq += 1
        # Aligned DLLPs occupy one symbol at x8/x16. A write must
        # precede the Ack and follow it, with at most one intervening DLLP.
        starts = {a for a, b in self.intervals if a < b}
        assert at-self.symbols in starts
        following = at+self.symbols
        if (following, following) in self.intervals:
            following += self.symbols
        assert following in starts
        return end, at

    def ack_recovery(self, busy=False):
        # Base 5.0 3.6.3.1, Tables 3-7/8. Keep RxDataValid continuous
        # even during same-speed Recovery, including the PIPE SKP edit.
        base = self.memory_window()+0x500
        assert self.register(0x68) & 0xe0 == 0
        write = Tlp()
        write.requester_id = EP if self.root else ROOT
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        self.power_check = True
        speed, nominal = self.speed, self.ack_limit(128)

        def measure(index):
            write.set_addr_be_data(base+32*index, bytes(range(24*index, 24*index+24)))
            # END in the first symbol time of its last PIPE word.
            self.offset = 2 if self.lanes == 16 else 3
            self.intervals.clear()
            if busy and index:
                end, at = self.busy_ack(write, index)
            else:
                seq = self.seq
                self.request(write)
                assert self.ack_seq == seq
                end, at = self.peer_end, self.ack_start
            elapsed = at-end
            limit = self.delay_limit(end, nominal)
            self.until(lambda: self.writes == index+1 and self.limits == self.expected)
            print(f"PIPE Gen{self.speed} x{self.lanes} Recovery count {index}: "
                  f"END {end:g}, ACK SDP {at:g}, {elapsed:g}/{limit:g} symbols (nominal {nominal})")
            return elapsed, limit

        samples = [measure(0)]
        # Two prior insertions leave four symbols queued. A Retimer and
        # the local PHY then remove SKPs before the first TS1. Gen2
        # sends its mandatory EIEOS immediately before the scheduled SKP.
        for index in range(1, 4 if busy else 2):
            self.elastic = ElasticChannel(self, spacing=0)
            # First leave lane zero on the direct path, one symbol
            # behind its peers. Then fill and reuse all lane FIFOs.
            split = busy and index == 1
            if split:
                remove = (0,)+(-1,)*(self.lanes-1)
                drain = (-1,)+(0,)*(self.lanes-1)
                self.elastic.edits = ((4, 1), (4, 1), (2, remove), (1, drain))
            else:
                self.elastic.edits = ((4, 1), (4, 1), (2, -1), (2, -1))
            due = 316 if self.speed == 2 else 320
            self.until(lambda: self.elastic.count == 2 and self.sent == due)
            self.resume(sleeping=False)
            assert self.speed == speed
            word, data = self.elastic.removal
            for i in range(self.lanes):
                direct = split and i == 0
                status = word >> (168+36*self.lanes+5*i) & 31
                expected = 0xf_bc1c_1cbc if direct else 0x7_00bc_1cbc | self.number << 24
                assert status == (0 if direct else 2 << 3) and data >> (36*i) & 0xf_ffffffff == expected
            # The fourth set drains the peer FIFO before timing END.
            self.until(lambda: self.elastic.count == 4)
            assert not any(self.elastic.queue)
            self.elastic = None
            samples.append(measure(index))
        read = Tlp()
        read.requester_id = write.requester_id
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.set_addr_be(base, 32*len(samples))
        self.request(read)
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
        assert c.requester_id == write.requester_id and c.completer_id == (ROOT if self.root else EP)
        assert c.byte_count == len(c.data) == 32*len(samples) and c.lower_address == (base & 127)
        for i in range(len(samples)):
            assert c.data[32*i:32*i+24] == bytes(range(24*i, 24*i+24))
        self.until(lambda: self.limits == self.expected)
        assert self.writes == len(samples) and not self.bad and not any(d.type == D.NAK for d in self.dllps)
        assert all(0 <= delay <= limit for delay, limit in samples), samples

    def ack_duplex(self):
        # Lose Acks in both directions, but deliver each UpdateFC. The RP
        # must start its own replay while receiving duplicate writes.
        base = self.memory_window()
        self.register(0x68, 0x58b0)
        assert self.register(0x68) & 0xe0 == 0xa0
        self.hold_req = 1 << 33 | command(1, 0x80000000, 0xd7000000)
        self.until(lambda: self.tlps)
        seq, first = self.tlps.popleft()
        end = self.tlp_end
        assert seq == self.dut_seq and first.fmt_type == T.MEM_WRITE and first.requester_id == ROOT
        assert first.address == 0x80000000 and first.data == bytes.fromhex("000000d7")
        self.release(first)
        self.advertise(D.UPDATE_FC_NP, self.grant[D.UPDATE_FC_NP])

        # A 24-byte frame fills twelve x2 symbol times. Align STP
        # and let send() insert the normal SKP ordered sets.
        writes = []
        image = b"".join((0x9a000000+i).to_bytes(4, "little") for i in range(512))
        write = Tlp()
        write.fmt_type, write.requester_id = T.MEM_WRITE, EP
        for i in range(512):
            self.until(lambda: i < min(self.limits[D.UPDATE_FC_P]))
            write.set_addr_be_data(base+4*i, image[4*i:4*i+4])
            self.charge(write)
            writes.append(frame(write.pack(), self.seq, True))
            self.offset = 0
            self.send(writes[-1])
            if not i:
                peer_end = self.peer_end
            self.seq += 1
        self.until(lambda: self.writes == len(writes) and self.limits == self.expected and
                   self.ack_seq == self.seq-1)

        # Both timers use the 24,000..31,000 ST window (3.6.2.1).
        assert self.time-end < 24000
        self.ack_times = []
        self.waiting_timeout = True
        for at in (6400, 12800, 19200, 26000):
            while self.time-end < at:
                self.tick()
            for kind, pair in self.grant.items():
                self.advertise(kind, pair)
        assert not self.ack_times
        ends = deque()
        for packet in writes:
            self.offset = 0
            self.send(packet)
            ends.append(self.peer_end)
        start = ends[0]+1-len(writes[0])//self.lanes
        self.until(lambda: self.tlps)
        self.waiting_timeout = False
        replay = self.tlp_start-end
        assert self.timeouts == 1 and 24000 <= start-peer_end <= 31000
        assert start <= self.tlp_start <= ends[-1] and 24000 <= replay <= self.delay_limit(end, 31000), replay
        assert self.receive().pack() == first.pack()
        for kind, pair in self.grant.items():
            self.advertise(kind, pair)
        # Cumulative Acks share one sequence number. Measure each END
        # against the next such Ack, allowing the final replies to drain.
        limit = self.ack_limit(self.payload)
        for _ in range(limit//4+2):
            self.tick()
        # Both 8 B DLLPs and 24 B writes fill whole x2 PIPE words.
        # The receive END is on the sampling edge. The transmit SDP
        # starts a word timestamped at its last symbol. Compare the
        # sampling edges even when RxValid and TxValid are out of phase.
        ends = deque(end-(self.symbols-1) for end in ends)
        assert self.ack_times and self.ack_times[0][1] > ends[0]
        worst = 0
        for number, at in self.ack_times:
            assert number == self.seq-1
            while ends and ends[0] < at:
                origin = ends.popleft()
                delay = at-origin
                assert delay <= self.delay_limit(origin, limit), (origin, at)
                worst = max(worst, delay)
        assert not ends
        print(f"PIPE duplex: replay STP after {replay:g} ST, {len(self.ack_times)} duplicate ACKs, "
              f"longest END to ACK sample {worst:g} ST")
        self.ack_times = None
        read = Tlp()
        read.fmt_type, read.requester_id = T.MEM_READ, EP
        read.set_addr_be(base, len(image))
        self.request(read)
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.data == image
        assert (c.requester_id, c.completer_id, c.tag) == (EP, ROOT, read.tag)
        assert (c.byte_count, c.lower_address, c.bcm) == (len(image), 0, 0)
        self.until(lambda: self.limits == self.expected)
        assert self.writes == len(writes) and not self.bad and not self.tlps
        assert not any(d.type == D.NAK for d in self.dllps)

    def first_after_init(self):
        # receive() checks sequence zero and LCRC. The EP's first
        # response is a Config0 Completion, the RP initiates a write.
        if self.root:
            self.memory_window()
            write = self.trigger(2, command(1, 0x80000000, 0xd7000000))
            assert write.fmt_type == T.MEM_WRITE and write.requester_id == ROOT
            assert write.address == 0x80000000 and write.data == bytes.fromhex("000000d7")
            self.release(write)
        assert self.register(0x68) == 0x52810
        self.until(lambda: self.limits == self.expected)
        assert not self.bad and not any(d.type == D.NAK for d in self.dllps)

    def ack_window(self):
        # Base 5.0 sections 3.5 and 3.6.2.2. Retain four unacknowledged
        # Completions, then request only the suffix not covered by ACKs.
        base = self.memory_window()+0x500
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        write = Tlp()
        write.requester_id = source
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.set_addr_be_data(base, bytes(range(128)))
        self.request(write)
        self.until(lambda: self.writes == 1 and self.limits == self.expected)

        def control(kind, seq, damage=False):
            # Intentionally fill the Reserved bits with ones. Compute
            # a valid CRC even for a completely unknown Type encoding.
            data = bytes([kind, 0xff, 0xf0 | (seq >> 8), seq & 255])
            check = ((~crc16(data) & 0xffff) ^ damage).to_bytes(2, "little")
            return self.dllp_frame(data+check)

        prior = (self.dut_seq-1) % 4096
        self.send_frames([control(0, prior), control(0x31, 0), control(0xff, 0)])
        original = []
        for i in range(4):
            read = Tlp()
            read.requester_id, read.tag = source, 0x312+i
            read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
            read.set_addr_be(base+32*i, 32)
            self.request(read)
            self.until(lambda: self.tlps)
            seq, c = self.tlps.popleft()
            assert seq == (self.dut_seq+i) % 4096 and c.fmt_type == T.CPL_DATA
            assert c.completer_id == dest and c.requester_id == source and c.tag == read.tag
            assert c.status == CplStatus.SC and c.byte_count == 32 and c.lower_address == 32*i
            assert c.data == write.data[32*i:32*i+32]
            original.append((seq, c.pack()))

        a, b, _, last = (n for n, _ in original)
        # A corrupt ACK is a Bad DLLP. Well-formed out-of-window
        # ACK/NAK are Data Link Protocol Errors. None releases a slot.
        for fault, packet in ((16, control(0, last, True)), (36, control(0, (last+1) % 4096)),
                              (36, control(0x10, (prior-1) % 4096))):
            self.expected_fault = fault
            self.send_frames([packet])
            self.until(lambda: not self.expected_fault)
            for _ in range(16):
                self.tick()
            assert not self.tlps

        # The last four DLLPs fit one x16 W32 beat. The ACK for a
        # goes backwards even with the first ACK for b in that beat.
        self.expected_fault = 36
        self.offset = 0
        self.send_frames([control(0, prior), control(0, a), control(0x32, 0), control(0, a),
                          control(0, b), control(0, a), control(0, b), control(0x10, b)])
        self.until(lambda: not self.expected_fault and len(self.tlps) >= 2)
        assert [(n, c.pack()) for n, c in self.tlps] == original[2:]
        self.tlps.clear()
        self.dut_seq = (last+1) % 4096
        self.control(Dllp.create_ack(last))
        self.control(Dllp.create_ack(last))
        # Advance past any partially transmitted replay before reading
        # local Root Port registers. The next wire sequence must be new.
        read.tag += 1
        read.set_addr_be(base, 128)
        self.request(read)
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
        assert c.requester_id == source and c.completer_id == dest and c.data == write.data
        assert self.register(0x68) == 0x52810
        self.register(0x68, 0x12810)
        assert self.register(0x68) == 0x42810
        self.register(0x68, 0x42810)
        assert self.register(0x68) == 0x2810
        self.until(lambda: self.limits == self.expected)
        assert not self.bad and self.writes == 1 and not any(d.type == D.NAK for d in self.dllps)
        print("PIPE ACK window: Bad DLLP, three protocol errors, exactly two Completions replayed")

    def write_boundary(self, bad_skp):
        # Interrupt one write and damage only the symbols after the next.
        address = self.memory_window()+0x2c0
        source = EP if self.root else ROOT
        # A 64-byte frame spans at least two words even at x8.
        size = (44 if self.root else 40) if bad_skp else (12 if self.root else 8)
        image = bytes(range(2*size))
        write = Tlp()
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.requester_id = source
        lane = 1 << (self.first_pin+(0 if self.reverse else self.lanes-1))

        def check_status(lane_mask):
            assert self.register(0x128) == lane_mask
            if lane_mask:
                self.register(0x128, lane_mask)
                assert self.register(0x128) == 0
            dev = self.register(0x68)
            assert dev >> 16 & 15 == 1
            self.register(0x68, dev & 0xffff | 0x10000)
            assert not self.register(0x68) & 0xf0000

        for after in (False, True):
            write.set_addr_be_data(address+after*size, image[after*size:(after+1)*size])
            if bad_skp:
                self.skp_at_write(write, after, bad_skp)
                check_status(1 << (self.first_pin+(self.lanes-1 if self.reverse else 0)))
                continue
            packet = frame(write.pack(), self.seq, True)
            assert len(packet) == 32
            # wire() applies the status bits to the final PIPE beat of its
            # four symbol times. Keep STP on logical Lane 0.
            if after:
                self.charge(write)
                start = (-len(packet)-self.symbols*self.lanes) % self.size
                fault = start+len(packet)
            else:
                start = max(0, 3-self.symbols)*self.lanes
                fault = self.size if self.symbols == 4 and self.lanes == 1 else 0
            wire = bytes(start)+packet
            wire += bytes(self.symbols*self.lanes if after else -len(wire) % self.size)
            keys = (1 << start) | (1 << (start+len(packet)-1))
            status = 3 << (171+36*self.lanes+5*(self.lanes-1))
            # On a 32-bit Root Port clear the physical Lane Status on
            # the next clock, before the DL reports the framing error.
            clear = self.root and self.symbols == 4 and self.divider == 1 and not after
            if clear and fault+self.size >= len(wire):
                wire += bytes(self.size)
            self.skip()
            begin = len(self.dllps)
            self.expected_fault = 256
            for i in range(0, len(wire), self.size):
                action = status if i <= fault < i+self.size else 0
                if clear and i == fault+self.size:
                    action = 1 << 41 | command(0, 0x128, lane)
                self.data_word(wire[i:i+self.size], keys >> i, action)
                if clear and i == fault+self.size:
                    assert int(self.csr, 16) == lane
            self.until(lambda: not self.flags & (1 << 26))
            assert not self.expected_fault
            self.resume(sleeping=False)
            expect = [(D.ACK, self.seq)] if after else [(D.NAK, (self.seq-1) % 4096), (D.ACK, self.seq)]
            self.until(lambda: any(d.type == expect[0][0] for d in self.dllps[begin:]))
            assert self.writes == (2 if after else 0)
            if after:
                self.seq = (self.seq+1) % 4096
            else:
                self.request(write)
            self.until(lambda: self.writes == 1+after and self.limits == self.expected)
            seen = [(d.type, d.seq) for d in self.dllps[begin:] if d.type in (D.ACK, D.NAK)]
            assert seen == expect, (seen, expect)
            check_status(0 if clear else lane)
        if not bad_skp and self.symbols == 4 and self.divider == 1 and 2 <= self.lanes <= 8:
            image += bytes(range(2*size, 3*size))
            write.set_addr_be_data(address+2*size, image[-size:])
            self.skp_at_write(write, True, False)
            check_status(1 << (self.first_pin+(self.lanes-1 if self.reverse else 0)))
        read = Tlp()
        read.requester_id = source
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.set_addr_be(address, len(image))
        self.request(read)
        # Starting at offset 64, the longer pair needs a second CplD.
        for i in range(0, len(image), 64):
            cpl = self.receive()
            assert cpl.status == CplStatus.SC and cpl.tag == read.tag
            assert cpl.lower_address == (address+i) & 127 and cpl.byte_count == len(image)-i
            assert cpl.data == image[i:i+64]
        assert self.writes == len(image)//size and not self.bad
        print("PIPE write boundary: interrupted write replayed, complete write retained, readback verified")

    def pm_skp(self):
        self.power_check = True
        self.eios = 0
        self.cfg(0x44, 3)  # D3hot, ACK the Completion without forcing replay
        self.until(lambda: any(d.type == D.PM_ENTER_L1 for d in self.dllps))
        self.until(lambda: self.sent == 319)
        # The Ack ends on the last symbol before the scheduled SKP.
        # Preserve COM and all three SKPs. Only Lane 0 reports disparity.
        ack = Dllp()
        ack.type = D.PM_REQ_ACK
        self.offset = 4 - 8//self.lanes
        self.idle_q = 0
        self.watch_p0 = True
        self.control(ack)
        assert self.sent == 320 and self.peer_end == self.time and self.flags & (1 << 26)
        self.expected_fault = 256
        self.wire(3 << (171+36*self.lanes) | 15 << 34 | self.SKP)
        self.tx.reset()
        self.sent = 1

        # At four PCLKs per word PM entry has already started. At
        # lower ratios the Receiver Error still reaches the EP in L0.
        left_l0 = not self.flags & (1 << 26)
        assert left_l0 == (self.divider == 4) and not self.expected_fault and not self.eios
        for _ in range(64):
            if self.last == (self.TS1, self.number, 0, 0):
                break
            self.control(ack)
        else:
            raise TimeoutError("no Recovery TS1 after PM Ack and faulty SKP")
        assert not self.flags & (1 << 26)
        self.resume(sleeping=False, refresh=True)
        self.watch_p0 = False
        assert self.eios == int(left_l0) and self.limits == self.expected
        print(f"PIPE PM Ack: {self.eios} EIOS, {self.idle_q/4:g} ns idle in P0 before Recovery")
        self.idle_q = None
        self.sleep(False)  # Wait for a fresh sequence of PM_Enter_L1 DLLPs.
        self.resume(refresh=True)
        self.pm_config(0)
        assert self.cfg(0x44) & 3 == 0
        assert self.cfg(0x128) == 1 << (self.first_pin + (self.lanes-1 if self.reverse else 0))
        assert self.cfg(0x68) >> 16 & 15 == 1
        self.until(lambda: self.limits == self.expected)
        assert not self.bad and not any(d.type == D.NAK for d in self.dllps)

    def skp_at_write(self, write, after, bad_skp):
        # Unless training follows immediately, delay odd lanes by one
        # word. The first fault interrupts a write. With END present
        # the same fault belongs to the next set.
        packet = frame(write.pack(), self.seq, True)
        assert write.check() and len(packet) % self.size == 0
        train = bad_skp == "train"
        if train:
            # One fewer SKP leaves an extra Idle in deskew. END now
            # occupies the first symbol of the last, partial word.
            self.until(lambda: self.sent == 320)
            self.tx.reset()
            idle = 0 if self.plain else self.tx.next_byte()
            self.wire(7 << 34 | idle << 24 | self.SKP & 0xffffff)
            self.sent = 1
        n = len(packet) if after else len(packet)-self.size
        self.until(lambda: self.sent == 320-n//self.size)
        begin, count = len(self.dllps), self.writes
        self.elastic = ElasticChannel(self, spacing=0 if train else 1)
        if after:
            self.charge(write)
            self.offset = 0
            self.send(packet)
        else:
            for i in range(0, n, self.size):
                self.data_word(packet[i:i+self.size], int(i == 0))
        skp = [self.SKP | 15 << 32]*self.lanes
        status = 3 << (171+36*self.lanes)
        if bad_skp == "symbols":
            # K.COM K.COM K.SKP K.SKP on lane zero, RxStatus=000.
            skp[0] ^= 0xa0 << 8
            status = 0
        self.expected_fault = 256
        self.recovery = True
        self.wire(status, skp)
        self.tx.reset()
        if not after and bad_skp == "disparity":
            # Keep the original tail intact. A receiver that merely
            # removes the SKP would accept a valid LCRC and END.
            self.data_word(packet[n:], 1 << (self.size-1))
        self.sent = 1
        if not train:
            # Stop even lanes while the odd lanes deliver their final word.
            hold = sum(1 << (168+36*self.lanes+5*i) for i in range(0, self.lanes, 2))
            self.wire(hold, [0]*self.lanes)
            self.elastic = None
            self.until(lambda: not self.flags & (1 << 26))
        # With no lane delay every lane sends the exit or training
        # sequence immediately. No later data can fill the partial word.
        self.resume(sleeping=False)
        self.elastic = None
        assert not self.expected_fault

        def reply(start, expected):
            self.until(lambda: any(d.type in (D.ACK, D.NAK) for d in self.dllps[start:]))
            seen = [(d.type, d.seq) for d in self.dllps[start:] if d.type in (D.ACK, D.NAK)]
            assert seen == [expected], (seen, expected, self.writes)

        if after:
            reply(begin, (D.ACK, self.seq))
            if bad_skp:
                self.until(lambda: self.writes == count+1)
                begin = len(self.dllps)
                self.send(packet)
                reply(begin, (D.ACK, self.seq))
            self.seq = (self.seq+1) % 4096
        else:
            reply(begin, (D.NAK, (self.seq-1) % 4096))
            assert self.writes == count
            self.request(write)
        self.until(lambda: self.limits == self.expected)
        assert self.writes == count+1
        print("PIPE SKP fault:", "END retained" if after else "partial write discarded", "across Recovery")

    def sequence_errors(self):
        # Base 5.0 section 3.6.3.1. Probe both sides of the half-space
        # boundary with valid LCRC, then disturb a pending NAK.
        address = self.memory_window()+0x640
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        bad = Tlp()
        bad.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        bad.requester_id = source
        bad.set_addr_be_data(address, b"lost")

        def discard(distance, reply, errors=0, cancel=False, damage=False):
            seq = (self.seq-distance) % 4096
            wire = bytearray(frame(bad.pack(), seq, self.legacy, nullify=cancel))
            if damage:
                wire[-5] ^= 1
            start = len(self.dllps)
            before, writes = self.bad, self.writes
            self.send(wire)
            # Allow a whole ACK interval plus a SKP and the DLLP tail.
            for _ in range((self.ack_limit(128)+35)//4):
                self.tick()
            seen = [(d.type, d.seq) for d in self.dllps[start:] if d.type in (D.NAK, D.ACK)]
            expected = [] if reply is None else [(reply, (self.seq-1) % 4096)]
            assert seen == expected, (distance, seen, expected)
            assert self.bad == before+errors and self.writes == writes
            assert self.limits == self.expected and not self.tlps

        self.until(lambda: self.limits == self.expected)
        discard(0, None, cancel=True)
        discard(2048, D.ACK)
        discard(2049, D.NAK, errors=1)
        discard(4095, None)
        discard(1, D.ACK)
        discard(0, None, cancel=True)
        discard(0, None, errors=1, cancel=True, damage=True)

        # The missing packet reopens NAK scheduling. A second gap
        # followed by a packed pair must still deliver both writes.
        image = b"headbodytail"
        write = Tlp()
        write.fmt_type, write.requester_id = bad.fmt_type, source
        write.set_addr_be_data(address, image[:4])
        self.request(write)
        self.until(lambda: self.writes == 1 and self.limits == self.expected)
        discard(4095, D.NAK, errors=1)
        discard(0, None, errors=1, damage=True)
        frames = []
        for offset in (4, 8):
            write.set_addr_be_data(address+offset, image[offset:offset+4])
            self.charge(write)
            frames.append(frame(write.pack(), self.seq, self.legacy))
            self.seq = (self.seq+1) % 4096
        self.send_frames(frames)
        self.until(lambda: self.ack_seq == (self.seq-1) % 4096 and self.writes == 3 and
                   self.limits == self.expected)
        discard(1, D.ACK)
        read = Tlp()
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.requester_id, read.tag = source, 0x251
        read.set_addr_be(address, len(image))
        self.request(read)
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.tag == read.tag
        assert c.completer_id == dest and c.requester_id == source and c.data == image
        assert self.bad == 4 and self.writes == 3
        assert sum(d.type == D.NAK for d in self.dllps) == 2
        self.until(lambda: self.limits == self.expected)
        print("PIPE sequence: 2048 ACK, 2049 NAK, two gaps, four errors, three writes verified")

    def wrap(self):
        # Both sequence spaces start at zero, with one Completion per
        # setup access. Stop just before rollover in each direction.
        base = self.memory_window()
        self.until(lambda: self.limits == self.expected)
        assert self.seq == self.dut_seq
        self.remote_base = 0x80000000 if self.root else 0x42001000
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        write = Tlp()
        write.fmt_type, write.requester_id = (T.MEM_WRITE if self.root else T.MEM_WRITE_64), source
        image = bytearray(4096)
        pool = D.UPDATE_FC_P
        total = self.offer = 0
        before_wrap = 4094-self.seq
        while total < before_wrap+12:
            crossing = total == before_wrap
            count = min(8, before_wrap-total) if total < before_wrap else 4 if crossing else 8
            self.offering = count
            self.ack_seq = None
            frames = []
            for i in range(count):
                at = 4*((total+i) % 1024)
                data = (0x9a000000+total+i).to_bytes(4, "little")
                image[at:at+4] = data
                write.set_addr_be_data(base+at, data)
                self.charge(write)
                frames.append(frame(write.pack(), self.seq, self.legacy))
                self.seq = (self.seq+1) % 4096
            if crossing:
                # Lose 4095. The following 0 and 1 cannot fill the hole.
                damaged = bytearray(frames[1])
                damaged[10] ^= 1
                start = len(self.dllps)
                self.send_frames([frames[0], damaged, *frames[2:]])
                self.until(lambda: any(d.type == D.NAK for d in self.dllps[start:]))
                assert [d.seq for d in self.dllps[start:] if d.type == D.NAK] == [4094]
                assert self.bad == 1 and self.writes == total+1
                self.send_frames(frames[1:])
            else:
                self.send_frames(frames)
            self.until(lambda: len(self.tlps) >= count and self.ack_seq == self.seq-1 and
                       self.limits == self.expected)
            assert self.offer == self.writes == total+count and not self.offering
            originals = []
            for i in range(count):
                seq, pkt = self.tlps.popleft()
                assert seq == self.dut_seq and pkt.fmt_type == T.MEM_WRITE and pkt.requester_id == dest
                assert pkt.address == self.remote_base+4*(total+i) and (pkt.first_be, pkt.last_be) == (15, 0)
                assert pkt.data == (0xd7000000+total+i).to_bytes(4, "little")
                self.dut_seq = (seq+1) % 4096
                originals.append((seq, pkt.pack()))
            if crossing:
                # Force the reverse replay too. No second allocation of
                # credits is allowed on either side.
                self.control(Dllp.create_nak(4094))
                self.until(lambda: len(self.tlps) >= 3)
                assert [(n, t.pack()) for n, t in self.tlps] == originals[1:]
                self.tlps.clear()
            self.control(Dllp.create_ack(self.dut_seq-1))
            h, d = self.grant[pool]
            self.grant[pool] = (h+count) % 256, (d+count) % 4096
            self.advertise(pool, self.grant[pool])
            total += count
            if crossing:
                # A duplicate 4095 only repeats ACK 1. Then exhaust all
                # eight PH and PD without another intervening UpdateFC.
                self.ack_seq = None
                self.send(frames[1])
                self.until(lambda: self.ack_seq == 1)
                assert self.writes == total and self.seq == self.dut_seq == 2
        assert self.seq == self.dut_seq == 10 and self.limits[pool] == (8+total, 64+total)
        read = Tlp()
        read.fmt_type, read.requester_id, read.tag = (T.MEM_READ if self.root else T.MEM_READ_64), source, 0x2cf
        for at in range(0, 4096, 128):
            read.set_addr_be(base+at, 128)
            self.request(read)
            c = self.receive()
            assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.byte_count == 128
            assert c.completer_id == dest and c.requester_id == source and c.tag == read.tag
            assert c.tc == read.tc and c.lower_address == 0 and c.data == image[at:at+128]
        self.until(lambda: self.limits == self.expected)
        assert self.writes == total and self.bad == 1
        print(f"PIPE wrap: {total} writes each, 4095/0/1 replayed both ways, duplicate ACK 1, 8/8 PH/PD reused, full page verified")

    def traffic(self):
        # Continuous single-DW writes from both sides. The DUT has
        # eight posted credits. Our single initial grant covers its burst.
        self.remote_base = 0x80000000 if self.root else 0x42001000
        local_base = self.memory_window()
        self.until(lambda: self.limits == self.expected)
        first, initial, before = self.seq, self.dut_seq, self.adjacent
        self.ack_times = []
        self.intervals.clear()
        ends = []
        self.offer = 0
        self.offering = self.BURST
        consumed = 0
        updates = len(self.dllps)
        for _ in range(4096):
            if len(self.tlps) >= 4 or self.tlps and not self.offering:
                consumed = self.ack_short_writes(consumed)
            elif len(ends) < self.BURST and len(ends) < self.limits[D.UPDATE_FC_P][0]:
                wr = Tlp()
                wr.fmt_type, wr.requester_id = (T.MEM_WRITE, EP) if self.root else (T.MEM_WRITE_64, ROOT)
                wr.set_addr_be_data(local_base+4*len(ends), (0x9a000000+len(ends)).to_bytes(4, "little"))
                self.charge(wr)
                self.send(frame(wr.pack(), self.seq, self.legacy))
                ends.append(self.peer_end)
                self.seq += 1
            else:
                self.tick()
            if (consumed == self.BURST and len(ends) == self.BURST and self.ack_times and
                    self.ack_times[-1][0] == self.seq-1 and self.limits == self.expected):
                break
        else:
            raise TimeoutError(f"duplex stalled, accepted={self.offer} received={consumed}/{len(ends)}")
        assert initial+consumed == self.dut_seq and self.writes == self.BURST and not self.offering
        # First unacknowledged TLP in a group determines the deadline.
        limit = self.ack_limit(128)
        oldest = maximum = 0
        for number, at in self.ack_times:
            if number == (first+oldest-1) % 4096:
                continue
            assert oldest <= number-first < len(ends)
            assert at >= ends[number-first]
            delay = at-ends[oldest]
            assert delay <= self.delay_limit(ends[oldest], limit), (oldest, number, delay, limit)
            maximum = max(maximum, delay)
            oldest = number-first+1
        assert oldest == self.BURST
        count = sum(d.type == D.UPDATE_FC_P for d in self.dllps[updates:])
        print(f"PIPE traffic: {self.BURST} writes each, {len(self.ack_times)} cumulative ACKs, "
              f"{count} UpdateFC-P, {self.adjacent-before} adjacent frames, "
              f"longest ACK {maximum}/{limit} symbol times")
        self.ack_times = None
        for i in range(0, self.BURST, 32):
            read = Tlp()
            read.fmt_type, read.requester_id = (T.MEM_READ, EP) if self.root else (T.MEM_READ_64, ROOT)
            read.set_addr_be(local_base+4*i, 128)
            self.request(read)
            c = self.receive()
            assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and c.byte_count == 128
            assert c.data == b"".join((0x9a000000+n).to_bytes(4, "little") for n in range(i, i+32))
        self.until(lambda: self.limits == self.expected)

        if not self.root:
            self.dma_and_msi(pkt)

    def bad_ack(self):
        broken = bytearray(Dllp.create_ack((self.dut_seq-1) % 4096).pack_crc())
        broken[-1] ^= 1
        self.expected_fault = 16
        self.send(self.dllp_frame(broken))
        self.until(lambda: not self.expected_fault)

    def dma_and_msi(self, previous):
        # All initial Posted credits have been used. Queue the DMA first,
        # then contend for one recycled header and data unit at a time.
        self.cfg(0x54, 0xfee01000)
        self.cfg(0x58, 1)
        self.cfg(0x5c, 0xa55a)
        self.cfg(0x50, 0x10000)
        self.cfg(0x68, 0x2811)
        self.offer, self.offering = 0, 16
        for _ in range(8):
            self.tick()
            assert self.offer == 0 and not self.tlps
        self.irq_left = 16
        # A Bad DLLP adds an ERR_COR while both application sources wait.
        # Only the Message may use the first recycled Posted header.
        self.bad_ack()
        self.release(previous)
        previous = self.receive()
        assert isinstance(previous, Message) and previous.code == 0x30
        assert self.offer == 0 and self.irq_left == 16
        for i in range(32):
            self.release(previous)
            previous = self.receive()
            msi = i % 2
            assert previous.requester_id == EP and previous.length == 1 and previous.first_be == 15
            assert previous.fmt_type == (T.MEM_WRITE_64 if msi else T.MEM_WRITE)
            assert previous.address == (0x1_fee01000 if msi else self.remote_base+4*(i//2))
            data = 0xa55a if msi else 0xd7000000+i//2
            assert previous.data == data.to_bytes(4, "little")
            assert self.offer == i//2+1 and self.irq_left == 16-(i+1)//2
        assert self.cfg(0x68) == 0x12811
        self.until(lambda: self.limits == self.expected)
        print("PIPE Posted: ERR_COR then 16 DMA and 16 MSI writes interleaved with one header at a time")

    def posted_order(self):
        address = self.memory_window()+0x254
        write = Tlp()
        write.fmt_type, write.requester_id = T.MEM_WRITE_64, ROOT
        write.set_addr_be_data(address, b"keep")
        self.until(lambda: self.limits == self.expected)
        credits = self.limits[D.UPDATE_FC_P]
        self.stall = 1 << (169+41*self.lanes)
        self.request(write)
        start = self.peer_end
        self.until(lambda: self.posted_valid)

        remote = 0x42004034
        req = self.trigger(2, command(0, remote))
        assert req.fmt_type == T.MEM_READ and req.requester_id == EP and req.address == remote
        assert req.length == 1 and req.first_be == 15
        self.release(req)
        assert self.pending
        cpl = Tlp.create_completion_data_for_tlp(req, ROOT)
        cpl.set_data(b"read")
        cpl.lower_address, cpl.byte_count = remote & 127, 4
        self.request(cpl)  # Wait for the matching ACK on the wire.
        self.until(lambda: not self.pending)
        for _ in range(4):
            self.tick()
        assert self.posted_valid and not self.writes and not self.results
        assert self.limits[D.UPDATE_FC_P] == credits

        self.stall = 0
        self.until(lambda: self.limits[D.UPDATE_FC_P] == self.expected[D.UPDATE_FC_P])
        elapsed = (self.time-start)/(250 << (self.speed-1))
        assert elapsed <= 10, elapsed
        self.result(remote, int.from_bytes(cpl.data, "little"), 1, lower=remote & 127)
        assert self.writes_at_result == 1 and not self.results
        read = Tlp()
        read.fmt_type, read.requester_id, read.tag = T.MEM_READ_64, ROOT, 0x1ab
        read.set_addr_be(address, 4)
        self.request(read)
        reply = self.receive()
        assert reply.fmt_type == T.CPL_DATA and reply.status == CplStatus.SC
        assert (reply.requester_id, reply.completer_id, reply.tag) == (ROOT, EP, read.tag)
        assert (reply.lower_address, reply.byte_count) == (address & 127, 4)
        assert reply.data == write.data and self.writes == 1
        assert not self.cfg(0x68) & (1 << 21)
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE Posted: CplD ACK and TP clear during stall, write through UpdateFC-P {elapsed:.3f} us")

    def np_windows(self):
        def windows(mapped):
            self.register(0x20, 0x10201020 if mapped else 0x0000fff0)
            self.register(0x24, 0x10311031 if mapped else 0x0001fff1)
            self.register(0x1c, 0x3111 if mapped else 0x3131)
            self.register(0x3c, 0 if mapped else 1 << 18)  # ISA alias filtering

        self.register(0x28, 1)
        self.register(0x2c, 1)
        windows(False)
        self.register(4, 7)
        # The application RAM indexes by page offset. Seed three distinct
        # words with the very write that keeps the eight NP requests queued.
        write = Tlp()
        write.fmt_type, write.requester_id = T.MEM_WRITE, EP
        write.set_addr_be_data(0x40000020, b"mem0prefio-R")
        self.stall = 1 << (169+41*self.lanes)
        credits = self.limits.copy()
        self.request(write)
        self.until(lambda: self.posted_valid)
        requests = []
        for mapped in (False, True):
            if mapped:
                windows(True)
            for kind, address in ((T.MEM_READ, 0x10200020), (T.MEM_READ_64, 0x1_10300024),
                                  (T.IO_READ, 0x1028), (T.IO_WRITE, 0x312c)):
                req = Tlp()
                req.fmt_type, req.requester_id, req.tag = kind, EP, 0x100+len(requests)
                req.set_addr_be(address, 4)
                if kind == T.IO_WRITE:
                    req.set_data(b"io-W")
                self.request(req)  # Wait for the wire ACK before changing the windows.
                requests.append(req)
        windows(False)
        assert self.posted_valid and not self.writes and not self.np_accesses
        assert not self.tlps and self.limits == credits
        self.stall = 0
        for i, req in enumerate(requests):
            c = self.receive()
            lower = req.address & 127 if req.fmt_type in (T.MEM_READ, T.MEM_READ_64) else 0
            if i >= 4:
                check_ur(c, req, ROOT, lower, 4)
                continue
            assert (c.requester_id, c.completer_id, c.tag) == (EP, ROOT, req.tag)
            assert (c.status, c.byte_count, c.lower_address) == (CplStatus.SC, 4, lower)
            assert c.fmt_type == (T.CPL if req.fmt_type == T.IO_WRITE else T.CPL_DATA)
            assert c.data == write.data[4*i:4*i+4]
        self.until(lambda: self.limits == self.expected)
        assert self.writes == 1 and not self.bad and not self.tlps
        assert self.np_accesses == [(1, req.fmt_type in (T.IO_READ, T.IO_WRITE), req.fmt_type == T.IO_WRITE,
                                     req.address, int.from_bytes(req.data, "little"), req.length)
                                    for req in requests[:4]], self.np_accesses

    def read_resize(self, page):
        if page:
            base, image, _, read = self.maximum_page()
            # Exercise the whole-page zero count and the longest realignment
            # (511 DW). In each case the second packet uses the restored MPS.
            cases = ((0, 4096, 0x5810, (128, 4096)), (5, 4095, 0x5890, (2048, 4096)))
        else:
            base = self.memory_window()
            self.register(0x68, 0x2850)
            assert self.register(0x68) & 0xe0 == 0x40
            write, read = Tlp(), Tlp()
            write.fmt_type, write.requester_id = T.MEM_WRITE, EP
            read.fmt_type, read.requester_id = T.MEM_READ, EP
            image = bytes((i*73 + (i >> 8)*19) & 255 for i in range(512))
            write.set_addr_be_data(base, image)
            self.request(write)
            self.until(lambda: self.writes == 1 and self.limits == self.expected)
            cases = ((5, 511, 0x2810, (128, 256, 384, 512)),)

        accesses = []
        for i, (start, stop, control, ends) in enumerate(cases):
            read.tag = 0x3a5+i
            if page:
                read.tc, read.attr = ((3, TlpAttr.RO), (7, TlpAttr.NS))[i]
            read.set_addr_be(base+start, stop-start)
            self.stall = 1 << (170+41*self.lanes)
            self.request(read)
            self.until(lambda: len(self.np_accesses) > i)
            at = start & ~3
            accesses.append((1, False, False, base+at, 0, (ends[-1]-at)//4))
            assert self.np_accesses == accesses
            self.register(0x68, control)
            assert self.register(0x68) & 0xe0 == control & 0xe0
            if page:
                # First PCLK accepts the delayed RAM response. Change MPS on
                # the next PCLK, including when there is no valid PIPE word.
                self.resize_ctl.extend((0, 1 << 41 | command(0, 0x68, 0x58b0)))
            released = self.time
            self.stall = 0
            self.until(lambda: self.tlps)
            # Compare PCLK samples before sending an Ack for this frame.
            assert self.tlp_sample > released
            for end in ends:
                c = self.receive()
                first, last = max(at, start), min(end, stop)
                assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC and not c.bcm
                assert (c.requester_id, c.completer_id, c.tag) == (EP, ROOT, read.tag)
                assert (c.tc, c.attr) == (read.tc, read.attr)
                assert (4*c.length, c.byte_count, c.lower_address) == (end-at, stop-first, first & 127), c
                assert c.data[first-at:last-at] == image[first:last]
                at = end
            if page:
                assert self.register(0x68) & 0xe0 == 0xa0
            self.until(lambda: self.limits == self.expected)
        for _ in range(64 + (self.payload+32)//self.size):
            self.tick()
        assert self.np_accesses == accesses and self.writes == 1 and not self.bad and not self.tlps

    def refill_reads(self, host_128):
        # Fill all 64 slots, then wait for enough real departures for
        # the second page. Its first poisoned fragment reuses slot zero.
        self.memory_window()
        self.register(0x68, 0x58b0)
        if host_128:
            self.register(0x70, 8)
        rcb = 128 if self.root or host_128 else 64
        base = 0x80000000 if self.root else 0x42000000
        issuer, responder = (ROOT, EP) if self.root else (EP, ROOT)
        expected = []

        def issue(page, size):
            address = base + 4096*page
            req = self.trigger(2, command(0, address, 1 << 31 | size//4 << 8 | 0xff))
            assert req.fmt_type == T.MEM_READ and req.address == address and req.requester_id == issuer
            assert req.length*4 == size and req.get_be_byte_count() == size
            self.release(req)
            return req

        def deliver(req, start, size, poison=False):
            data = bytes((req.address//4096 + start//4 + 37*i + (i >> 8)) & 255 for i in range(size))
            c = Tlp.create_completion_data_for_tlp(req, responder)
            c.set_data(data)
            remaining = 4*req.length-start
            c.ep, c.bcm = poison, self.root and poison
            c.lower_address = start & 127
            c.byte_count = size if c.bcm else remaining
            body = digest_body(c)
            if size == 4096:
                assert not (body[2] & 3 or body[3] or body[6] & 15 or body[7])
            self.request(c, body=body)
            expected.append((req.address, int.from_bytes(data, "little"), size//4, remaining,
                             c.lower_address, CplStatus.SC, size == remaining, poison))

        self.result_limit = 0
        deliver(issue(0, 4096), 0, 4096)
        page = 1
        while len(expected) < 64:
            size = min(4096, (64-len(expected))*rcb)
            req = issue(page, size)
            for start in range(0, size, rcb):
                deliver(req, start, rcb)
            page += 1
        assert not self.results
        # Stop after exactly one slot per RCB, even if the next PIPE
        # transfer is several PCLKs away. A further pop must be unnecessary.
        self.result_limit = 4096//rcb
        req = issue(page, 4096)
        assert self.freed == len(self.results) == self.result_limit
        self.result_limit = None
        deliver(req, 0, rcb, poison=True)
        deliver(req, rcb, 4096-rcb)
        for response in expected:
            self.result(*response)
        self.until(lambda: self.limits == self.expected)
        assert not self.results and not self.bad and not any(d.type == D.NAK for d in self.dllps)
        print(f"PIPE refill: zero-coded 4 KiB CplD with TD, {self.freed} slots freed, "
              f"66 responses including a poisoned {rcb}-byte fragment, BCM={int(self.root)}")

    def split_reads(self, host_128):
        # Fill the 64 reserved response slots, then retire a page without
        # draining the application. Vary fragment lengths at legal RCBs.
        self.memory_window()
        self.register(0x68, 0x5850)  # MRRS 4 KiB, MPS 512 B
        if host_128:
            self.register(0x70, 8)
        boundary = 128 if self.root or host_128 else 64
        base = 0x80000000 if self.root else 0x42000000
        issuer, responder = (ROOT, PcieId(2, 0, 1)) if self.root else (EP, ROOT)
        expected = []

        def fields(address, words):
            # Carry the DW length, Last BE=1 and First BE=8 in the unused data field.
            return command(0, address, 1 << 31 | words << 8 | 0x18)

        def check(req, address, words):
            assert req.fmt_type == T.MEM_READ and req.address == address and req.length == words
            assert req.requester_id == issuer and req.tc == 0
            assert (req.first_be, req.last_be, req.get_be_byte_count()) == (8, 1, 4*words-6)
            self.release(req)

        def fragment(req, start, size):
            skip = 3 if not start else 0
            count = req.length*4-start-skip-3
            data = bytes((req.tag*19+start//4+j*31+9) & 255 for j in range(size))
            c = Tlp.create_completion_data_for_tlp(req, responder)
            c.set_data(data)
            c.lower_address, c.byte_count = (req.address+start+skip) & 127, count
            self.request(c)
            expected.append((req.address, int.from_bytes(data, "little"), size//4,
                             count, c.lower_address, CplStatus.SC, start+size == 4*req.length))

        pages = []
        for n in range(boundary//64):
            address = base+4096*n
            req = self.trigger(2, fields(address, 1024))
            check(req, address, 1024)
            pages.append(req)
        assert len({r.tag for r in pages}) == len(pages)
        self.stall = 1 << (166+36*self.lanes)
        # A one-DW probe would need slot 65. The Tag pool is still open.
        self.hold_req = 1 << 33 | command(0, base+0x3000)
        for _ in range(8):
            self.tick()
        assert self.hold_req and not self.tlps
        extra = base+0x207c
        self.hold_req = 1 << 33 | fields(extra, 131)
        start = 0
        sizes = (1, 2, 4, 1)*(4096//(8*boundary))
        for multiple in sizes[:-1]:
            for req in pages:
                fragment(req, start, multiple*boundary)
                assert self.hold_req and not self.tlps
            start += multiple*boundary
        # With a 128-byte RCB the second page still owns its Tag.
        fragment(pages[0], start, boundary)
        self.until(lambda: not self.hold_req)
        assert not self.results and not self.freed
        req = self.receive()
        check(req, extra, 131)
        assert req.tag == pages[0].tag
        for other in pages[1:]:
            fragment(other, start, boundary)
        start = 0
        for size in (4+boundary, boundary, 512-2*boundary, 8):
            fragment(req, start, size)
            start += size
        assert not self.results
        self.stall = 0
        for response in expected:
            self.result(*response)
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE split: RCB {boundary}, full pages {len(pages)}, {len(expected)} held fragments, "
              f"reused Tag {req.tag} before any delivery")

    def reads(self, host_128):
        # Reserve two Completion slots per request, using the maximum
        # 32 ordinary Tags. Hold the application while both halves arrive.
        self.memory_window()
        if self.root:
            self.tick(1 << 41 | command(0, 0x3c, 1 << 16))
        else:
            self.cfg(4, 0x46)
        base = 0x80000000 if self.root else 0x42000000
        if host_128:
            self.cfg(0x70, 8)
            assert self.cfg(0x70) & 8
        size = 128 if self.root or host_128 else 64
        issuer, responder = (ROOT, EP) if self.root else (EP, ROOT)
        requests, expected = [], []
        for i in range(32):
            address = base + i*256
            req = self.trigger(2, command(0, address, words=size//2))
            assert req.fmt_type == T.MEM_READ and req.address == address and req.tc == 0
            assert req.requester_id == issuer and req.get_be_byte_count() == 2*size
            requests.append(req)
            self.release(req)
        assert {r.tag for r in requests} == set(range(32))

        def fragment(req, half, poisoned=False):
            addr = req.address + half*size
            data = bytes((req.address//256*17 + half*91 + j*29) & 255 for j in range(size))
            c = Tlp.create_completion_data_for_tlp(req, responder)
            c.set_data(data)
            c.lower_address, c.byte_count, c.ep = addr & 127, size*(2-half), poisoned
            self.request(c)
            expected.append((req.address, int.from_bytes(data, "little"), size//4,
                             c.byte_count, c.lower_address, CplStatus.SC, bool(half), poisoned))

        # Keep the 33rd MRd asserted, even as Tags become free.
        self.stall = 1 << (166+36*self.lanes)
        self.hold_req = 1 << 33 | command(0, base+8192, words=size//2)
        # Two validly framed late responses carry a live Tag. Before the
        # first half only Byte Count differs. Before the second only Lower
        # Address differs. Neither should occupy the reserved result slots.
        stale = Tlp.create_completion_data_for_tlp(requests[-1], responder)
        stale.set_data(bytes([0xbd])*size)
        stale.lower_address, stale.byte_count = 0, size
        self.request(stale)
        for i in reversed(range(32)):
            fragment(requests[i], 0)
        stale.lower_address = (size+4) & 127
        stale.ep = True
        self.request(stale)
        for i in range(32):
            fragment(requests[(i*13+7) % 32], 1)
        assert self.hold_req and not self.results and not self.tlps
        self.stall = 0
        self.until(lambda: not self.hold_req)
        assert self.freed >= 2, "accepted a read before two response slots were free"
        extra = self.receive()
        assert extra.fmt_type == T.MEM_READ and extra.address == base+8192 and extra.tag < 32
        assert extra.requester_id == issuer and extra.get_be_byte_count() == 2*size
        self.release(extra)

        def parity_status():
            if self.root:
                self.tick(command(0, 0x1c))
                return int(self.csr, 16)
            return self.cfg(4)

        # The stale fragment sets PCI status without using a response
        # slot. Clear it before returning poison on a matching fragment.
        mask = 0x81000000
        status = parity_status()
        assert status & mask == mask, hex(status)
        if self.root:
            self.tick(1 << 41 | command(0, 0x1c, status))
        else:
            self.cfg(4, status)
        assert parity_status() & mask == 0
        fragment(extra, 0, poisoned=True)
        fragment(extra, 1)
        for response in expected:
            self.result(*response)
        assert parity_status() & mask == mask
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE reads: 32 live Tags, 64 held responses, reused Tag {extra.tag} after {self.freed} deliveries, "
              f"66 fragments of {size} B verified, 2 stale discarded, PCI parity and per-fragment poison verified")

    def page(self):
        # Seed one aligned page. A write into the first fragment during
        # replay must affect later reads, but not the saved Completion.
        base = self.memory_window()
        if self.root:
            self.tick(1 << 41 | command(0, 0x68, 0x5850))
        else:
            self.cfg(0x68, 0x5850)
        requester, completer = (EP, ROOT) if self.root else (ROOT, EP)
        image = bytearray((j*73 + (j >> 8)*19) & 255 for j in range(4096))
        write, read = Tlp(), Tlp()
        write.requester_id = read.requester_id = requester
        write.fmt_type, read.fmt_type = ((T.MEM_WRITE, T.MEM_READ) if self.root else
                                         (T.MEM_WRITE_64, T.MEM_READ_64))
        for at in range(0, 4096, 512):
            write.tc = at//512
            write.set_addr_be_data(base+at, image[at:at+512])
            self.request(write)
        self.until(lambda: self.limits == self.expected)
        assert self.writes == 8

        def check_fragment(c, start, stop, at):
            first, last = max(at, start), min(at+512-at%128, 4096)
            assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC
            assert c.completer_id == completer and c.requester_id == requester and c.tag == read.tag
            assert c.tc == read.tc
            assert c.byte_count == stop-first and c.lower_address == first % 128, c
            assert c.length*4 == last-at
            used = min(last, stop)
            assert c.data[first-at:used-at] == image[first:used]
            return last

        self.intervals.clear()
        read.tag, read.tc = 0x2fe, 7
        read.set_addr_be(base, 4096)
        self.request(read)
        self.until(lambda: self.tlps and len(self.buf) >= 16)
        # Drop the first Completion at the receiving port. Reject it while
        # a later TLP is still in progress, with an ACK due in reverse.
        write.set_addr_be_data(base+133, b"\x9e\x7a")
        self.charge(write)
        self.send(frame(write.pack(), self.seq, self.legacy))
        end = self.peer_end
        self.seq += 1
        self.control(Dllp.create_nak((self.dut_seq-1) % 4096))
        original, replay, at = [], False, 0
        while not replay or at < 4096:
            self.until(lambda: self.tlps)
            seq, packet = self.tlps.popleft()
            if seq == self.dut_seq and original:
                assert not replay and len(original) >= 2
                replay, at = True, 0
            index = at//512
            assert seq == self.dut_seq+index
            if not replay:
                original.append(packet.pack())
            elif index < len(original):
                assert packet.pack() == original[index]
            at = check_fragment(packet, 0, 4096, at)
        self.dut_seq += 8
        self.control(Dllp.create_ack(self.dut_seq-1))
        self.until(lambda: self.ack_seq == self.seq-1 and self.limits == self.expected)
        latency = self.ack_start-end
        limit = self.ack_limit(512)
        if latency > limit:
            limit = self.delay_limit(end, limit)
        assert 0 <= latency <= limit and self.writes == 9, (latency, limit)
        assert any(a < end < b for a, b in self.intervals)
        image[133:135] = write.data[1:3]

        # A second read skips the first 125 bytes and the very last byte.
        # Disabled edge bytes do not have specified values.
        read.tag, read.tc = 0x355, 3
        read.set_addr_be(base+125, 3970)
        # Table 2-40 A3. Keep the first read fragment waiting at the
        # application until a later write with the same TC is visible.
        self.stall = 1 << (167+36*self.lanes)
        self.request(read)
        self.until(lambda: self.flags & (1 << 23))
        write.tc = read.tc
        image[136:140] = b"\x6c\x8b\x57\xff"
        write.set_addr_be_data(base+136, image[136:140])
        self.request(write)
        self.until(lambda: self.writes == 10 and self.limits == self.expected)
        assert self.flags & (1 << 23) and not self.tlps
        self.stall = 0
        at, parts = 124, []
        while at < 4096:
            c = self.receive()
            at = check_fragment(c, 125, 4095, at)
            parts.append(4*c.length)
        for tc in range(8):
            at = 512*tc
            read.tc, read.tag = tc, 0x180+tc
            read.set_addr_be(base+at, 32)
            self.request(read)
            c = self.receive()
            assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC
            assert c.tc == tc and c.tag == read.tag and c.data == image[at:at+32]
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE page: TC0..7, 4096 bytes, {len(original)} replayed Completions, "
              f"concurrent masked write ACK {latency}/{limit}, write bypassed stalled read, sizes {parts}")

    def ack_limit(self, mps):
        # Tables 3-7 through 3-9, indexed by negotiated width.
        base = {128: (237, 128, 73, 67, 48), 512: (559, 289, 154, 86, 86),
                4096: (4143, 2081, 1050, 534, 534)}[mps]
        return base[self.lanes.bit_length()-1] + (0, 51, 96, 96, 96)[self.speed-1]

    def pm_config(self, state, recycle=True):
        # Request a D-state change from either side of the PIPE model.
        if not self.root:
            self.cfg(0x44, state, first=bool(state), hold=(156 << (self.speed-1)) if state else 0)
            return
        req = self.trigger(2, command(3, 0x44, state))
        assert req.fmt_type == T.CFG_WRITE_0 and (req.requester_id, req.completer_id) == (ROOT, EP)
        assert req.address == 0x44 and req.data == state.to_bytes(4, "little")
        if recycle:
            self.release(req)
        c = Tlp.create_completion_for_tlp(req, EP)
        c.byte_count = 4
        self.request(c)
        self.result(0x44, 0, 0)
        return req

    def sleep(self, l2, pending=None, *, lock=False, aligned=False):
        # Monitor the gap in logical idles only. Other DLLPs and SKP
        # ordered sets do not use the idle allowance in section 5.3.2.1.
        self.eios = self.pm_count = self.pm_gap = self.max_gap = 0
        enter = D.PM_ENTER_L23 if l2 else D.PM_ENTER_L1
        self.pm_expected = D.PM_REQ_ACK if self.root else enter
        self.idle_limit = 8 if self.legacy else 32
        outbound = Dllp()
        outbound.type = enter if self.root else D.PM_REQ_ACK
        for _ in range(300 << (self.speed-1)):
            if self.pm_count >= 3:
                break
            if self.root:
                self.control(outbound)
            else:
                self.tick()
        assert self.pm_count >= 3 and not self.eios, (self.pm_expected, self.pm_count, self.flags)
        if pending is not None:
            if self.root:
                self.hold_req = pending
            else:
                self.request(pending)
        if self.root:
            # Keep the remote transmitter active beyond the gap limit.
            # The Root Port must keep sending Ack until it sees EIOS.
            before = self.pm_count
            for _ in range(2+self.idle_limit//4):
                self.tick()
            assert self.pm_count > before and not self.eios
        self.idle_limit = 0
        if not self.root:
            if aligned:
                self.ack_at_eds(outbound)
                # Do not let an ordinary second Ack hide a missed first one.
                self.until(lambda: self.eios)
            else:
                for _ in range(64):
                    self.control(outbound)
                    if self.eios:
                        break
            assert self.eios, "Endpoint failed to enter electrical idle after PM_Request_Ack"
        if self.speed >= 3:
            self.end_stream()
            self.tx_stream = False
            if lock and l2:
                # Drop the last marker on every lane except logical lane zero.
                self.stall = sum(1 << (168+36*self.lanes+5*i) for i in range(1, self.lanes))
            self.block([b"\x66"*16]*self.lanes)
            if lock and l2:
                self.stall = 0
        else:
            # A Gen1 Root Port only receives one EIOS. Replace one IDL
            # with a different K symbol, retaining the other two.
            value = self.EIOS
            if self.root and self.speed == 1 and not lock:
                value = 0x7c7c1cbc if l2 else 0x7cbc7cbc
            for _ in range(2 if self.speed == 2 else 1):
                self.wire(15 << 34 | value)
        if lock:
            # Drop RxValid one PCLK before RxElecIdle.
            self.clock(1 << (171+41*self.lanes) | 1 << 161, 0)
            assert int(self.csr, 16) >> 32, "expected EIOS with RxValid and RxElecIdle both low"
        power = 3 if l2 else 2
        for _ in range(512):
            self.wire(self.IDLE)
            if (self.flags >> 17) & 15 == power:
                break
        else:
            raise TimeoutError(f"P{power-1} not reached: {self.flags:x}")
        for _ in range(64 if pending is None else 0):
            self.wire(self.IDLE)
            assert self.flags & 0x80 and (self.flags >> 17) & 15 == power
        assert self.eios == (2 if self.speed == 2 else 1)
        assert bool(self.flags & (1 << 21)) == l2
        assert not l2 or self.flags & (1 << 22)
        name = self.pm_expected.name
        self.pm_expected = None
        print(f"PIPE {'L2/L3 Ready' if l2 else 'L1'}: P{power-1}, {self.pm_count} "
              f"{name}, max idle {self.max_gap} symbol times")

    def initial_silence(self):
        # Base 5.0 §4.2.3. Defer autonomous EQ, sending only Idle and SKP.
        self.until(lambda: self.quiet)
        self.expected_fault = 8
        limit = 240*250*self.divider//self.symbols
        while self.expected_fault and self.quiet < limit:
            self.tick()
        assert not self.expected_fault and self.quiet == limit, (self.quiet, limit, self.expected_fault)
        self.until(lambda: not self.flags & (1 << 26))
        self.goal = 1
        self.resume(sleeping=False)
        assert not self.intervals and not self.eios
        self.quiet = None
        print(f"PIPE initial L0: DLLP timeout after {limit} PCLK cycles (240 us), EP TS1, {self.after_first} TS2, Gen1 L0")

    def silence(self):
        # Keep sending Idle data and SKPs, but withhold every DLLP.
        address = self.memory_window()+0x700
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        write = Tlp()
        write.requester_id = source
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.set_addr_be_data(address, bytes(range(128)))
        self.request(write)
        self.until(lambda: self.writes == 1 and self.limits == self.expected)
        self.advertise(D.UPDATE_FC_P, self.grant[D.UPDATE_FC_P])
        self.power_check = True
        start, limit = self.peer_end, 240*(250 << (self.speed-1))
        first_dllp, first_frame = len(self.dllps), len(self.intervals)
        self.expected_fault = 8
        while self.time-start <= limit+64 and self.expected_fault:
            self.tick()
        delay = self.time-start
        assert not self.expected_fault and limit <= delay <= limit+64, (delay, limit)
        # In the other direction each finite pool must still be refreshed.
        updates = {kind: [start] for kind in self.limits}
        for packet, (at, _) in zip(self.dllps[first_dllp:], self.intervals[first_frame:], strict=True):
            updates[packet.type].append(at)
        gaps = []
        for times in updates.values():
            times.append(self.time)
            gaps.append(max(b-a for a, b in zip(times, times[1:])))
        assert max(gaps) <= 45*(250 << (self.speed-1)), gaps
        self.until(lambda: not self.flags & (1 << 26))
        self.resume(sleeping=False)
        if self.speed >= 3:
            self.cross_skip()
        read = Tlp()
        read.requester_id, read.tag = source, 0x351
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.set_addr_be(address, 128)
        self.request(read)
        cpl = self.receive()
        assert cpl.fmt_type == T.CPL_DATA and cpl.status == CplStatus.SC
        assert cpl.requester_id == source and cpl.completer_id == dest and cpl.tag == read.tag
        assert cpl.data == write.data and self.writes == 1 and not self.bad
        self.until(lambda: self.limits == self.expected)
        print(f"PIPE DLLP silence: Recovery after {delay}/{limit} symbol times, P/NP gaps {gaps}, 128 B preserved")

    def resume(self, sleeping=True, autonomous=False, early_exits=0, peer_extended=False, refresh=False):
        self.recovery = self.waking = True
        self.sds_seen = False
        self.wake_start, self.wake_updates = None, {}
        self.sending_cfg = False
        self.best_ts2 = self.after_first = 0
        self.exits = early_exits
        lock = self.TS1, self.number, 0, 0
        self.expected_cfg = cfg = self.TS2, self.number, 0, 0
        if self.quiet is not None:
            self.until(lambda: self.last == lock)
        if sleeping:
            # Wake a Root Port locally or let the peer leave electrical idle.
            self.sent = 0
            if self.speed >= 3:
                self.reset_blocks()
            stimulus = self.IDLE | (1 << (164+36*self.lanes)) if self.root else 1 << 161
            for _ in range(512):
                self.wire(self.IDLE if autonomous else stimulus)
                if not self.flags & 0x80:
                    break
            else:
                raise TimeoutError("no transmitter after L1 wake")
        elif self.speed >= 3 and self.tx_stream:
            self.end_stream()
            self.tx_stream = False
        assert (self.flags >> 17) & 15 == 0
        if self.speed >= 3:
            self.exit_sequence()
        elif self.speed == 2:
            self.ordered(self.EXIT2, 0x7fff)
        if peer_extended:
            # Only the partner sets Extended Synch (4.2.6.4.1).
            for count in range(1, 1025):
                self.ts(*lock)
                if self.speed == 2 and count % 32 == 0:
                    # 4.2.4.3: a scheduled SKP takes its boundary
                    # without counting against the 32 training sets.
                    self.skip()
                    self.ordered(self.EXIT2, 0x7fff)
        for _ in range(64):
            if self.last in (lock, cfg) and self.consecutive >= 8:
                break
            self.ts(*lock)
        else:
            raise TimeoutError(f"Gen{self.speed} wake failed to lock: {self.counts}")
        if self.elastic:
            # A peer-initiated Recovery began in L0. Time the new L0 only.
            assert not self.flags & (1 << 26)
            self.wake_start, self.wake_updates = None, {}
        self.exchange_ts2(cfg, 16)
        if self.speed >= 4:
            self.block([codec.skip(control=True) for codec in self.encoders])
        if self.speed >= 3:
            self.block([codec.sds() for codec in self.encoders])
            self.tx_stream = True
            self.sent_skips = 0
        for _ in range(32 if self.elastic else 16):
            self.tick()
        assert self.flags & 0x10 and self.after_first >= 16 and (self.speed < 3 or self.sds_seen)
        assert 1 + ((self.flags >> 9) & 7) == self.speed
        # Count on the PIPE pins from the first L0 beat to the first
        # symbol of each verified VC0 UpdateFC (Base 5.0, 5.3.2.2).
        assert self.wake_start is not None
        if self.quiet is not None:
            assert self.flags & (1 << 26)
            self.recovery = self.waking = False
            return
        assert self.flags & 1
        limit = 250 << (self.speed-1)
        if refresh:
            # Refresh the peer windows independently of the DUT's response.
            for kind, pair in self.grant.items():
                self.advertise(kind, pair)
            assert self.peer_end-self.wake_start < limit
        while len(self.wake_updates) < len(self.limits) and self.time-self.wake_start <= limit+8:
            self.tick()
        delays = [self.wake_updates[k]-self.wake_start for k in (D.UPDATE_FC_P, D.UPDATE_FC_NP)]
        assert all(0 <= d <= limit for d in delays), delays
        reason = "L1 exit" if sleeping else "Recovery"
        print(f"PIPE {reason}: UpdateFC P/NP after {delays[0]}/{delays[1]} symbol times, 1 us = {limit}")
        self.recovery = self.waking = False

    def d3_reports(self):
        # Withhold the sole NPH to observe D3hot in L0. A Posted header
        # remains available throughout error injection.
        addr = self.memory_window()
        self.cfg(0x68, 0x281f)
        seed = self.trigger(2, command(0, 0x42001000))
        assert seed.fmt_type == T.MEM_READ and seed.requester_id == EP
        c = Tlp.create_completion_data_for_tlp(seed, ROOT)
        c.byte_count = 4
        c.set_data(b"read")
        self.request(c)
        self.result(0x42001000, int.from_bytes(b"read", "little"), 1)
        self.pm_config(3)
        assert self.cfg(0x44) == 11

        # Two Bad DLLPs and two out-of-window ACKs set both status bits
        # immediately but must not take the Posted slot from the UR below.
        for _ in range(2):
            self.bad_ack()
            self.expected_fault = 36
            self.control(Dllp.create_ack(self.dut_seq))
            self.until(lambda: not self.expected_fault)
        assert self.cfg(0x68) == 0x5281f and not self.tlps
        write = Tlp()
        write.fmt_type, write.requester_id = T.MEM_WRITE_64, ROOT
        write.set_addr_be_data(addr, b"lost")
        self.expected_fault = 129
        self.request(write)
        self.until(lambda: not self.expected_fault)
        msg = self.receive()
        assert isinstance(msg, Message) and msg.code == 0x31 and not self.writes
        self.release(msg)
        assert self.cfg(0x68) == 0xf281f and not self.tlps
        assert not any(d.type == D.PM_ENTER_L1 for d in self.dllps)

        # On return to D0, allow the PMCSR Completion to interleave with
        # the two deferred Messages. Recycle one Posted header at a time.
        d0 = Tlp()
        d0.fmt_type, d0.requester_id, d0.completer_id = T.CFG_WRITE_0, ROOT, EP
        d0.tag = 0x36c
        d0.set_addr_be_data(0x44, bytes(4))
        self.request(d0)
        codes = []
        for _ in range(3):
            packet = self.receive()
            if isinstance(packet, Message):
                codes.append(packet.code)
                self.release(packet)
            else:
                assert packet.fmt_type == T.CPL and packet.status == CplStatus.SC
                assert (packet.requester_id, packet.completer_id, packet.tag) == (ROOT, EP, d0.tag)
        assert sorted(codes) == [0x30, 0x33]
        self.release(seed)
        assert self.cfg(0x44) == 8 and self.cfg(0x68) == 0xf281f
        self.cfg(0x68, 0xf281f)
        assert self.cfg(0x68) == 0x281f and not self.tlps and not self.bad
        self.until(lambda: self.limits == self.expected)
        print("PIPE D3hot: immediate ERR_NONFATAL, two Bad DLLPs and two invalid ACKs merged on D0")

    def queued_wake(self):
        # Base 5.0 sections 5.3.1.4.1 and 5.3.2.1-2. Neither wake is
        # requested at PIPE. Keep the remote transmitter idle until the
        # blocked packet causes the port under test to start Recovery.
        self.power_check = True
        if self.root:
            self.register(0x18, 0x30200)
            self.register(4, 7)
            seed = self.pm_config(3, recycle=False)
            pending = 1 << 33 | command(2, 0x44)
        else:
            address = self.memory_window()+0x384
            self.cfg(0x68, 0x281a)
            write = Tlp()
            write.fmt_type, write.requester_id = T.MEM_WRITE_64, ROOT
            write.set_addr_be_data(address, b"keep")
            self.request(write)
            self.until(lambda: self.writes == 1)
            # Hold the sole Posted header so that the EP must keep
            # serving Configuration while waiting for PM entry credits.
            seed = self.trigger(2, command(1, 0x42001000, 0x1234))
            assert seed.fmt_type == T.MEM_WRITE and seed.requester_id == EP
            self.pm_config(3)
            assert self.cfg(0x44) == 11 and self.cfg(4) & 6 == 6
            self.expected_fault = 129  # Unsupported Request and Non-Fatal
            write.set_addr_be_data(address, b"lost")
            self.request(write)
            self.until(lambda: not self.expected_fault)
            assert self.writes == 1 and self.cfg(0x68) == 0xa281a
            assert not self.tlps and not any(d.type == D.PM_ENTER_L1 for d in self.dllps)
            self.release(seed)
            msg = self.receive()
            assert msg.fmt_type == T.MSG_TO_RC and msg.code == 0x31
            self.release(msg)
            pending = Tlp()
            pending.fmt_type, pending.requester_id, pending.tag = T.MEM_READ_64, ROOT, 0x2a9
            pending.set_addr_be(address, 4)

        self.sleep(False, pending)
        self.resume(autonomous=True)
        if self.root:
            for _ in range(16):
                self.tick()
            assert self.hold_req and not self.tlps, "Configuration escaped without an NP header"
            self.release(seed)
            req = self.receive()
            assert not self.hold_req and req.fmt_type == T.CFG_READ_0 and req.address == 0x44
            assert req.requester_id == ROOT and req.completer_id == EP
            self.release(req)
            c = Tlp.create_completion_data_for_tlp(req, EP)
            c.byte_count = 4
            c.set_data((11).to_bytes(4, "little"))
            self.request(c)
            self.result(0x44, 11, 1)
        else:
            check_ur(self.receive(), pending, EP, address, 4)
        self.pm_config(0)
        if not self.root:
            pending.tag += 1
            self.request(pending)
            data = self.receive()
            assert data.fmt_type == T.CPL_DATA and data.status == CplStatus.SC and data.tag == pending.tag
            assert data.data == b"keep" and self.writes == 1 and self.cfg(0x44) == 8
            self.cfg(0x68, 0xa281a)
            assert self.cfg(0x68) == 0x281a
        self.until(lambda: self.limits == self.expected)
        assert not self.tlps and not self.bad
        print("PIPE autonomous L1 exit:", "Configuration with NPH=0" if self.root else
              "UR retained in L1, D3hot error reported, BAR data preserved")

    def power_exchange(self, lock=False):
        self.power_check = True
        if self.root:
            for offset, value in ((0x18, 0x30200), (4, 7)):
                self.tick(1 << 41 | command(0, offset, value))
        else:
            self.cfg(0x10, BASE & 0xffffffff)
            self.cfg(0x14, BASE >> 32)
        self.pm_config(3)
        self.sleep(False, lock=lock)
        self.resume()
        self.pm_config(0)
        if not self.root:
            assert self.cfg(0x44) & 3 == 0
            assert self.cfg(0x10) == (BASE & 0xffffffff) | 12
        self.until(lambda: self.limits == self.expected)
        if self.root:
            self.tick(1 << (165+36*self.lanes))
            msg = self.receive()
            assert msg.fmt_type == T.MSG_BCAST
            self.release(msg)
            self.request(Message(0x35))
        else:
            self.request(Message(0x33))
            msg = self.receive()
            assert msg.fmt_type == T.MSG_GATHER
            self.release(msg)
        self.sleep(True, lock=lock)

        # Sample the PIPE pins directly. A Beacon is a P2 command, not
        # part of the 8b/10b or 128b/130b stream. Delay the RP response.
        if not self.root:
            for _ in range(8):
                self.exchange(self.IDLE | 1 << (164+36*self.lanes))
                assert self.flags & 1 << 25
                if not self.flags & 0x80:
                    break
            else:
                raise TimeoutError("Endpoint did not request Beacon")
            for _ in range(64):
                self.exchange(self.IDLE)
                assert self.flags & 0x11 == 0x11 and not self.flags & (0x80 | 1 << 21)
                assert self.flags >> 17 & 15 == 3, "left P2 before receiving a response"
        for _ in range(8):
            self.exchange(1 << 161)
            if not self.flags & 0x10:
                break
            assert self.flags & 1 << 25, "no wake request on electrical idle exit"
        else:
            raise TimeoutError("L2 wake did not reach Detect")
        assert self.flags & 0x80 and not self.flags & (1 << 21 | 1)
        assert self.flags >> 17 & 15 == 3, "must stop Beacon before leaving P2"
        self.exchange(self.IDLE)
        assert self.flags >> 17 & 15 == 0 and self.flags & 0x80
        print(f"PIPE Beacon {'received' if self.root else 'transmitted'} on Lane 0, P2 to P0")

    def delay_limit(self, origin, nominal):
        # Only a TLP or DLLP already in progress at the deadline can
        # defer it to the first symbol after that packet (§3.6.2–3).
        due = origin+nominal
        for start, end in self.intervals:
            if start < due <= end:
                return end+1-origin
        return nominal

    def measure(self, extended):
        # All earlier requests have been acknowledged. Choose an otherwise
        # idle link to measure the on-wire intervals without an intervening
        # long outgoing TLP.
        self.until(lambda: self.limits == self.expected)
        if extended:
            if self.root:
                self.tick(1 << 41 | command(0, 0x70, 0x80))
            else:
                self.cfg(0x70, 0x80)
                assert self.cfg(0x70) & 0x80
        for _ in range(32):
            self.tick()
        self.intervals.clear()
        address = 0x41000600 if self.root else BASE+0x600
        write = Tlp()
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.requester_id = EP if self.root else ROOT
        write.set_addr_be_data(address, b"\x91\x28\x44\xda")
        tag = self.seq
        self.request(write)
        assert self.ack_seq == tag
        latency = self.ack_start-self.peer_end
        # MPS=512 throughout this directed exchange (Tables 3-7 to 3-9).
        limit = self.ack_limit(512)
        if latency > limit:
            limit = self.delay_limit(self.peer_end, limit)
        assert 0 <= latency <= limit, (latency, limit)

        read = Tlp()
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.requester_id, read.tag = write.requester_id, 0x265
        read.set_addr_be(address, 4)
        self.request(read)
        self.until(lambda: self.tlps)
        seq, first = self.tlps.popleft()
        assert seq == self.dut_seq and first.fmt_type == T.CPL_DATA and first.data == write.data
        assert first.tag == read.tag and first.status == CplStatus.SC
        replay, low, high = self.wait_replay(seq, first, extended)
        print(f"PIPE timing: ACK {latency}/{limit}, replay {replay} in [{low}, {high}] symbol times")

    def early_ack(self, seq):
        # 4.2.6.4.1(b): Ack after the RP starts TS1, before the peer
        # receives the whole set and switches its transmitter to TS1.
        lock = self.TS1, self.number, 0, 0
        while self.sent >= (304 if self.speed == 2 else 310):
            self.tick()
        self.exits = 0
        self.register(0x70, 0x20)
        self.until(lambda: not self.flags & (1 << 26))
        self.until(lambda: self.partial_ts)
        if self.speed == 2:
            # The first 16-symbol set must be EIEOS. Time the Ack
            # from the next training COM, allowing an intervening SKP.
            self.until(lambda: not self.partial_ts)
            assert self.exits == 1
            self.until(lambda: self.partial_ts)
        start = self.os_start-3
        self.offset = 0
        self.control(Dllp.create_ack(seq))
        ack = self.peer_end-8//self.lanes+1
        assert self.last_l0 < start < ack and self.peer_end < start+15
        self.until(lambda: not self.partial_ts)
        assert self.last == lock
        return ack, start, "TS1"

    def retrain_ack(self):
        # Sample each native W32 PCLK, including Sync Header compensation.
        self.memory_window()
        self.power_check = True
        if self.speed > 1:
            self.register(0x90, self.speed)  # keep a directed retrain at this rate

        def idle(span):
            start = refresh = self.time
            while self.time-start < span:
                if self.time-refresh >= 6000:
                    refresh = self.time
                    for kind, pair in self.grant.items():
                        self.advertise(kind, pair)
                else:
                    self.tick()
            assert not self.tlps

        for lost in (False, True):
            if not self.legacy and not lost:
                self.reserve_ack_slot()
            self.hold_req = 1 << 33 | command(1, 0x80000000, 0xd7000000+self.dut_seq)
            self.until(lambda: self.tlps)
            seq, first = self.tlps.popleft()
            end = self.tlp_end
            assert seq == self.dut_seq and first.fmt_type == T.MEM_WRITE and first.requester_id == ROOT
            assert first.address == 0x80000000 and int.from_bytes(first.data, "little") == 0xd7000000+seq
            if lost:
                # Observe the original on the pins but model loss before peer delivery.
                idle(12000)
                if not self.legacy:
                    self.reserve_ack_slot(compensate=True)
            else:
                self.release(first)
            ack, start, marker = self.early_ack(seq-int(lost))
            if not self.legacy:
                assert marker == ("Sync Header gap" if lost else "EIEOS"), marker
            last_l0 = self.last_l0
            self.resume(sleeping=False, early_exits=self.exits, peer_extended=lost, refresh=True)
            if not lost:
                assert ack-end <= self.ack_limit(128)
                self.dut_seq += 1
                idle(31004)
                print(f"PIPE RcvrLock ACK {seq}: SDP {ack-start:g} ST after {marker} start, no replay in 31004 ST")
            else:
                # 3.6.2.1: count END..STP in L0 only. Training alone
                # exceeds the remaining time on the original replay timer.
                before = last_l0-end
                paused = self.wake_start-last_l0-1
                assert paused >= 1024*16 and not self.tlps
                replay, _, _ = self.wait_replay(seq, first, False, paused)
                self.release(first)
                print(f"PIPE RcvrLock duplicate ACK {seq-1}: SDP {ack-start:g} ST after {marker} start, replay {seq} after "
                      f"{before:g}+{replay-before:g}={replay:g} L0 ST, excluded {paused:g} ST")
        assert self.timeouts == 1 and not self.bad

    def wait_replay(self, seq, first, extended, paused=0):
        end = self.tlp_end+paused
        prior = self.timeouts
        span = (len(first.pack())+7)//self.lanes+1
        low, high = (80000, 100000) if extended else (24000, 31000)
        self.waiting_timeout = True
        duplicate = bool(paused)
        refresh = self.time if paused else end
        while not self.tlps and self.time-end <= high+span+64:
            if not duplicate and self.time-end >= low//2:
                # An ACK which makes no progress must leave the timer running.
                self.control(Dllp.create_ack((seq-1) % 4096))
                duplicate = True
            elif self.time-refresh >= 6000:
                # Advertise the unchanged finite windows during a long wait.
                refresh = self.time
                for kind, pair in self.grant.items():
                    self.advertise(kind, pair)
            else:
                self.tick()
        self.waiting_timeout = False
        assert self.tlps and self.timeouts == prior+1
        replay = self.tlp_start-end
        if replay > high:
            high = self.delay_limit(end, high)
        assert low <= replay <= high, (replay, low, high)
        assert self.receive().pack() == first.pack()
        return replay, low, high

    def maximum_page(self):
        base = self.memory_window()
        self.register(0x68, 0x58b0)
        image = bytearray((i*23+(i>>8)*17) % 256 for i in range(4096))
        write, read = Tlp(), Tlp()
        write.fmt_type, read.fmt_type = ((T.MEM_WRITE, T.MEM_READ) if self.root else
                                         (T.MEM_WRITE_64, T.MEM_READ_64))
        write.requester_id = read.requester_id = EP if self.root else ROOT
        write.set_addr_be_data(base, image)
        self.request(write)
        self.until(lambda: self.limits == self.expected)
        pd = 2304 if self.scale_code else 2303
        assert self.writes == 1 and self.limits[D.UPDATE_FC_P] == (9, pd)
        return base, image, write, read

    def maximum_ack(self):
        base, image, write, read = self.maximum_page()

        def check_completion(data):
            c = self.receive()
            assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC
            assert c.requester_id == read.requester_id and c.completer_id == (ROOT if self.root else EP)
            assert (c.tag, c.tc, c.byte_count, c.lower_address) == (read.tag, read.tc, len(data), 0)
            assert c.data == data

        class TimedChannel(ElasticChannel):
            # Follow the last byte through the elastic FIFO. Only valid
            # PIPE transfers advance it. Header compensation still costs time.
            left = 0

            def transfer(channel, word, packed, *, adjust):
                if channel.left:
                    # Track the same encoded symbol through the inserted SKP.
                    offset = channel.left-len(channel.queue[last_lane])-1
                    if 0 <= offset < channel.width:
                        channel.last = packed >> (36*last_lane+8*offset) & 255
                word, packed = super().transfer(word, packed, adjust=adjust)
                if channel.left:
                    assert channel.count == 1
                    channel.left -= channel.width
                    if channel.left == channel.width:
                        self.stall = 0  # release RAM one transfer before END
                    if not channel.left:
                        channel.end = self.time+self.symbols/self.divider
                        lane = packed >> (36*last_lane)
                        assert lane >> (8*(self.symbols-1)) & 255 == channel.last
                        if self.legacy:
                            assert channel.last == 0xfd and lane >> (31+self.symbols) & 1
                return word, packed

        # Insert one SKP (one group at Gen3+) and remove it next interval.
        channel = self.elastic = TimedChannel(self, spacing=0)
        channel.edits = ((3, 1), (3, -1))
        self.until(lambda: channel.count == 1)
        read.tag = 0x210
        read.set_addr_be(base, 4096)
        self.stall = 1 << (170+41*self.lanes)
        self.request(read)
        self.until(lambda: self.np_accesses)
        assert self.np_accesses == [(1, False, False, base, 0, 1024)]

        # One scaled PD quantum. The held read already sampled the page.
        patch = bytes(i ^ 0xa5 for i in range(64))
        write.set_addr_be_data(base, patch)
        length = len(frame(write.pack(), self.seq, self.legacy))
        rows, last_lane = divmod(length-1, self.lanes)
        through_end = rows+1+len(channel.queue[last_lane])
        self.offset = -through_end % 4
        channel.left = self.offset+through_end
        seq = self.seq
        self.request(write)
        assert self.ack_seq == seq and not channel.left
        end, at = channel.end, self.ack_start
        check_completion(image)
        start, tail = self.tlp_start, self.tlp_end
        limit = self.ack_limit(4096)
        print(f"PIPE Gen{self.speed} x{self.lanes} 4 KiB CplD {start:g}..{tail:g}, "
              f"write END {end:g}, ACK SDP {at:g}, {at-end:g}/{limit} symbols")
        assert start <= end < tail <= at and at-end <= limit, (start, end, tail, at, limit)
        self.until(lambda: channel.count >= 2 and not channel.skip_left and self.limits == self.expected)
        assert not any(channel.queue) and self.writes == 2
        self.elastic = None
        read.tag += 1
        read.set_addr_be(base, len(patch))
        self.request(read)
        check_completion(patch)
        self.until(lambda: self.limits == self.expected)
        assert self.np_accesses[1:] == [(2, False, False, base, 0, 16)]
        assert self.writes == 2 and not self.bad and not any(d.type == D.NAK for d in self.dllps)

    def overlap(self):
        base, image, write, read = self.maximum_page()
        pd = self.limits[D.UPDATE_FC_P][1]
        # Each two-byte write crosses a DW boundary and costs one PD.
        # The returned limit advances in whole quanta of one or four.
        for i in range(4):
            address = 1024*i+3
            image[address:address+2] = bytes((0x60+i, 0xee-i))
            write.set_addr_be_data(base+address, image[address:address+2])
            self.request(write)
            self.until(lambda: self.limits[D.UPDATE_FC_P][0] == 10+i)
            assert self.limits[D.UPDATE_FC_P][1] == pd+(i+1)//self.pd_scale*self.pd_scale
        assert self.writes == 5 and self.limits == self.expected

        def completion(size):
            self.until(lambda: self.tlps)
            seq, reply = self.tlps.popleft()
            assert seq == self.dut_seq and reply.fmt_type == T.CPL_DATA and reply.status == CplStatus.SC
            assert reply.requester_id == read.requester_id and reply.completer_id == (ROOT if self.root else EP)
            assert (reply.tag, reply.tc, reply.byte_count, reply.lower_address) == (read.tag, read.tc, size, 0)
            assert reply.data == image[:size]
            return seq, reply

        for tc, threshold in ((3, 128), (7, 2048)):
            # Withhold A's ACK until B is visibly on the wire.
            read.tag, read.tc = 0x10f, tc
            read.set_addr_be(base, 4)
            self.request(read)
            old, _ = completion(4)
            self.dut_seq = (old+1) % 4096
            read.tag = 0x210
            read.set_addr_be(base, 4096)
            self.charge(read)
            self.send(frame(read.pack(), self.seq, self.legacy))
            self.seq = (self.seq+1) % 4096
            self.until(lambda: len(self.buf) >= threshold)
            self.control(Dllp.create_ack(old))
            ack_end = self.peer_end
            seq, first = completion(4096)
            assert self.tlp_start < ack_end < self.tlp_end
            lead = self.tlp_end-ack_end
            replay, _, _ = self.wait_replay(seq, first, False)
            self.until(lambda: self.ack_seq == self.seq-1 and self.limits == self.expected)
            print(f"PIPE 4 KiB: ACK {lead} symbols before tail, replay after {replay}, PD scale {self.pd_scale}")

    def burst(self):
        # Spend all eight posted headers in consecutive frames. An extra
        # nullified write consumes neither a credit nor a sequence number.
        self.until(lambda: self.limits == self.expected)
        before, start = self.writes, len(self.dllps)
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        addr = 0x41000500 if self.root else BASE+0x500
        image = bytes(range(0xa0, 0xc0))
        write = Tlp()
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        write.requester_id = source
        write.set_addr_be_data(addr, b"\xff"*4)
        assert write.check()
        # Isolate a valid EDB before sending anything with the same sequence.
        # 256 symbol times cover the x8/x16 ACK limits for MPS=512.
        cancelled = frame(write.pack(), self.seq, self.legacy, nullify=True)
        self.send(cancelled)
        for _ in range(64):
            self.tick()
        assert not any(d.type in (D.ACK, D.NAK) for d in self.dllps[start:])
        assert self.writes == before and self.bad == 1
        # EDB with an incorrect inverted LCRC is a Bad TLP.
        damaged = bytearray(cancelled)
        damaged[-5] ^= 1
        self.send(damaged)
        self.until(lambda: any(d.type == D.NAK for d in self.dllps[start:]))
        nak = next(d for d in self.dllps[start:] if d.type == D.NAK)
        assert nak.seq == (self.seq-1) % 4096 and self.writes == before and self.bad == 2
        start = len(self.dllps)
        frames = []
        for index in range(8):
            if index == 3:
                write.set_addr_be_data(addr, b"\xff"*4)
                assert write.check()
                frames.append(frame(write.pack(), self.seq, self.legacy, nullify=True))
            write.set_addr_be_data(addr+4*index, image[4*index:4*index+4])
            assert write.check()
            frames.append(frame(write.pack(), self.seq, self.legacy))
            self.charge(write)
            self.seq = (self.seq+1) % 4096
        # Follow the final posted write with a read, without waiting for ACK.
        read = Tlp()
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.requester_id, read.tag = source, 0x2c4
        read.set_addr_be(addr, len(image))
        assert read.check()
        frames.append(frame(read.pack(), self.seq, self.legacy))
        self.charge(read)
        self.send_frames(frames)
        self.until(lambda: any(d.type == D.ACK and d.seq == self.seq for d in self.dllps[start:]))
        assert not any(d.type == D.NAK for d in self.dllps[start:])
        self.seq = (self.seq+1) % 4096
        c = self.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC
        assert (c.completer_id, c.requester_id, c.tag) == (dest, source, read.tag)
        assert c.lower_address == 0 and c.byte_count == len(image) and c.data == image
        assert self.writes == before+8 and self.bad == 2
        print("PIPE burst: isolated EDB, bad EDB NAK, eight writes, inline EDB, ordered read and ACK")


class BlockLink(PipeLink):
    """128b/130b PIPE training and data, with independent transmit and receive phases."""
    EDS = 0x0090801f

    def receive_word(self, words):
        # One native PCLK compensates for 2 sync bits per block.
        if self.in_count == 64*self.symbols:
            assert not self.flags & 0x8040
            self.in_count = 0
            return
        first = self.in_count % 16 == 0
        assert self.flags & 0x40 and bool(self.flags & 0x8000) == first and max(words) < 1 << 32
        if first:
            self.header = (self.flags >> 13) & 3
            assert self.header in (1, 2)
            if self.header == 1:
                self.os_start = self.time
                self.os_margin = self.out_margin.copy()
        self.in_count += self.symbols
        self.rx_words += 1
        if self.header == 2:
            assert self.stream and not self.ended
            self.last = None
            self.accept_beat([decoder.word(value, receive=True, symbols=self.symbols)
                              for decoder, value in zip(self.decoders, words)])
            if self.ended:
                self.eds_at = self.rx_words, self.time
            return
        for block, value in zip(self.rx_blocks, words):
            block.extend(value.to_bytes(self.symbols, "little"))
        if self.in_count % 16 == 0:
            self.receive_block(self.rx_blocks)
            for block in self.rx_blocks:
                block.clear()

    def receive_block(self, blocks):
        raw = blocks[0]
        if self.rc_trace is not None and raw[0] in (0, 0x1e, 0x2d, 0x66):
            self.rc_trace.append((raw[0], self.time))
        assert not self.stream or self.ended
        if self.ended:
            assert raw[0] in (0x00, 0x66, self.decoder.skp), raw.hex()
        if self.speed == 5 and self.exits % 2:
            assert raw == self.decoder.idle_exit, "Gen5 EIEOSQ interrupted"
        if self.control_seen:
            assert raw == self.decoder.sds_pattern, "Control SKP must immediately precede SDS"
        if raw == self.decoder.idle_exit:
            assert all(block == codec.exit() for codec, block in zip(self.decoders, blocks))
            self.stream = self.ended = False
            self.exits += 1
            if not self.sds_seen and not self.expected_cfg[3]:
                self.after_first = 0
        elif raw == b"\x66"*16:
            assert all(block == raw for block in blocks)
            self.stream = self.ended = False
            self.eios += 1
        elif raw == self.decoder.sds_pattern:
            assert not self.stream and (self.speed == 3 or self.control_seen)
            self.control_seen = False
            assert all(block == codec.sds() for codec, block in zip(self.decoders, blocks))
            self.stream = self.sds_seen = True
            self.stream_skips = 0
            self.sds_at = self.time
            if self.rc_interval and self.speed < self.target:
                self.rc_trace = []
        elif raw[0] == self.decoder.skp:
            control = self.speed >= 4 and (bool(self.stream_skips % 2) if self.stream else raw[12] == 0x78)
            for i, (codec, block) in enumerate(zip(self.decoders, blocks)):
                assert block == codec.skip(control, self.os_margin[i]), (i, block.hex())
            if self.stream:
                if control:
                    self.checked_margin = self.os_margin
                self.stream_skips += 1
                self.skip_word, self.skip_end = self.rx_words, self.time
            else:
                self.control_seen = control
            self.ended = False
            self.note_skip()
        else:
            assert self.exits and raw[0] in (0x1e, 0x2d), raw.hex()
            decoded = [codec.train(block, receive=True) for codec, block in zip(self.decoders, blocks)]
            ts = decoded[0]
            request = raw[0] == 0x1e and ts[6] & 3 == (3 if self.root else 2) and ts[6] & 0x80
            assert ts[1] == self.number and ts[3] and ts[4] & 2
            for lane, row in enumerate(decoded):
                assert row[:3] == ts[:2]+bytes([lane]) and row[3:6] == ts[3:6], (lane, row.hex())
                if self.reject and request and lane:
                    # Only logical lane zero tries alternative presets.
                    assert row[6] & 0xfb == 0xa0 | (ts[6] & 3), (lane, row.hex())
                else:
                    assert row[6] == ts[6]
                if raw[0] == 0x2d:
                    assert row[7:] == ts[7:]
                    continue
                assert row[10:] == bytes([self.TS1])*6
                assert int.from_bytes(row[6:10], "little").bit_count() % 2 == 0
                assert bool(row[7] & 0x40) == self.decoder.precode, row.hex()
                fs, lf = self.profile(lane)
                values = row[7] & 63, row[8], row[9] & 0x7f
                if self.waking:
                    assert row[6] & 3 == 0, "unexpected equalization during wake"
                elif row[6] & 3 == 0 and not self.phase_count[1]:
                    expected = 0x40 if self.initial > 10 else 0
                    assert row[6] == self.initial << 3 and values == (0, fs, expected), (lane, row.hex(), fs)
                    self.saw_initial = True
                if row[6] & 3 == 1:
                    assert row[6] == self.initial << 3 | 1 and values == (fs, lf, 0), (lane, row.hex(), fs, lf)
            if raw[0] == 0x1e:
                self.last_ts1 = decoded
                ec = ts[6] & 3
                self.phase_count[ec] += 1
                self.phase_start.setdefault(ec, self.os_start)
                preset = ts[6] >> 3 & 15
                if ec == (2 if self.root else 3) and preset == 6 and self.p6_at is None:
                    assert not ts[9] & 0x40, "P6 rejected"
                    self.p6_at = self.os_start
                if self.reject and self.attempt_start is not None and (not request or preset != self.attempts[-1]):
                    # The first TS1 of the next phase closes the final trial.
                    assert self.time-self.attempt_start >= 1000 << (self.speed-3)
                    self.attempt_start = None
                if request:
                    if not self.reject:
                        assert preset == 4
                    elif self.attempt_start is None:
                        self.attempts.append(preset)
                        self.attempt_start = self.time
                    self.saw_request = True
            else:
                preset = 0xa0 | (self.pre_rx and self.goal == 5) if ts[4] & 0x80 else self.TS2
                assert ts[6] == 0 and ts[7] == preset and ts[8:] == bytes([self.TS2])*8, ts.hex()
                if self.sending_cfg and not self.best_ts2:
                    self.ts_interval = 0
            self.record(ts, b"".join(row[6:10] for row in decoded[1:]))
            if self.reject and request and self.consecutive >= 2:
                self.echo = preset
            if raw[0] == 0x1e and ts[6] & 4 and self.consecutive >= 2:
                self.ts_interval = 0

    def transmit(self, payload, header, command=0):
        if self.sent and self.sent % (16*self.symbols) == 0:
            self.wire(1 << 161)
        if self.sent % 4 == 0:
            command |= header << 162 if header else self.zero_header
        self.wire(command, payload)
        self.sent += 1

    def block(self, blocks, header=1):
        assert self.sent % 4 == 0
        for i in range(0, 16, 4):
            self.transmit([int.from_bytes(data[i:i+4], "little") for data in blocks], header)

    def ack_at_eds(self, ack, lead=None):
        # Lead counts groups of four Symbol Times from Ack to the end of the block.
        # Separate the two PIPE phases before the Ack, preserving the DLLP CRC.
        gap = lead or 0
        while self.sent % 4 != 3-gap or (gap == 3 and not self.sent % (16*self.symbols)):
            self.data_word(bytes(self.size))
        if gap == 3:
            # Align the Ack so the local EDS can finish three PCLKs later.
            for _ in range(16//self.symbols+1):
                if self.in_count % 16 == 12-3*self.symbols and self.in_count < 64*self.symbols:
                    break
                self.wire(1 << 161)
        frame = self.dllp_frame(ack.pack_crc())
        if gap:
            self.data_word(bytes(self.size-8) + frame)
            for _ in range(gap-1):
                self.data_word(bytes(self.size))
            frame = bytes(8)
        damaged = lead is not None
        eds = self.EDS ^ (int(damaged) << 20)
        self.expected_fault = 256 if damaged else 0
        self.data_word(bytes(self.size-16) + frame + bytes(4) + eds.to_bytes(4, "little"))
        control = self.speed >= 4 and self.sent_skips % 2 == 1
        blocks = [codec.skip(control, value) for codec, value in zip(self.encoders, self.in_margin)]
        self.sent_skips += 1
        self.block(blocks)
        if damaged:
            # Require Receiver Error before the trailing SKP finishes.
            assert not self.expected_fault and self.fault_time < self.time
            return self.eios_started

    def pm_tail(self, ack, missing):
        # Finish the DUT's EIOSQ before disturbing the opposite direction.
        self.exits = self.eios = 0
        for _ in range(64):
            self.control(ack)
            if self.eios and self.flags & 0x80:
                break
        assert self.eios == 1 and self.flags & 0x80
        if missing:
            # One lane sees EIOS, another sees a damaged SKP, and the
            # last one loses its marker before the receiver loses lock.
            self.end_stream()
            self.tx_stream = False
            self.expected_fault = 256
            rows = [b"\x66"*16]*self.lanes
            rows[1] = bytearray(self.encoders[1].skip())
            rows[1][1] ^= 1
            self.stall = 1 << (168+36*self.lanes+5*(self.lanes-1))
            self.block(rows)
            assert not self.flags & (15 << 17)
            self.stall = 0
        else:
            # Delay the last lane by 5 Gen5 W32 clocks (5 ns).
            while self.sent % 4 != 3 or self.sent % 64 == 63:
                self.data_word(bytes(self.size))
            data = bytes(self.size-4) + (self.EDS ^ 1 << 20).to_bytes(4, "little")
            tail = [codec.word(int.from_bytes(data[i::self.lanes], "little"))
                    for i, codec in enumerate(self.encoders)]
            self.expected_fault = 256
            self.tx_stream = False
            for tick in range(10):
                word = packed = 0
                for lane in range(self.lanes):
                    pos = tick - (5 if lane == self.lanes-1 else 0)
                    shift = 168+36*self.lanes+5*lane
                    if 0 <= pos <= 4:
                        packed |= (tail[lane] if pos == 0 else 0x66666666) << (36*lane)
                        word |= int(pos == 1) << (shift+1)
                    else:
                        word |= 1 << shift
                self.clock(word, packed)
                assert not self.flags & (15 << 17)
        self.sent = 0
        for _ in range(256):
            if self.exits:
                break
            self.wire(self.IDLE)
            assert not self.flags & (15 << 17)
        assert self.exits and self.eios == 1 and not self.expected_fault
        print("PIPE Gen5: Recovery in P0 after", "bad SKP with one absent marker" if missing
              else "corrupt EDS with 5 ns lane skew")
        first = len(self.dllps)
        self.resume(sleeping=False, early_exits=self.exits)
        return first

    def pm_eds(self):
        self.power_check = True
        self.pm_config(3)
        ack = Dllp()
        ack.type = D.PM_REQ_ACK
        first = 0
        for l2 in (False, True):
            if l2:
                self.request(Message(0x33))
                msg = self.receive()
                assert msg.fmt_type == T.MSG_GATHER
                self.release(msg)
            enter = D.PM_ENTER_L23 if l2 else D.PM_ENTER_L1
            for lead in ((0,) if l2 else range(4)):
                self.until(lambda: any(d.type == enter for d in self.dllps[first:]))
                self.exits = self.eios = 0
                started = self.ack_at_eds(ack, lead)
                # Keep acknowledging until the DUT initiates Recovery.
                for _ in range(256):
                    if self.exits:
                        break
                    assert not self.flags & (15 << 17)
                    self.control(ack)
                assert self.exits and self.eios == started, (lead, started, self.exits, self.eios)
                if lead == 0 or (lead == 3 and self.divider == 1):
                    assert started == (lead == 3), (lead, started)
                print(f"PIPE {enter.name}: Ack lead {4*lead} ST, completed {self.eios} EIOS before Recovery")
                first = len(self.dllps)
                self.resume(sleeping=False, early_exits=self.exits)
            if not l2 and self.speed == 5 and self.symbols == 4:
                for missing in (False, True):
                    self.until(lambda: any(d.type == enter for d in self.dllps[first:]))
                    first = self.pm_tail(ack, missing)
            self.sleep(l2, aligned=True)
            if not l2:
                self.resume()
                self.pm_config(0)
                assert self.cfg(0x44) & 3 == 0
                self.until(lambda: self.limits == self.expected)
        assert not self.bad and not any(d.type == D.NAK for d in self.dllps)

    def payload_eds(self, address, write, dest):
        # A and B occupy 40 and 60 bytes in either role. The final payload
        # DW of B looks like EDS, but its LCRC belongs to the next block.
        split, total = (20, 60) if self.root else (16, 52)
        for fault in (False, True):
            if fault:
                # Place the block at the usual EDS opportunity (372 blocks).
                for _ in range(self.next_skip-self.sent):
                    self.tick()
                assert self.sent == self.next_skip
                self.elastic = ElasticChannel(self)
                self.elastic.edits = ((3, (1,)+(0,)*(self.lanes-1)),)
            else:
                while self.sent % 4:
                    self.tick()
            offset = 64*fault
            base = address+offset
            image = bytes(range(offset, offset+total-4)) + self.EDS.to_bytes(4, "little")
            a, b = self.seq, (self.seq+1) % 4096
            write.set_addr_be_data(base, image[:split])
            self.charge(write)
            first = frame(write.pack(), a, False)
            after_a = self.expected.copy()
            write.set_addr_be_data(base+split, image[split:])
            self.charge(write)
            second = frame(write.pack(), b, False)
            assert (len(first), len(second)) == (40, 60)
            block = bytes(4*self.size-96) + first + second[:-4]
            start, count = len(self.dllps), self.writes
            for i in range(0, len(block), self.size):
                self.data_word(block[i:i+self.size])
            if fault:
                # A real SKP with no preceding EDS interrupts B. Lane 0
                # gains four SKPs while other lanes lag up to three beats.
                self.exits = 0
                self.expected_fault = 256
                self.recovery = True
                control = self.speed >= 4 and self.sent_skips % 2 == 1
                self.block([c.skip(control, v) for c, v in zip(self.encoders, self.in_margin)])
                self.sent_skips += 1
                self.next_skip += 372*4
                # The fourth beat carries the SKP start on lanes delayed
                # by three beats. Drain all lanes before releasing B's LCRC.
                last_start = self.time
                delay = [len(q)//4 for q in self.elastic.queue]
                assert self.elastic.count == 1 and delay == [1]+self.elastic.delay[1:]
                for t in range(max(delay)):
                    hold = sum(1 << (168+36*self.lanes+5*i) for i, n in enumerate(delay) if t >= n)
                    self.wire(hold, [0]*self.lanes)
                self.elastic = None
                assert not self.expected_fault and self.fault_time >= last_start
            self.data_word(second[-4:] + bytes(self.size-4))
            if fault:
                self.end_stream()
                self.tx_stream = False
                assert not self.flags & (1 << 26)
                self.resume(sleeping=False, early_exits=self.exits, refresh=True)
                self.until(lambda: any(d.type == D.NAK for d in self.dllps[start:]))
                assert self.writes == count+1 and self.limits == after_a
                assert all(d.seq == a for d in self.dllps[start:] if d.type in (D.ACK, D.NAK))
                self.send(second)  # Replay the exact bytes, without spending credits again.
            self.until(lambda: any(d.type == D.ACK and d.seq == b for d in self.dllps[start:]))
            self.seq = (b+1) % 4096
            read = Tlp()
            read.requester_id, read.tag = write.requester_id, 0x16
            read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
            read.set_addr_be(base, len(image))
            self.request(read)
            cpl = self.receive()
            assert cpl.fmt_type == T.CPL_DATA and cpl.status == CplStatus.SC
            assert (cpl.requester_id, cpl.completer_id, cpl.tag) == (read.requester_id, dest, read.tag)
            assert cpl.data == image and cpl.byte_count == len(image) and cpl.lower_address == base & 127
            self.until(lambda: self.limits == self.expected)
            assert self.writes == count+2 and not self.bad
            assert [d.seq for d in self.dllps[start:] if d.type == D.NAK] == ([a] if fault else [])
            print(f"PIPE payload EDS: {'SKP interruption and replay' if fault else 'continuous data'}, "
                  f"writes {a}/{b} delivered once, {len(image)} B read back")

    def eds_order(self, order):
        address = self.memory_window()+0x500
        if order == "skp":
            assert self.register(0x128) == 0
        self.power_check = True
        source, dest = (EP, ROOT) if self.root else (ROOT, EP)
        write = Tlp()
        write.requester_id = source
        write.fmt_type = T.MEM_WRITE if self.root else T.MEM_WRITE_64
        if order == "payload":
            return self.payload_eds(address, write, dest)
        data = bytearray()
        for start, end in ((0, 16), (16, 28)):
            write.set_addr_be_data(address+start, bytes(range(start, end)))
            self.charge(write)
            data.extend(frame(write.pack(), self.seq, False))
            self.seq = (self.seq+1) % 4096
        data.extend(self.EDS.to_bytes(4, "little"))
        # Align EDS to the final DW. Pick a boundary without a PIPE pause
        # so the invalid block reaches the DUT before the last beat retires.
        pad = -(self.sent*self.size+len(data)) % (4*self.size)
        if not (self.sent+(pad+len(data))//self.size) % (16*self.symbols):
            pad += 4*self.size
        data = bytes(pad)+data
        if order == "skp":
            # At x2 the last DW and EDS span four bytes per lane.
            self.elastic = ElasticChannel(self, spacing=4//self.symbols if self.lanes == 2 else 1)
        for i in range(0, len(data), self.size):
            self.data_word(data[i:i+self.size])
        self.tx_stream = False
        self.expected_fault = 256
        # Count only EIEOS from this Recovery. The first one can arrive
        # while the last delayed lane is still finishing its SKP.
        self.exits = 0
        if order == "fts":
            self.block([bytes.fromhex("55474ec7ccc6c9256eec887f808d8b8e")]*self.lanes)
        elif order == "skp":
            # Keep the first symbol intact. Logical lane 0 sees the
            # damaged second symbol first when the other lanes lag.
            channel, self.elastic = self.elastic, None
            rows = [bytearray(codec.skip()) for codec in self.encoders]
            rows[0][1] ^= 1
            beats = 16 // self.symbols
            for tick in range(beats+max(channel.delay)):
                start = tick*self.symbols
                packed = sum(int.from_bytes(row[start:start+self.symbols], "little") << (36*i)
                             for i, row in enumerate(rows))
                # Stop each lane after its final SKP byte. All lanes
                # restart together at the first Recovery ordered set.
                hold = sum(1 << (168+36*self.lanes+5*i) for i, delay in enumerate(channel.delay)
                           if tick >= beats+delay)
                for _ in range(self.divider-1):
                    self.clock(1 << 161, 0)
                self.clock(*channel.transfer(hold | (int(tick == 0) << 162), packed, adjust=False))
            self.sent += 4
        else:
            self.block([self.encoder.idle_exit]*self.lanes, int(order, 2))
        assert not self.expected_fault and not self.flags & (1 << 26)
        self.resume(sleeping=False, early_exits=self.exits)
        assert self.writes == 2, self.writes
        assert self.flags & (1 << 26) and not any(d.type == D.NAK for d in self.dllps)
        if order == "skp":
            pin = self.first_pin + (self.lanes-1 if self.reverse else 0)
            status = self.register(0x128)
            assert status == 1 << pin, (status, pin)
        write.set_addr_be_data(address+28, bytes(range(28, 32)))
        self.request(write)
        read = Tlp()
        read.requester_id, read.tag = source, 0x16
        read.fmt_type = T.MEM_READ if self.root else T.MEM_READ_64
        read.set_addr_be(address, 32)
        self.request(read)
        cpl = self.receive()
        assert cpl.fmt_type == T.CPL_DATA and cpl.status == CplStatus.SC
        assert cpl.requester_id == source and cpl.completer_id == dest and cpl.tag == read.tag
        assert cpl.data == bytes(range(32))
        assert self.writes == 3 and not self.bad
        self.until(lambda: self.limits == self.expected)
        fault = {"fts": "FTS", "skp": "damaged SKP"}.get(order, f"EIEOS with SyncHeader {order}")
        print(f"PIPE EDS + {fault}: two writes delivered once, Recovery to L0, new write and 32 B readback")

    def reserve_ack_slot(self, compensate=False):
        # Avoid both SKP deadlines. For the second retrain, request it
        # three native beats before the 65th PIPE clock (Sync Headers).
        self.until(lambda: self.next_skip-self.sent > 32 and 8 < self.rx_words % 1488 < 1488-32
                   and (self.in_count == 61*4 if compensate else self.in_count < 44*4 and self.sent % 64 < 44))

    def early_ack(self, seq):
        self.exits = 0
        self.register(0x70, 0x20)
        self.until(lambda: self.ended)
        # 4.2.2.3.2: the last x4 beat contains IDL, one DLLP and EDS.
        while self.sent % 4 != 3:
            self.data_word(bytes(self.size))
        packet = self.dllp_frame(Dllp.create_ack(seq).pack_crc())
        self.data_word(bytes(4)+packet+self.EDS.to_bytes(4, "little"))
        self.tx_stream = False
        ack = self.time-2
        if not self.in_count:
            # The RP just withheld TxDataValid. Its EIEOS starts later.
            assert self.ended and self.time == self.eds_at[1]+4 and self.last_l0 < ack
            return ack, self.time-3, "Sync Header gap"
        start = self.os_start-3
        assert self.last_l0 < start < ack and self.time <= start+15
        assert start == self.eds_at[1]+1
        assert self.exits == 1 or self.rx_blocks[0][:1] == b"\x00"
        return ack, start, "EIEOS"

    def end_stream(self):
        while self.sent % 4 != 3:
            self.data_word(bytes(self.size))
        self.data_word(bytes(self.size-4) + self.EDS.to_bytes(4, "little"))

    def skip(self):
        if self.speed < 3:
            super().skip()
        elif self.sent >= self.next_skip:
            control = False
            if self.tx_stream:
                self.end_stream()
                control = self.speed >= 4 and self.sent_skips % 2 == 1
                self.sent_skips += 1
            blocks = [codec.skip(control, value) for codec, value in zip(self.encoders, self.in_margin)]
            if control and self.corrupt:
                lane, pos, mask = self.corrupt
                blocks[lane] = bytearray(blocks[lane])
                blocks[lane][pos] ^= mask
                self.corrupt = None
            self.block(blocks)
            self.next_skip += 372*4

    def exit_sequence(self):
        for _ in range(2 if self.speed == 5 else 1):
            self.block([codec.exit() for codec in self.encoders])
        self.ts_interval = 0

    def ts(self, identifier, link, lane, change, ec=0, request=None, extend=0):
        if self.speed < 3:
            super().ts(identifier, link, lane, change)
            return
        if self.ts_interval == 32:
            self.exit_sequence()
        self.skip()
        rates = self.rates(identifier, change)
        first = identifier == self.TS1
        data = bytearray([0x1e if first else 0x2d, link, lane, 32, rates, 0] + [identifier]*10)
        if first:
            # Advertise full swing and P4. Ask the DUT to move its transmitter
            # to P6 so that an unchanged P4 response will fail the check.
            data[6] = ec | (0x20 if request is None else 0x84 | request << 3)
            if change and not self.root:
                data[6] |= 0x80
            data[7:10] = bytes([40, 12, 0] if ec == 1 else [0, 40, 0])
            if self.encoder.precode:
                data[7] |= 0x40
            data[9] |= (int.from_bytes(data[6:10], "little").bit_count() & 1) << 7
        else:
            data[6] = 0
            if change:
                data[7] = 0x80 | self.initial << 3 | (self.pre_tx and self.goal == 5)
        self.ts_interval += 1
        blocks = []
        for lane, codec in enumerate(self.encoders):
            data[2] = lane
            row = data
            if self.reject and first and not lane and request is None and ec != 1 and self.echo != 4:
                # Keep P6 taps when rejecting P7, then echo P6 for the retry.
                row = data.copy()
                row[6] = data[6] & 0x87 | self.echo << 3
                pre = 4 if self.echo == 5 else 5
                row[7:10] = bytes([data[7] & 0x40 | pre, 40-pre, 0x40 if self.echo == 7 else 0])
                row[9] |= (int.from_bytes(row[6:10], "little").bit_count() & 1) << 7
            if extend >> lane & 1:
                row = row.copy()
                row[7] |= 0x80
                row[9] ^= 0x80  # TS1 parity covers Retimer Equalization Extend.
            blocks.append(codec.train(row))
        self.block(blocks)

    def phase(self, sent, expected):
        if self.eq_extend and self.speed >= 4 and sent == (3 if self.root else 2):
            self.extend_phase(sent, expected)
        for _ in range(2048 if self.reject else 512):
            if (self.last == (self.TS1, self.number, 0, 0) and self.identity[2] & 3 == expected
                    and self.consecutive >= 2):
                return
            self.ts(self.TS1, self.number, 0, 0, ec=sent)
        raise TimeoutError(f"Expected EC={expected}, received {self.phase_count}, last={self.identity.hex()}")

    def extend_phase(self, phase, expected):
        # Base 5.0 4.3.7.2. Keep the opposite Pseudo Port active until the
        # DUT clears Reset EIEOS Interval Count on every preset request.
        prior = self.phase_count[expected]
        args = self.TS1, self.number, 0, 0
        active = (1 << self.lanes)-1
        for _ in range(2048 if self.reject else 512):
            self.ts(*args, ec=phase, extend=active)
            if self.consecutive >= 2 and all(row[6] & 0x87 == 0x80 | phase for row in self.last_ts1):
                break
        else:
            raise TimeoutError(f"Phase {phase} evaluation did not finish with Extend set")

        # Inject isolated clears on the last Lane while all others clear.
        # Leave eight more TS1s for an early phase change to reach PIPE.
        last = 1 << (self.lanes-1)
        start = self.phase_count[phase]
        for mask in [active]*8 + [0, last]*4 + [last]*8:
            self.ts(*args, ec=phase, extend=mask)
        # Finish the pair exactly at a normal 32-TS1 EIEOS boundary.
        for _ in range((30-self.ts_interval) % 32):
            self.ts(*args, ec=phase, extend=last)
        held = self.phase_count[phase]-start
        assert held >= 16 and self.phase_count[expected] == prior, (held, self.phase_count)
        self.phase_start.pop(expected, None)
        for _ in range(2):
            self.ts(*args, ec=phase)
        released = self.time
        # Leave just one qualifying pair. A third clear would mask a late exit.
        for _ in range(8):
            if expected in self.phase_start:
                break
            self.ts(*args, ec=phase, extend=active)
        assert self.phase_start.get(expected, 0) > released, (phase, released, self.phase_start)
        print(f"PIPE Gen{self.speed} Phase {phase}: held for {held} TS1s, Lane {self.lanes-1} released")

    def profile(self, lane):
        if not self.dynamic:
            return 40, 12
        pin = self.first_pin + (self.lanes-1-lane if self.reverse else lane)
        # The PHY model uses different full swing and low frequency
        # limits per rate and physical pair, independent of logical ID.
        return (((32, 10), (36, 12)), ((40, 12), (44, 14)),
                ((48, 14), (52, 16)))[self.speed-3][pin % 2]

    def request_preset(self, phase):
        # Send a continuous request for at least one microsecond, including
        # 500 ns of settling and the PIPE round trip before evaluating it.
        for request in ((13, 6) if self.initial > 10 else (6,)):
            for n in range(64 << (self.speed-3)):
                self.ts(self.TS1, self.number, 0, 0, ec=phase, request=request)
                if n == 1:
                    second_end = self.time
            if request == 6:
                # The MAC reserves 256 ns after the write Ack. Measure from
                # the second request's end to the first reply's leading word.
                assert self.p6_at is not None
                delay = (self.p6_at-second_end)/(1 << (self.speed-3))
                assert delay >= 256, (self.speed, phase, delay)
                print(f"PIPE Gen{self.speed} Phase {phase}: first P6 response after {delay:g} ns")
            assert self.consecutive >= 2 and self.identity[2] & 3 == phase
            for lane, ts in enumerate(self.last_ts1):
                fs, _ = self.profile(lane)
                pre = (fs+4)//8
                assert ts[6] >> 3 & 15 == request
                expected = (0, fs, 0x40) if request == 13 else (pre, fs-pre, 0)
                assert (ts[7] & 63, ts[8], ts[9] & 0x7f) == expected, (lane, ts.hex())

    def reset_blocks(self):
        self.in_count = self.exits = self.rx_words = 0
        self.out_margin = [0x9c38]*self.lanes
        self.in_margin = self.out_margin.copy()
        self.corrupt = None
        self.sds_seen = self.control_seen = self.saw_initial = False
        self.stream_skips = self.sent_skips = 0
        self.stream = self.tx_stream = self.ended = self.sending_cfg = self.saw_request = False
        self.phase_count = [0]*4
        self.phase_start = {}
        self.p6_at = None
        self.next_skip = 372*4
        if self.waking:
            # Electrical Idle resets DC balance. Data parity survives L1
            # through the Control SKP that precedes the new SDS.
            for codec in self.encoders+self.decoders:
                codec.balance = 0
            if self.speed >= 4:
                tx = sum(c.parity << i for i, c in enumerate(self.decoders))
                rx = sum(c.parity << i for i, c in enumerate(self.encoders))
                print(f"PIPE L1 parity by lane: DUT TX={tx:#x} RX={rx:#x}")
        else:
            self.attempts, self.echo, self.attempt_start = [], 4, None
            self.encoders = [BlockCodec(self.speed, self.pre_rx, i) for i in range(self.lanes)]
            self.decoders = [BlockCodec(self.speed, self.pre_tx, i) for i in range(self.lanes)]
            self.encoder, self.decoder = self.encoders[0], self.decoders[0]
        self.rx_blocks = [bytearray() for _ in self.decoders]

    def status32(self):
        phases = 3 if self.phase1_only else 15
        return (phases | self.enhanced << 6 | self.pre_tx << 8 | self.pre_rx << 9 |
                (self.enhanced == 2) << 10)

    def idle_retry(self, lock, cfg):
        # At Gen3 each Symbol time is 1 ns.
        # Do not send SDS until the DUT has timed out of Recovery.Idle.
        eios, exits = self.eios, self.exits
        self.idle_marks = []
        for _ in range(126_000):
            self.ts(*cfg)
            assert self.flags & 0x10 and not self.intervals
            if self.sds_seen and not self.stream:
                break
        else:
            raise TimeoutError("no EIEOS after delayed SDS")
        elapsed = self.time-self.sds_at
        marks = self.idle_marks
        self.idle_marks = None
        # Observe complete blocks, allowing the last outbound TS2 to finish.
        assert self.eios == eios and self.exits == exits+1, (eios, self.eios, exits, self.exits)
        assert 1_999_936 <= elapsed <= 2_000_128, elapsed
        assert 330 <= len(marks) <= 331, len(marks)
        assert all(b-a in self.skip_gaps for a, b in zip(marks, marks[1:]))
        self.sds_seen = self.sending_cfg = False
        self.stream_skips = self.best_ts2 = 0
        self.exit_sequence()
        self.respond(lock, lock, 8)
        self.exchange_ts2(cfg, 16)
        print(f"PIPE Gen3 Idle retry: {elapsed} ns, {len(marks)} SKPs, EDS and EIEOS")

    def high_speed(self, goal):
        self.goal = goal
        self.enter_speed()
        if self.late_gen3:
            assert self.standard_ts2 and self.eq_ts2 >= 32, (self.standard_ts2, self.eq_ts2)
            self.legacy = False
            print(f"PIPE RP: {self.standard_ts2} standard TS2 then {self.eq_ts2} EQ TS2 with P4")
        else:
            assert not self.dllps
        self.expected_cfg = cfg = self.TS2, self.number, 0, 0
        self.best_ts2 = 0
        if self.rc_interval and goal < self.target:
            # Start the peer after one complete header compensation period
            # so both PIPE directions have the same block and gap phase.
            for _ in range(65*self.divider):
                if not self.in_count:
                    break
                self.wire(self.IDLE)
            assert not self.in_count
            self.consecutive = 0
        self.exit_sequence()
        if self.root:
            self.phase(0, 1)
            self.phase(1, 2)
            self.request_preset(2)
            self.phase(3, 0)
        else:
            self.phase(1, 1)
            assert self.saw_initial
            if not self.phase1_only:
                self.phase(2, 3)
                self.request_preset(3)
        if self.phase1_only:
            assert self.phase_count[1] and not any(self.phase_count[2:]) and not self.saw_request
        else:
            assert self.saw_request and all(self.phase_count[1:]), self.phase_count
        if self.reject:
            assert self.attempt_start is None, "unfinished trial"
            assert self.attempts == [4, 5, 6, 7, 6] and self.echo == 6, self.attempts
            print(f"PIPE Gen{goal} Lane 0 partner NACK P7, evaluation order {self.attempts}")
        self.exit_sequence()
        lock = self.TS1, self.number, 0, 0
        previous = self.phase_count[0]
        first_zero = None
        for sent in range(32):
            if first_zero is None and self.phase_count[0] > previous:
                first_zero = sent
            if (self.last == cfg or self.last == lock and self.identity[2] & 3 == 0) and self.consecutive >= 8:
                break
            self.ts(*lock)
        else:
            raise TimeoutError(f"no Gen{self.speed} lock: {self.counts}")
        if not self.root:
            # Count at the wire, including the receiver and transmitter
            # pipelines. The LTSSM threshold itself is checked in tb_loopback.
            required = 8 if self.phase1_only else 2
            assert first_zero is not None and first_zero >= required
            print(f"PIPE Gen{self.speed}: first EC=00 response after {first_zero} partner TS1s")
        self.exchange_ts2(cfg, 16)
        if self.test_idle_retry:
            self.idle_retry(lock, cfg)
        if self.idle_guard and self.speed == self.target:
            # Data Blocks without SDS are outside the Data Stream.
            for _ in range(8):
                self.ts(*cfg)
            assert self.sds_seen, "expected DUT Recovery.Idle"
            for _ in range(16):
                self.data_word(bytes(self.size))
                assert not self.flags & (1 << 26), "L0 before SDS"
            print(f"PIPE Gen{goal}: ignored four zero Data Blocks before SDS")
        if self.speed >= 4:
            self.block([codec.skip(control=True) for codec in self.encoders])
        self.block([codec.sds() for codec in self.encoders])
        self.tx_stream = True
        for _ in range(16):
            self.tick()
        assert self.sds_seen and self.after_first >= 16 and self.flags & 0x10, (self.sds_seen, self.after_first, self.flags)
        if not self.root:
            assert not self.dllps, "Upstream DLLP before first Downstream DLLP"
        self.recovery = False
        result = "Phase 1 only" if self.phase1_only else "EQ P6 accepted"
        print(f"PIPE Gen{self.speed}: {result}, EC counts {self.phase_count}, "
              f"{self.exits} EIEOS, SDS and data, DUT precoding "
              f"TX={int(self.decoder.precode)} RX={int(self.encoder.precode)}")

    def margining(self):
        """Exercise both the configuration and Control SKP paths of §4.2.13."""
        def reg(addr, value=None):
            if not self.root:
                return self.cfg(addr, value)
            if value is None:
                self.tick(command(0, addr))
                return int(self.csr, 16)
            self.tick(1 << 41 | command(0, addr, value))
            if addr >= 0x1e8:
                self.out_margin[(addr-0x1e8)//4-self.first_pin] = value

        def controls(incoming=False):
            # For a write, wait until the command was captured at the
            # start of a Control SKP and checked on every transmitted lane.
            # For a fault, check the first response before a clean repeat.
            self.checked_margin = None
            previous = self.sent_skips//2
            for _ in range(6200):
                self.tick()
                if (self.sent_skips//2 > previous if incoming else self.checked_margin == self.out_margin):
                    for _ in range(4):
                        self.tick()
                    return
            raise TimeoutError("missing Control SKP")

        assert reg(0x1e0) == 0x10027 and reg(0x1e4) & 0x10000
        speed = reg(0x90) & 0xffff
        reg(0x90, speed | 32)
        receiver = 1 if self.root else 6
        idle = 0x9c38
        addresses = [0x1e8+4*(self.first_pin+i) for i in range(self.lanes)]
        if self.margin_chain:
            assert reg(0x90) >> 22 & 3 == 1, "Retimer not qualified"
            addr = addresses[0]

            def transfer(cmd, status, deferred=False):
                start = self.time
                reg(addr, cmd)
                controls()  # decode the downstream Control SKP first
                self.in_margin[0] = status if not cmd & 7 else idle
                controls(incoming=True)
                for kind, pair in self.grant.items():
                    self.advertise(kind, pair)
                # Two complete Control SKP intervals fit in 14 us at Gen4.
                # A deferred local Clear must not inherit the older report.
                for n, expected in enumerate((idle, status) if deferred else (status,), 1):
                    while self.time-start < n*14*(250 << (self.speed-1)):
                        self.tick()
                    value = reg(addr)
                    assert value == expected << 16 | cmd, (hex(cmd), n, hex(value), hex(expected))

            transfer(idle, idle)
            for cmd, status in ((0x0219, 0x8019), (0x5510, 0x5512), (0x5511, 0x5511),
                                (0x5510, 0x5512), (0x0f10, 0x0f12), (0x5510, 0x5512),
                                (0x5511, 0x5511)):
                transfer(cmd, status, cmd == 0x5511)
                transfer(idle, idle)
            assert reg(0x128) == 0
            reg(0x90, speed)
            print(f"PIPE Gen{self.speed} RP pin {self.first_pin}: delayed active and idle Clears, Stop")
            return

        reports = (0x17, 32, 32, 20, 5, 0, 0, 0, self.pins-1)

        def issue(pairs):
            for addr, (cmd, _) in zip(addresses, pairs, strict=True):
                assert reg(addr) == idle*0x10001
                reg(addr, cmd)
            controls()
            for addr, (cmd, status) in zip(addresses, pairs):
                value = reg(addr)
                assert value == status << 16 | cmd, (hex(addr), hex(cmd), hex(status), hex(value))
                reg(addr, idle)
            controls()

        # Each command, including the intervening No Command, stays
        # latched long enough to check an entire Control SKP on the wire.
        def groups(choices):
            n = len(choices)
            for start in range(0, n, self.lanes):
                yield [choices[(start+i) % n] for i in range(self.lanes)]

        for group in groups(list(enumerate(reports))):
            issue([((0x88+field) << 8 | 8 | receiver, value << 8 | 8 | receiver)
                   for field, value in group])
        issue([(0xc310 | receiver, 0xc310 | receiver)]*self.lanes)
        for group in groups([(24, 6), (24, 70), (32, 9), (32, 137)]):
            for delta in (0, 1):
                issue([((offset+delta) << 8 | kind | receiver, 0x8000 | kind | receiver)
                       for kind, offset in group])
            for cmd in (0x0f10, 0x5510):
                issue([(cmd, cmd | receiver)]*self.lanes)

        pin = self.first_pin+self.lanes-1
        lane = 0 if self.reverse else self.lanes-1
        addr = addresses[-1]
        # A retimer response for Receiver 2 is visible only through a
        # validated Control SKP. An EP always uses local command registers.
        assert reg(addr) == idle*0x10001 and reg(0x128) == 0
        expected = 0x880a if self.root else idle
        if self.root:
            reg(addr, expected)
        self.in_margin[lane] = 0x170a if self.root else 0x880e
        for position, mask in ((13, 3), (14, 0x80)):
            # Two flipped CRC bits preserve parity. The next fault
            # changes just the parity bit, keeping the CRC correct.
            self.corrupt = lane, position, mask
            controls(incoming=True)
            assert not self.corrupt and reg(0x128) == 1 << pin
            assert reg(addr) == idle << 16 | expected
            reg(0x128, 1 << pin)
            assert reg(0x128) == 0
        controls(incoming=True)
        assert reg(addr) == (0x170a if self.root else idle) << 16 | expected
        assert reg(0x128) == 0
        reg(addr, idle)
        self.in_margin[lane] = idle
        reg(0x90, speed)
        print(f"PIPE margin: {self.lanes} lanes, timing, voltage, control CRC/parity faults on pin {pin}")

    def skp_tail(self):
        self.memory_window()
        self.until(lambda: self.limits == self.expected)
        # Count valid DUT words from electrical idle, excluding PIPE gaps.
        # Each 372-block interval has 1488 words on a 32-bit PIPE.
        due = ((self.rx_words + 32)//1488+1)*1488
        for _ in range(1600):
            if self.rx_words >= due-20:
                break
            self.tick()
        # A peer SKP may advance tick() by several words. End write 1
        # one block before due. Write 2 spans 124 bytes including framing.
        first = 2*(due-4-self.rx_words)-5
        assert 1 <= first <= 27
        lengths = first, 26, 27
        for i, size in enumerate(lengths):
            self.hold_req = 1 << 33 | command(1, 0x42000000+256*i, 0xd7000000+i, words=size)
            if i < 2:
                self.until(lambda: not self.hold_req)
        # Keep write 3 asserted across EDS and SKP. receive() verifies
        # sequence numbers and ACKs each independently decoded packet.
        for i, size in enumerate(lengths):
            if i == 1:
                # Capture the end before receive() sends an ACK and advances time.
                self.until(lambda: self.tlps)
                assert self.eds_at == (due+12, self.tlp_end+2), (self.eds_at, self.tlp_end)
            pkt = self.receive()
            assert pkt.fmt_type == T.MEM_WRITE and pkt.requester_id == EP
            assert pkt.address == 0x42000000+256*i and pkt.length == size
            assert pkt.data == (0xd7000000+i).to_bytes(4*size, "little")
        assert self.skip_word == due+16 and not self.hold_req
        assert self.accepted_at > self.skip_end and self.tlp_start > self.skip_end, (
            self.accepted_at, self.skip_end, self.tlp_start)
        print(f"PIPE SKP: MWr lengths {lengths} DW, LCRC + EDS word {due+12}, SKP ends {self.skip_word}")

    def cross_skip(self):
        count = 1 if self.speed == 3 else 2
        for _ in range(count*1600):
            if min(self.stream_skips, self.sent_skips) >= count:
                return
            self.tick()
        raise TimeoutError("no bidirectional SKP inside Data Stream")


def check_ur(c, read, target, offset, count):
    assert c.fmt_type == T.CPL and c.status == CplStatus.UR
    assert c.completer_id == target and c.requester_id == read.requester_id and c.tag == read.tag
    # Check the original byte address, including the first enabled byte.
    # The packed request's address field is already aligned to a DW.
    assert (c.byte_count, c.lower_address) == (count, offset & 127), c


def endpoint_config(link):
    # Base 5.0 7.3.1, 7.3.3 and 2.2.9. A non-ARI EP ignores the
    # Device Number on a Type 0 read. Link.cfg checks the Completer ID.
    alias = PcieId(EP.bus, 31, 0)
    assert link.cfg(0, target=alias) == 0x00051234
    # F04h is absent. The successful write captures the BDF, but its
    # data must not alias Command at 004h.
    link.cfg(0xf04, 0xffffffff)
    assert link.cfg(0xf04, target=alias) == 0
    assert link.cfg(4, target=alias) == 0x00100000

    # Function 7 and Type 1 both take precedence over a register lookup.
    link.cfg(4, 6)
    for target, read, write in ((PcieId(EP.bus, 31, 7), T.CFG_READ_0, T.CFG_WRITE_0),
                                (PcieId(3, 0, 0), T.CFG_READ_1, T.CFG_WRITE_1)):
        for kind, offset in ((read, 0xf04), (read, 4), (write, 4)):
            req = Tlp()
            req.fmt_type, req.requester_id, req.completer_id, req.tag = kind, ROOT, target, 0x300 | link.seq
            req.set_addr_be(offset, 4)
            if kind == write:
                req.set_data(bytes(4))
            link.request(req)
            check_ur(link.receive(), req, EP, 0, 4)
        assert link.cfg(4, target=alias) == 0x00100006
    link.until(lambda: link.limits == link.expected)


def endpoint(link):
    assert link.cfg(0, first=True) == 0x00051234
    if isinstance(link, PipeLink) and (link.retimers or link.disable == "mixed"):
        assert link.cfg(0x8c) >> 23 & 3 == 3
        assert link.cfg(0x90) >> 22 & 3 == int(link.retimers)
        print(f"PIPE Retimer: {int(link.retimers)} qualified in Link Status 2")
    if isinstance(link, BlockLink):
        pin = link.first_pin
        completed = 3 if link.phase1_only else 15
        lower = 0 if link.direct else completed
        assert link.cfg(0x90) >> 17 & 15 == lower
        assert link.cfg(0x70) >> 16 & 0x3ff == (link.lanes << 4) + link.speed
        if link.speed >= 4:
            assert link.cfg(0x16c) & 31 == lower
            assert link.cfg(0x170) == 0
        if link.speed == 5:
            assert link.cfg(0x1ac) == link.status32()
            assert link.cfg(0x1c0+4*(pin//4)) >> (8*(pin%4)) & 255 == link.initial << 4
        if link.initial > 10 and not link.direct:
            assert link.cfg(0x12c+4*(pin//2)) >> (16*(pin%2)+8) & 15 == link.initial
            if link.speed >= 4:
                assert link.cfg(0x180+4*(pin//4)) >> (8*(pin%4)+4) & 15 == link.initial
    # The first Type 0 write assigns the bus number. Subsequent writes
    # can renumber the bus, including while the Link remains in L0.
    temporary = PcieId(7, 0, 0)
    link.cfg(0x10, 0xffffffff, target=temporary)
    assert link.cfg(0x10, target=temporary) == 0xfffff00c
    link.cfg(0x10, BASE & 0xffffffff)
    link.cfg(0x14, BASE >> 32)
    link.cfg(4, 6)
    link.cfg(0x68, 0x5850)
    assert link.cfg(0x68) == 0x5850
    image = bytearray(1024)
    for addr, data in ((0, bytes(range(256))*2), (512, bytes(reversed(range(256)))*2),
                       (640, bytes(range(32, 160))), (256, bytes(range(256))),
                       (125, b"partial-byte-enables")):
        wr = Tlp()
        wr.fmt_type, wr.requester_id = T.MEM_WRITE_64, ROOT
        wr.set_addr_be_data(BASE+addr, data)
        link.request(wr, inject=addr == 0)
        image[addr:addr+len(data)] = data
    rd = Tlp()
    rd.fmt_type, rd.requester_id, rd.tag = T.MEM_READ_64, ROOT, 0x1ab
    rd.set_addr_be(BASE+3, 1021)
    link.request(rd)
    for i in range(2):
        c = link.receive()
        assert c.fmt_type == T.CPL_DATA and c.status == CplStatus.SC
        assert (c.requester_id, c.completer_id, c.tag) == (ROOT, EP, rd.tag)
        assert (c.lower_address, c.byte_count) == ((3, 1021), (0, 512))[i]
        assert c.data == image[512*i:512*(i+1)]
    assert link.bad == 1 and link.writes == 5
    for offset, size in ((640, 128), (256, 256)):
        rd.set_addr_be(BASE+offset, size)
        link.request(rd)
        c = link.receive()
        assert c.byte_count == size and c.data == image[offset:offset+size]
    rd.set_addr_be(BASE+4096+17, 3)
    link.request(rd)
    check_ur(link.receive(), rd, EP, 17, 3)
    link.cfg(0x54, 0xfee01000)
    link.cfg(0x58, 1)
    link.cfg(0x5c, 0xa55a)
    link.cfg(0x50, 0x10000)
    msi = link.trigger(1)
    assert msi.fmt_type == T.MEM_WRITE_64 and msi.requester_id == EP
    assert msi.address == 0x1_fee01000 and msi.data == b"\x5a\xa5\x00\x00"
    # An ACK releases the retry slot, not the sole advertised Posted header.
    for _ in range(16):
        link.tick(1 << 32)
        assert not (link.flags & 2) and not link.tlps
    link.release(msi, 1 << 32)
    assert link.trigger(1).pack() == msi.pack()
    dma = link.trigger(2, command(0, 0x80001040, words=4))
    assert dma.fmt_type == T.MEM_READ and dma.requester_id == EP
    assert dma.address == 0x80001040 and dma.get_be_byte_count() == 16
    cpl = Tlp.create_completion_data_for_tlp(dma, ROOT)
    cpl.set_data(bytes(range(16)))
    cpl.lower_address, cpl.byte_count = 0x40, 16
    link.request(cpl)
    link.result(dma.address, int.from_bytes(bytes(range(16)), "little"), 4, 16, 0x40)


def root_port(link, config_only=False, cfg_aborts=False):
    if isinstance(link, BlockLink) and link.speed == 5:
        link.tick(command(0, 0x1ac))
        assert int(link.csr, 16) == link.status32(), link.csr
    for offset, value in ((0x18, 0x30200), (0x1c, 0x1010), (0x20, 0x80008000),
                          (0x24, 0x90019001), (0x28, 1), (0x2c, 1), (4, 7), (0x68, 0x5850)):
        link.tick(1 << 41 | command(0, offset, value))

    def issue(op, kind, address, data=0, target=EP, release=True):
        req = link.trigger(2, command(op, address, data, target))
        assert req.requester_id == ROOT and req.fmt_type == kind and req.address == address, req
        assert req.length == 1 and req.first_be == 15 and req.last_be == 0
        if op in (2, 3):
            assert req.completer_id == target
        if op & 1:
            assert req.data == data.to_bytes(4, "little")
        if release:
            link.release(req)
        return req

    def complete(req, value=None, status=CplStatus.SC):
        target = req.completer_id if req.fmt_type in (T.CFG_READ_0, T.CFG_WRITE_1) else EP
        c = Tlp.create_completion_for_tlp(req, target, value is not None, status)
        c.byte_count = 4
        if req.fmt_type in (T.MEM_READ, T.MEM_READ_64):
            c.lower_address = (req.address & 0x7c) + req.get_first_be_offset()
        if value is not None:
            c.set_data(value.to_bytes(4, "little"))
        link.request(c)
        if status != CplStatus.CRS:
            absent = req.fmt_type == T.CFG_READ_0 and status != CplStatus.SC
            expected = 0xffffffff if absent else value or 0
            link.result(req.address, expected, int(value is not None), 4, c.lower_address, status)

    if cfg_aborts:
        # Base 5.0 2.3.2 and Table 7-11. A failed downstream read sets
        # Secondary Status even when both local error reporting paths are armed.
        reg = link.register
        reg(4, 0x107)
        reg(0x68, 0x585f)
        reg(0x7c, 7)

        def check_status(bits):
            assert reg(0x7c) == 7
            assert reg(0x1c) == bits << 16 | 0x1111
            assert reg(4) == 0x100107 and reg(0x68) == 0x585f

        check_status(0)
        missing = issue(2, T.CFG_READ_0, 0, target=PcieId(2, 0, 1))
        complete(missing, status=CplStatus.UR)
        check_status(0x2000)
        failed = issue(2, T.CFG_READ_0, 8)
        assert failed.tag == missing.tag
        complete(failed, status=CplStatus.CA)
        check_status(0x3000)
        reg(0x1c, 0x10001111)
        check_status(0x2000)
        reg(0x1c, 0x20001111)
        check_status(0)
        again = issue(2, T.CFG_READ_0, 8)
        assert again.tag == failed.tag
        complete(again, 0xff000001)
        check_status(0)
        link.until(lambda: link.limits == link.expected)
        return

    cfg = issue(2, T.CFG_READ_0, 0)
    if config_only:
        complete(cfg, 0x00051234)
        return
    complete(cfg, status=CplStatus.CRS)
    retry = link.receive()
    assert retry.pack() == cfg.pack() and not link.results
    link.release(retry)
    complete(retry, 0x00051234)
    complete(issue(3, T.CFG_WRITE_1, 0x10, 0x82000000, PcieId(3, 4, 0)))
    complete(issue(2, T.CFG_READ_0, 0, target=PcieId(2, 0, 1)), status=CplStatus.UR)
    complete(issue(5, T.IO_WRITE, 0x1040, 0x80010002))
    complete(issue(4, T.IO_READ, 0x1040), 0x76219801)
    issue(1, T.MEM_WRITE_64, BASE, 0x87654321)

    # Hold a second MRd until the peer returns its only NP header credit.
    a = issue(0, T.MEM_READ, 0x80001040, release=False)
    held = 1 << 33 | command(0, BASE+0x234)
    for _ in range(12):
        link.tick(held)
        assert not (link.flags & 4) and not link.tlps
    link.release(a, held)
    b = issue(0, T.MEM_READ_64, BASE+0x234)
    assert a.tag != b.tag
    complete(b, 0x44332211)
    complete(a, 0xdeadbeef)

    # Now act as a bus-mastering Endpoint on the incoming link.
    write = Tlp()
    write.fmt_type, write.requester_id = T.MEM_WRITE, EP
    write.set_addr_be_data(0x41000000, bytes(range(256)))
    link.request(write, inject=True)
    read = Tlp()
    read.fmt_type, read.requester_id, read.tag = T.MEM_READ, EP, 0x38c
    read.set_addr_be(0x41000000, 256)
    link.request(read)
    c = link.receive(retry=True)
    assert c.completer_id == ROOT and c.requester_id == EP and c.tag == read.tag
    assert c.fmt_type == T.CPL_DATA and c.lower_address == 0
    assert c.status == CplStatus.SC and c.byte_count == 256 and c.data == write.data
    assert link.writes == 1 and link.bad == 1
    read.fmt_type = T.MEM_READ_64
    read.set_addr_be(BASE+41, 11)
    link.request(read)
    check_ur(link.receive(), read, ROOT, 41, 11)

    if isinstance(link, PipeLink):
        # Hold application responses off. The non-prefetchable I/O
        # target must not see any cycle when all bytes are disabled.
        link.stall = 1 << (167+36*link.lanes)
        for kind in (T.IO_READ, T.IO_WRITE, T.MEM_READ):
            req = Tlp()
            req.fmt_type, req.requester_id, req.tag = kind, EP, 0x327
            req.set_addr_be(0x41000040 if kind == T.MEM_READ else 0x2040, 4)
            req.first_be = 0
            if kind == T.IO_WRITE:
                req.set_data(b"\xff"*4)
            link.request(req)
            c = link.receive()
            assert not link.flags & (1 << 23) and c.status == CplStatus.SC
            assert (c.completer_id, c.requester_id, c.tag) == (ROOT, EP, req.tag)
            assert (c.byte_count, c.lower_address) == ((1, 64) if kind == T.MEM_READ else (4, 0))
            assert c.fmt_type == (T.CPL if kind == T.IO_WRITE else T.CPL_DATA)
            assert c.data == (b"" if kind == T.IO_WRITE else bytes(4))
        link.stall = 0


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("The protocol checks require Python assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gen", type=int, choices=range(1, 6))
    parser.add_argument("--model", type=Path, help="Run a precompiled native tb_peer executable")
    parser.add_argument("--root-port", action="store_true")
    parser.add_argument("--pipe", action="store_true", help="Connect a PIPE peer to the full RTL")
    parser.add_argument("--lanes", type=int, default=1, choices=(1, 2, 4, 8, 16))
    parser.add_argument("--port-lanes", type=int, choices=(1, 2, 4, 8, 16), help="Physical lane count on the DUT")
    parser.add_argument("--first-pin", type=int, default=0, help="Lowest connected physical lane on the DUT")
    parser.add_argument("--width", type=int, default=32, choices=(8, 16, 32), help="PIPE bits per lane")
    parser.add_argument("--pclk-khz", type=int, nargs=4, default=(0,)*4, metavar=("G1", "G2", "G3", "G4"),
                        help="PCLK in kHz for Gen1 through Gen4 (zero selects the native clock)")
    parser.add_argument("--all-rates", action="store_true", help="Handshake even on an unchanged PCLK")
    parser.add_argument("--reverse", action="store_true", help="Reverse the incoming lane order at the DUT Endpoint")
    parser.add_argument("--idle-guard", action="store_true", help="Offer disjoint Gen1/2 Idle or zero Data Blocks before SDS")
    parser.add_argument("--idle-timeout", action="store_true", help="Wait 2 ms for Gen3 Recovery.Idle retry")
    parser.add_argument("--delay-idle", action="store_true", help="Keep sending TS2 during DUT Idle")
    parser.add_argument("--renumber", action="store_true", help="Reverse an EP Lane assignment during Configuration")
    parser.add_argument("--poll-variation", action="store_true",
                        help="Vary controls and inject disparity errors during Gen1 Polling")
    parser.add_argument("--invert", action="store_true", help="Swap the incoming pair during PIPE training")
    parser.add_argument("--direct", nargs="?", const="full", choices=("full", "no-eq", "short", "edge"),
                        help="Offer Gen5 bypass, No Equalization Needed, or seven/eight bypass TS2s")
    parser.add_argument("--vary-precode", action="store_true", help="Change Gen5 EQ TS2 precode requests")
    parser.add_argument("--precode", choices=("off", "tx", "rx", "both"),
                        help="Gen5 precoding, specified from the DUT's viewpoint (default both)")
    parser.add_argument("--dlf", choices=("scaled", "plain", "skip"), default="scaled",
                        help="Advertise Scaled FC, exchange no features, or start directly with InitFC1")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--late-gen3", action="store_true", help="EP first advertises Gen3 on entering Recovery")
    modes.add_argument("--retimers", action="store_true", help="Qualify Retimer presence at the Endpoint")
    modes.add_argument("--messages", action="store_true", help="Check Message routing, INTx and slot power limits")
    modes.add_argument("--errors", action="store_true", help="Check local and forwarded error Messages")
    modes.add_argument("--cfg-aborts", action="store_true", help="Check EP configuration decoding or RP Secondary Status after UR and CA")
    modes.add_argument("--poison", action="store_true", help="Check poisoned writes and error reporting")
    modes.add_argument("--poison-length", action="store_true", help="Check PCI parity for poisoned TLPs beyond the RX slot")
    modes.add_argument("--enumerate", action="store_true", help="Enumerate the PIPE Endpoint and deliver its MSI")
    modes.add_argument("--reads", nargs="?", const="tags", choices=("tags", "split", "refill"),
                       help="Hold results across 32 Tags, uneven fragments or a 4 KiB FIFO refill")
    modes.add_argument("--posted-order", action="store_true", help="Hold an EP write across a DMA Completion")
    modes.add_argument("--np-windows", action="store_true", help="Change RP bridge windows while NP requests wait for a write")
    modes.add_argument("--read-resize", nargs="?", const="short", choices=("short", "page"),
                       help="Change RP MPS after the RAM accepts a read, optionally restore it during a full-page response")
    modes.add_argument("--page", action="store_true", help="Full-page read, in-flight NAK and masked write")
    modes.add_argument("--timing", choices=("normal", "extended", "overlap", "silence", "initial-silence", "retrain"),
                        help="Measure replay or Recovery after missing DLLPs on PIPE")
    modes.add_argument("--prefix", action="store_true", help="Reject unsupported TLP prefixes after Link checks")
    modes.add_argument("--digest", type=int, choices=(128, 256, 512, 1024, 2048, 4096), metavar="BYTES",
                        help="Exercise TLP Digest handling at the selected maximum payload")
    modes.add_argument("--elastic", nargs="?", const="normal", choices=("normal", "pair", "alias", "cross"),
                       help="Vary SKPs, mimic a TS, or cross shortened and extended SKPs with writes")
    modes.add_argument("--credit-window", action="store_true", help="Exhaust scaled header and data credits independently")
    modes.add_argument("--ack-window", nargs="?", const="replay", choices=("init", "replay", "recovery", "busy", "maximum", "duplex"),
                       help="Check ACKs during initialization, replay, Recovery, a 4 KiB Completion or simultaneous replays")
    modes.add_argument("--bad-skp", nargs="?", const="symbols", choices=("symbols", "disparity", "train", "pm"),
                       help="Damage SKP or report disparity at a write boundary, before training or after PM_Request_Ack")
    modes.add_argument("--rx-disparity", action="store_true", help="Inject Gen1/2 disparity at STP and after END")
    modes.add_argument("--sequence", action="store_true", help="Probe sequence gaps, duplicates and nullified TLPs")
    modes.add_argument("--wrap", action="store_true", help="Wrap both sequence and flow-credit spaces on PIPE")
    modes.add_argument("--traffic", action="store_true", help="Concurrent writes and cumulative ACK deadlines")
    modes.add_argument("--skp-tail", action="store_true", help="Check LCRC and EDS sharing the last PIPE word before SKP")
    modes.add_argument("--rc-interval", action="store_true", help="Align the first peer TS2 with RP training set 32")
    modes.add_argument("--margin-chain", action="store_true", help="RP Retimer broadcast, delayed Clear and Stop")
    modes.add_argument("--margin", action="store_true", help="Lane margining commands, status and Control SKP")
    modes.add_argument("--d3-reports", action="store_true", help="Check EP error notification timing across D3hot")
    modes.add_argument("--queued-wake", action="store_true", help="Wake L1 for a TLP blocked during PCI-PM entry")
    modes.add_argument("--power", nargs="?", const="normal", choices=("normal", "lock"),
                       help="PCI-PM D3hot, L1 wake and L2/L3 Ready; lock drops RxValid before RxElecIdle")
    parser.add_argument("--rcb-128", action="store_true",
                        help="Set the Endpoint's Link Control RCB to 128 bytes for --reads")
    parser.add_argument("--dynamic", action="store_true", help="Exercise per-lane PHY preset discovery")
    parser.add_argument("--disable-scramble", dest="disable",
                        choices=("single", "pair", "held", "partial", "foreign", "mixed", "alternate"),
                        help="Vary the Disable Scrambling bit during Configuration.Complete")
    parser.add_argument("--phase1-only", action="store_true",
                        help="End Endpoint equalization after Phase 1 using EC=00")
    parser.add_argument("--reject", action="store_true", help="Reject the P7 request on logical lane zero")
    parser.add_argument("--eq-extend", action="store_true", help="Hold Gen4/5 equalization using a Retimer")
    parser.add_argument("--reserved", action="store_true",
                        help="Send a reserved initial preset and a rejected adjustment to the Endpoint")
    modes.add_argument("--eds-order", nargs="?", const="fts", choices=("fts", "00", "11", "skp", "pm", "payload"),
                       help="Check EDS ordering after writes or PM_Request_Ack, or distinguish EDS from payload")
    args = parser.parse_args()
    if args.power == "lock" and not args.root_port:
        parser.error("--power lock requires --root-port")
    if not args.pipe and (args.traffic or args.credit_window or args.wrap or args.page or args.timing or args.power or args.queued_wake or
                          args.reads or args.poison or args.poison_length or args.errors or args.messages or args.sequence or args.ack_window or args.elastic or args.digest or args.prefix):
        parser.error("The selected traffic scenario requires --pipe")
    if args.bad_skp and (not args.pipe or (args.gen or 1)>2 or args.width!=32 or not 2<=args.lanes<=8):
        parser.error("--bad-skp needs Gen1/2 x2, x4 or x8 with 32-bit PIPE")
    if args.bad_skp == "pm" and (args.root_port or args.lanes not in (2, 4)):
        parser.error("--bad-skp pm needs a Gen1/2 x2 or x4 PIPE Endpoint at 32 bits")
    if args.rx_disparity and (not args.pipe or (args.gen or 1) > 2):
        parser.error("--rx-disparity needs Gen1/2 PIPE")
    if args.d3_reports and (not args.pipe or args.root_port):
        parser.error("--d3-reports requires a PIPE Endpoint")
    if args.posted_order and (not args.pipe or args.root_port):
        parser.error("--posted-order requires a PIPE Endpoint")
    if args.np_windows and not (args.pipe and args.root_port):
        parser.error("--np-windows requires a PIPE Root Port")
    if args.cfg_aborts and not args.pipe:
        parser.error("--cfg-aborts requires --pipe")
    if args.read_resize and not (args.pipe and args.root_port):
        parser.error("--read-resize requires a PIPE Root Port")
    if args.enumerate and (not args.pipe or args.root_port):
        parser.error("--enumerate requires a PIPE Endpoint")
    if args.rcb_128 and (not args.reads or args.root_port):
        parser.error("--rcb-128 requires --reads on an Endpoint")
    tags = 32 if args.reads == "tags" else 8
    if args.elastic == "pair" and ((args.gen or 1) > 2 or args.lanes > 2):
        parser.error("--elastic pair needs Gen1/2 x1 or x2 to defer two SKPs behind one TLP")
    if args.elastic in ("alias", "cross") and ((args.gen or 1) > 2 or args.lanes != 2 or args.width != 32 or args.disable):
        parser.error(f"--elastic {args.elastic} needs a scrambled Gen1/2 x2 link with 32-bit PIPE")
    maximum = (args.timing == "overlap" or args.elastic in ("pair", "alias", "cross") or args.reads == "refill" or
               args.ack_window in ("maximum", "duplex") or args.read_resize == "page")
    minimum = args.wrap or args.credit_window or args.poison_length or args.timing == "retrain"
    payload = 4096 if maximum else 128 if minimum else args.digest or 512
    if (args.invert or args.poll_variation or args.delay_idle or args.lanes > 1 or args.width != 32) and not args.pipe:
        parser.error("--invert, --poll-variation, --delay-idle, narrow words and multiple lanes require --pipe")
    if (any(args.pclk_khz) or args.all_rates) and not args.pipe:
        parser.error("--pclk-khz and --all-rates require --pipe")
    # PIPE 5.1 Table 3-1, clock multiples relative to one transfer per PCLK.
    allowed = {
        8:  ((1, 2, 4, 8, 16), (1, 2, 4, 8), (1, 2, 4), (1, 2)),
        16: ((1, 2, 4), (1, 2), (1, 2), (1,)),
        32: ((1, 4), (1, 2), (1, 2), (1,)),
    }[args.width]
    ratios = [1]*5
    for i, khz in enumerate(args.pclk_khz):
        native = (2_000_000//args.width) << i
        if khz and khz not in [native*n for n in allowed[i]]:
            parser.error(f"Unsupported Gen{i+1} PCLK {khz} kHz at {args.width} bits")
        ratios[i] = (khz or native)//native
    if (args.reverse or args.renumber) and (args.root_port or not args.pipe or args.lanes == 1):
        parser.error("--reverse and --renumber require a multi-lane PIPE Endpoint")
    lanes, reverse = args.lanes, int(args.reverse)
    pins = args.port_lanes or lanes
    if args.first_pin < 0 or args.first_pin+lanes > pins or (pins != lanes and not args.pipe):
        parser.error("The connected group must fit inside the specified PIPE port")
    gen, root, pipe = args.gen or (1 if args.pipe else 5), int(args.root_port), int(args.pipe)
    if args.timing == "retrain" and not (root and args.width == 32 and ratios[gen-1] == 1 and
                                         (gen <= 2 and lanes <= 2 or gen >= 3 and lanes == 4)):
        parser.error("--timing retrain needs a native W32 PIPE Root Port, Gen1/2 x1/x2 or Gen3+ x4")
    if args.ack_window in ("recovery", "busy") and (gen > 2 or lanes < 8 or args.width != 32 or ratios[gen-1] != 1):
        parser.error(f"--ack-window {args.ack_window} needs native Gen1/2 x8/x16 W32 PIPE")
    if args.ack_window == "duplex" and not (root and gen == 1 and lanes == 2):
        parser.error("--ack-window duplex needs a Gen1 x2 PIPE Root Port")
    initial_silence = args.timing == "initial-silence"
    if args.late_gen3 and not (pipe and root and gen == 3):
        parser.error("--late-gen3 requires --pipe --root-port --gen 3")
    if initial_silence and (root or gen < 3):
        parser.error("--timing initial-silence requires a Gen3+ PIPE Endpoint")
    if args.eds_order and (not pipe or gen < 3):
        parser.error("--eds-order requires Gen3 or higher with PIPE")
    if args.eds_order == "payload" and (args.width != 32 or lanes not in (8, 16)):
        parser.error("--eds-order payload requires x8 or x16 with 32-bit PIPE")
    if args.eds_order == "pm" and (root or lanes*args.width < 128):
        parser.error("--eds-order pm requires an Endpoint with at least 16 bytes per PIPE transfer")
    if args.skp_tail and (not pipe or root or gen < 3 or lanes != 2 or args.width != 32):
        parser.error("--skp-tail requires a Gen3+ x2 PIPE Endpoint at 32 bits")
    if args.idle_guard and (not pipe or (gen < 3 and lanes == 1)):
        parser.error("--idle-guard needs a multi-lane Gen1/2 link or Gen3+ with --pipe")
    if args.idle_timeout and (not pipe or gen != 3 or args.delay_idle):
        parser.error("--idle-timeout requires --pipe --gen 3 and replaces --delay-idle")
    if args.rc_interval and not (pipe and root and gen >= 4 and not args.direct):
        parser.error("--rc-interval requires a sequential Gen4 or Gen5 PIPE Root Port")
    if args.margin_chain and not (pipe and root and gen >= 4 and not args.disable):
        parser.error("--margin-chain requires --pipe --root-port and Gen4 or Gen5 with scrambling")
    if args.margin and not (pipe and gen >= 4):
        parser.error("--margin requires --pipe and Gen4 or Gen5")
    if args.disable and (not pipe or args.retimers):
        parser.error("--disable-scramble needs a PIPE peer without --retimers")
    if args.disable == "partial" and lanes == 1:
        parser.error("Partial Disable Scrambling requires multiple lanes")
    if args.retimers and (root or not pipe):
        parser.error("--retimers requires a PIPE Endpoint")
    if args.phase1_only and (root or not pipe or gen < 3 or args.reject or args.reserved):
        parser.error("--phase1-only needs a Gen3+ PIPE Endpoint without preset adjustment requests")
    if args.eq_extend and (not pipe or gen < 4 or args.phase1_only):
        parser.error("--eq-extend requires Gen4/5 PIPE with all equalization phases")
    if args.reserved and not (pipe and gen >= 3 and not root):
        parser.error("--reserved requires a Gen3+ PIPE Endpoint")
    if (args.dynamic or args.reject) and not (pipe and gen >= 3):
        parser.error("--dynamic and --reject require --pipe at Gen3 or higher")
    if args.direct in ("short", "edge") and args.retimers:
        parser.error("Late bypass and Retimer detection use different TS2 sequences")
    if (args.direct or args.precode or args.vary_precode) and not (pipe and gen == 5):
        parser.error("--direct, --precode and --vary-precode require --pipe --gen 5")
    mode = args.precode or ("both" if pipe and gen == 5 else "off")
    pre_tx, pre_rx = int(mode in ("tx", "both")), int(mode in ("rx", "both"))
    parameters = dict(ROOT_PORT=root, PIPE=pipe, PRECODE=pre_rx, LANES=lanes, PIPE_WIDTH=args.width,
                      PINS=pins, FIRST_PIN=args.first_pin, TAGS=tags, REVERSE=reverse, PAYLOAD=payload, DYNAMIC=int(args.dynamic),
                      REJECT=int(args.reject), PHASE1_ONLY=int(args.phase1_only), ALL_RATES=int(args.all_rates))
    parameters.update({f"F{i+1}": khz for i, khz in enumerate(args.pclk_khz)})
    model = args.model.resolve() if args.model else None
    os.chdir(Path(__file__).resolve().parents[1])
    simulator = ["vvp", "-i", "build/tb_peer.vvp"]
    if model:
        simulator = [str(model)]
        # Probe with closed input so an older model cannot wait for training.
        result = subprocess.run([*simulator, "+params"], input="", stdout=subprocess.PIPE,
                                text=True, check=True, timeout=10)
        actual = result.stdout.partition("\n")[0].split()
        if len(actual) != 1+len(parameters) or actual[0] != "PARAMS":
            raise SystemExit("Rebuild tb_peer with parameter reporting")
        for (key, expected), found in zip(parameters.items(), actual[1:]):
            if str(expected) != found:
                raise SystemExit(f"tb_peer {key}={found}, expected {expected}")
    elif os.name == "nt":
        settings = "; ".join(f"{k}={v}" for k, v in parameters.items())
        subprocess.run(["pwsh", "-NoProfile", "-Command",
                        f"./sim/run.ps1 peer -CompileOnly -Parameters @{{{settings}}}"], check=True)
    else:
        Path("build").mkdir(exist_ok=True)
        subprocess.run(["iverilog", "-g2012", "-s", "tb_peer",
                        *(f"-Ptb_peer.{k}={v}" for k, v in parameters.items()), "-o", "build/tb_peer.vvp",
                        "-f", "rtl/files.f", "sim/pipe_sideband.sv", "sim/tb_peer.sv"], check=True)
    if args.margin_chain:
        simulator.append(f"+margin_chain={args.first_pin}")
    with subprocess.Popen([*simulator, f"+gen={gen}"], text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        timeout = 2700 if args.idle_timeout or args.wrap or args.timing == "silence" or initial_silence else 240 if args.margin or args.margin_chain or args.delay_idle or payload == 4096 else 60
        watchdog = Timer(timeout*pins*(32//args.width)*max(ratios)*(4 if pins != lanes else 1), proc.kill)
        watchdog.start()
        try:
            partner = Link if not pipe else PipeLink if gen < 3 else BlockLink
            link = partner(proc, gen, payload, args.dlf)
            if pipe:
                link.rc_interval, link.rc_trace, link.rc_rates = args.rc_interval, None, []
                link.margin_chain = args.margin_chain
                link.late_gen3 = args.late_gen3
                link.symbols, link.ratios = args.width//8, ratios
                link.pins, link.first_pin = pins, args.first_pin
                link.dynamic, link.reverse, link.retimers = args.dynamic, args.reverse, args.retimers
                link.vary_precode, link.reject = args.vary_precode, args.reject
                link.eq_extend = args.eq_extend
                link.phase1_only, link.disable = args.phase1_only, args.disable
                link.wait_idle, link.test_idle_retry = args.delay_idle, args.idle_timeout
                link.idle_guard = args.idle_guard
                link.poll_variation, link.renumber = args.poll_variation, args.renumber
                link.training_error = args.errors
                link.initial = 15 if args.reserved else 4
                if initial_silence:
                    link.quiet = 0
                if args.late_gen3:
                    link.legacy = True
                link.train(root, args.invert, args.direct, pre_tx, pre_rx, lanes)
                if args.late_gen3:
                    # Base 5.0 §4.2.3. Software enables Gen3 on a quiescent Gen1 link.
                    link.initialize()
                    assert link.speed == 1 and link.flags & (1 << 26)
                    link.offered = link.standard_ts2 = link.eq_ts2 = 0
                if initial_silence:
                    link.initial_silence()
                for goal in range(5 if link.direct else 3, gen+1):
                    link.high_speed(goal)
            if args.traffic or args.ack_window == "busy":
                link.grant[D.UPDATE_FC_P] = (link.BURST, link.BURST)
            elif args.skp_tail:
                link.grant[D.UPDATE_FC_P] = (3, 21)
            elif args.credit_window:
                link.grant[D.UPDATE_FC_P] = (1, 2, 2, 3) if link.scale_code else (4, 32)
                link.grant[D.UPDATE_FC_NP] = (1, 1, 3, 2) if link.scale_code else (16, 4)
            elif args.wrap:
                link.grant[D.UPDATE_FC_P] = (8, 8)
            if not args.late_gen3:
                link.initialize(initiate=pipe and gen >= 3 and not root, check_acks=args.ack_window == "init")
            if pipe and gen >= 3:
                link.cross_skip()
            if args.rc_interval:
                assert link.rc_trace is None and link.rc_rates == list(range(3, gen)), link.rc_rates
            if pipe and gen == 2:
                link.speed_change()
            if args.dlf != "scaled":
                if root:
                    link.tick(command(0, 0x108))
                    status = int(link.csr, 16)
                else:
                    status = link.cfg(0x108)
                assert status == (0 if args.dlf == "skip" else 1 << 31), hex(status)
                print(f"DLF {args.dlf}: remote status {status:08x}, unscaled P/NP {list(link.limits.values())}")
            if args.late_gen3:
                assert link.flags & (1 << 26) and link.flags & 1
                assert link.register(0x70) >> 16 & 0x3ff == lanes << 4 | gen
                root_port(link, config_only=True)
                link.until(lambda: link.limits == link.expected)
            elif args.messages:
                link.messages()
            elif args.errors:
                link.error_reports()
            elif args.cfg_aborts and root:
                root_port(link, cfg_aborts=True)
            elif args.cfg_aborts:
                endpoint_config(link)
            elif args.poison:
                link.poisoned_writes()
            elif args.poison_length:
                link.poison_length()
            elif args.enumerate:
                asyncio.run(PipeHost(link).run())
            elif args.eds_order:
                if args.eds_order != "pm":
                    link.eds_order(args.eds_order)
            elif initial_silence:
                assert link.cfg(0) == 0x00051234
                assert link.cfg(0x70) >> 16 & 0x3ff == (lanes << 4) + gen
                link.until(lambda: link.limits == link.expected)
                assert not link.bad
            elif args.timing == "silence":
                link.silence()
            elif args.timing == "retrain":
                link.retrain_ack()
            elif args.timing == "overlap":
                link.overlap()
            elif args.rc_interval:
                assert link.flags & (1 << 26) and link.flags & 1
                assert link.register(0x70) >> 16 & 0x3ff == lanes << 4 | gen
            elif args.margin or args.margin_chain:
                link.margining()
            elif args.posted_order:
                link.posted_order()
            elif args.np_windows:
                link.np_windows()
            elif args.read_resize:
                link.read_resize(args.read_resize == "page")
            elif args.reads == "refill":
                link.refill_reads(args.rcb_128)
            elif args.reads == "split":
                link.split_reads(args.rcb_128)
            elif args.reads:
                link.reads(args.rcb_128)
            elif args.page:
                link.page()
            elif args.prefix:
                link.prefix()
            elif args.digest:
                link.digest()
            elif args.elastic:
                link.elastic_data(args.elastic)
            elif args.credit_window:
                link.credit_window()
            elif args.ack_window == "init":
                link.first_after_init()
            elif args.ack_window == "maximum":
                link.maximum_ack()
            elif args.ack_window == "duplex":
                link.ack_duplex()
            elif args.ack_window in ("recovery", "busy"):
                link.ack_recovery(args.ack_window == "busy")
            elif args.ack_window:
                link.ack_window()
            elif args.bad_skp == "pm":
                link.pm_skp()
            elif args.rx_disparity or args.bad_skp:
                link.write_boundary(args.bad_skp)
            elif args.sequence:
                link.sequence_errors()
            elif args.wrap:
                link.wrap()
            elif args.traffic:
                link.traffic()
            elif args.skp_tail:
                link.skp_tail()
            elif args.d3_reports:
                link.d3_reports()
            elif args.queued_wake:
                link.queued_wake()
            elif not args.power:
                (root_port if root else endpoint)(link)
                if pipe and lanes >= 8:
                    link.burst()
                if args.timing:
                    link.measure(args.timing == "extended")
                link.until(lambda: link.limits == link.expected)
            if pins != lanes:
                assert link.flags & 1
                assert link.register(0x6c) >> 4 & 63 == pins
                assert link.register(0x70) >> 20 & 63 == lanes
                link.until(lambda: link.limits == link.expected)
                print(f"PIPE x{pins} on pins {link.first_pin}..{link.first_pin+lanes-1}: "
                      f"two detections, 12 ms wait, Link Status x{lanes}")
            # Read Link Status before leaving the link in P2 or Detect.
            if args.eds_order == "pm":
                link.pm_eds()
            elif args.power:
                link.power_exchange(args.power == "lock")
            assert not link.tlps and not link.results
            proc.stdin.close()
            if proc.wait(timeout=5):
                raise SystemExit("Simulator failed")
        finally:
            watchdog.cancel()
            if proc.poll() is None:
                proc.kill()
    summary = ("EP-initiated Gen1 to Gen3, equalization and configuration read" if args.late_gen3 else
               "poison handling and error reporting" if args.poison else
               "oversized poison, PCI parity, ACK/NAK and retained read Tag" if args.poison_length else
               "host enumeration, BAR0 and MSI" if args.enumerate else
               "PM_Request_Ack with corrupt EDS, Recovery and retries to L1 and L2/L3 Ready" if args.eds_order == "pm" else
               "EDS inside a payload, SKP interruption, NAK and replay" if args.eds_order == "payload" else
               "invalid block after EDS and same-speed Recovery" if args.eds_order else
               "initial DLLP timeout, Recovery, equalization, InitFC and configuration" if initial_silence else
               "DLLP inactivity and same-speed Recovery" if args.timing == "silence" else
               "RcvrLock final and duplicate ACKs, replay timer held through Recovery" if args.timing == "retrain" else
               "4 KiB Completion overlap and replay" if args.timing == "overlap" else
               "Recovery TS2 and EIEOS intervals" if args.rc_interval else
               "Retimer broadcasts, delayed PHY Clear and Stop" if args.margin_chain else
               "configuration and per-lane margining" if args.margin else
               "DMA response ordered after a stalled Posted write" if args.posted_order else
               "RP queued memory, prefetchable and I/O: three CplD, one successful Cpl and four UR" if args.np_windows else
               "RP MPS restored during TC3 RO and TC7 NS reads, one RAM access each" if args.read_resize == "page" else
               "RP MPS 512 to 128, one RAM read, CplD sizes 124/128/128/128 B" if args.read_resize else
               "4 KiB refill and digest removal on wrap" if args.reads == "refill" else
               "full-page reservations, variable CplD lengths and unaligned byte enables" if args.reads == "split" else
               "32 Tags, response backpressure, split Completions and Tag reuse" if args.reads else
               "page read replay, byte enables and split Completions" if args.page else
               "Message routing, INTx and slot power" if args.messages else
               "local and forwarded error reporting" if args.errors else
               "RP configuration UR and CA, independent status clears and same-Tag reuse" if args.cfg_aborts and root else
               "EP Device 31, unimplemented register, Function 7 and Type 1 routing" if args.cfg_aborts else
               "prefix rejection, ACK/NAK, retained memory and live Tag" if args.prefix else
               "digest sizes, malformed TLPs and Completion data" if args.digest else
               "lane delays and elastic buffer adjustment" if args.elastic else
               "P and NP credit windows, rejected updates and replay" if args.credit_window else
               "empty ACK window during initialization and first TLP sequence zero" if args.ack_window == "init" else
               "ACK timing for a short write during a 4 KiB Completion" if args.ack_window == "maximum" else
               "simultaneous replay, duplicate ACK timing and 512 writes delivered once" if args.ack_window == "duplex" else
               "ACK timing under reverse writes after three Recoveries" if args.ack_window == "busy" else
               "ACK timing around same-speed Recovery" if args.ack_window == "recovery" else
               "ACK validity, Bad DLLP and suffix replay" if args.ack_window else
               "SKP disparity after PM_Request_Ack, P0 Recovery, L1 retry and D0" if args.bad_skp == "pm" else
               "Gen1/2 Receiver Error at write boundaries" if args.rx_disparity or args.bad_skp else
               "TLP sequence gaps, duplicates and cancellation" if args.sequence else
               "bidirectional sequence and FC counter wrap" if args.wrap else
               "continuous writes, readback and ACK latency" if args.traffic else
               "DMA writes across shared LCRC/EDS and the next SKP" if args.skp_tail else
               "D3hot error notification and D0 delivery" if args.d3_reports else
               "L1 entry with queued traffic and autonomous exit" if args.queued_wake else
               "RP L1 and L2/L3 Ready with RxValid dropping before RxElecIdle" if args.power == "lock" else
               "D3hot, L1, D0, PME_Turn_Off/Ack, L2/L3 Ready and Beacon" if args.power else
               "both replay directions, configuration, DMA")
    print(f"PASS Gen{gen} x{lanes} W{args.width} {'RP' if root else 'EP'}: next sequence peer/DUT {link.seq}/{link.dut_seq}, "
          f"{summary}, "
          f"P/NP header and data limits {list(link.limits.values())}")
