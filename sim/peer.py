"""Exercise the Endpoint with an independent post-descrambler link partner."""
from collections import deque
from pathlib import Path
from threading import Timer
import argparse
import os
import subprocess
import zlib

from cocotbext.pcie.core.dllp import Dllp, DllpType as D
from cocotbext.pcie.core.tlp import Tlp, TlpType as T, PcieId, CplStatus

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


def frame(packet, seq, legacy):
    number = seq.to_bytes(2, "big")
    trailer = zlib.crc32(number + packet).to_bytes(4, "little")
    if legacy:
        return b"\xfb" + number + packet + trailer + b"\xfd"
    return stp(len(packet) // 4 + 2, seq) + packet + trailer


class Link:
    def __init__(self, process, gen):
        self.proc = process
        self.legacy = gen < 3
        self.offset = 0
        self.seq = self.ep_seq = 0
        self.buf = bytearray()
        self.dllps = []
        self.tlps = deque()
        self.bad = self.writes = self.dma_done = 0
        self.flags = 0
        self.limits = {D.UPDATE_FC_P: (8, 256), D.UPDATE_FC_NP: (8, 8)}
        self.expected = self.limits.copy()

    def tick(self, word=0):
        self.proc.stdin.write(f"{word:x}\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line or line.startswith("FATAL"):
            raise RuntimeError(line or "Icarus stopped during a packet")
        raw, flags, writes, done = line.split()
        self.flags, self.writes, self.dma_done = int(flags, 16), int(writes), int(done)
        self.bad += self.flags >> 3
        if not self.buf and int(raw, 16) == 0:
            return
        keys = int(raw[0], 16)
        self.buf.extend(int(raw[1:], 16).to_bytes(4, "little"))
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
            assert control or 5 <= count <= 135, self.buf.hex()
            if len(self.buf) < count * 4:
                return
            body = self.buf[2:] if control else self.buf[4:-4]
            seq = (self.buf[2] & 15) << 8 | self.buf[3]
        if control:
            d = Dllp.unpack_crc(body)
            if d.type in self.limits:
                assert (d.vc, d.hdr_scale, d.data_scale) == (0, 1, 1)
                returned = d.hdr_fc, d.data_fc
                for old, new, bound in zip(self.limits[d.type], returned, self.expected[d.type]):
                    assert old <= new <= bound, d
                self.limits[d.type] = returned
            self.dllps.append(d)
        else:
            assert self.buf == frame(body, seq, self.legacy), "STP or LCRC"
            packet = Tlp.unpack(body)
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

    def control(self, dllp, command=0):
        packet = dllp.pack_crc()
        self.send(b"\x5c" + packet + b"\xfd" if self.legacy else SDP + packet, command)

    def until(self, condition):
        for _ in range(1024):
            if condition():
                return
            self.tick()
        raise TimeoutError(f"Endpoint stalled, flags={self.flags:x}, last DLLP={self.dllps[-1:]}")

    def initialize(self):
        self.until(lambda: self.dllps)
        first = self.dllps[0]
        assert first.type == D.DATA_LINK_FEATURE and first.feature_support == 1
        feature = Dllp()
        feature.type, feature.feature_support = D.DATA_LINK_FEATURE, 1
        self.control(feature)
        self.until(lambda: any(d.feature_ack for d in self.dllps))
        feature.feature_ack = True
        self.control(feature)
        for kinds in ((D.INIT_FC1_P, D.INIT_FC1_NP, D.INIT_FC1_CPL),
                      (D.INIT_FC2_P, D.INIT_FC2_NP, D.INIT_FC2_CPL)):
            for index, kind in enumerate(kinds):
                d = Dllp()
                d.type = kind
                d.hdr_scale = d.data_scale = 1
                d.hdr_fc, d.data_fc = ((1, 32), (1, 1), (0, 0))[index]
                self.control(d)
            self.until(lambda: any(d.type == kinds[-1] for d in self.dllps))
            for kind, expected in zip(kinds, ((8, 256), (8, 8), (0, 0))):
                d = next(d for d in self.dllps if d.type == kind)
                assert (d.vc, d.hdr_scale, d.data_scale) == (0, 1, 1), d
                assert (d.hdr_fc, d.data_fc) == expected, d
        self.until(lambda: self.flags & 1)

    def request(self, packet, inject=False):
        assert packet.check()
        wire = frame(packet.pack(), self.seq, self.legacy)
        if inject:
            damaged = bytearray(wire)
            damaged[21] ^= 0x10
            self.send(damaged)
            self.until(lambda: self.dllps[-1].type == D.NAK)
            assert self.dllps[-1].seq == (self.seq-1) % 4096 and self.bad == 1 and not self.writes
        # Only the original non-Completion TLP spends finite credits.
        # The short exchange remains below both modulo wrap points.
        if not packet.is_completion():
            pool = D.UPDATE_FC_P if packet.is_posted() else D.UPDATE_FC_NP
            headers, data = self.expected[pool]
            self.expected[pool] = headers+1, data+packet.get_data_credits()
        for _ in range(2 if inject else 1):
            start = len(self.dllps)
            self.send(wire)
            self.until(lambda: any(d.type == D.ACK and d.seq == self.seq for d in self.dllps[start:]))
        self.seq = (self.seq+1) % 4096

    def receive(self, retry=False):
        self.until(lambda: self.tlps)
        seq, pkt = self.tlps.popleft()
        assert seq == self.ep_seq
        if retry:
            self.control(Dllp.create_nak((seq-1) % 4096))
            self.until(lambda: self.tlps)
            again, copy = self.tlps.popleft()
            assert again == seq and copy.pack() == pkt.pack()
        self.control(Dllp.create_ack(seq))
        self.ep_seq = (seq+1) % 4096
        return pkt

    def cfg(self, offset, value=None, first=False):
        req = Tlp()
        req.fmt_type = T.CFG_READ_0 if value is None else T.CFG_WRITE_0
        req.requester_id, req.completer_id, req.tag = ROOT, EP, 0x302
        req.set_addr_be(offset, 4)
        if value is not None:
            req.set_data(value.to_bytes(4, "little"))
        self.request(req)
        c = self.receive(retry=first)
        assert c.fmt_type == (T.CPL_DATA if value is None else T.CPL)
        assert c.status == CplStatus.SC and c.tag == req.tag and c.requester_id == ROOT
        assert c.completer_id == (PcieId(0) if first else EP)
        assert c.byte_count == 4 and c.lower_address == 0
        return int.from_bytes(c.data, "little")

    def trigger(self, bit):
        for _ in range(64):
            self.tick(1 << (31+bit))
            if self.flags & (1 << bit):
                return self.receive()
        raise TimeoutError("application request stalled")


def exercise(link):
    link.initialize()
    assert link.cfg(0, first=True) == 0x00051234
    link.cfg(0x10, 0xffffffff)
    assert link.cfg(0x10) == 0xfffff00c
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
    rd.set_addr_be(BASE+4096, 4)
    link.request(rd)
    assert link.receive().status == CplStatus.UR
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
    update = Dllp()
    update.type = D.UPDATE_FC_P
    update.hdr_scale = update.data_scale = 1
    update.hdr_fc, update.data_fc = 2, 33
    link.control(update, 1 << 32)
    assert link.trigger(1).pack() == msi.pack()
    dma = link.trigger(2)
    assert dma.fmt_type == T.MEM_READ and dma.requester_id == EP
    assert dma.address == 0x80001040 and dma.get_be_byte_count() == 16
    cpl = Tlp.create_completion_data_for_tlp(dma, ROOT)
    cpl.set_data(bytes(range(16)))
    cpl.lower_address, cpl.byte_count = 0x40, 16
    link.request(cpl)
    link.until(lambda: link.dma_done == 1)
    link.until(lambda: link.limits == link.expected)
    assert not link.tlps


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("The protocol checks require Python assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gen", type=int, choices=range(1, 6), default=5)
    gen = parser.parse_args().gen
    os.chdir(Path(__file__).resolve().parents[1])
    if os.name == "nt":
        subprocess.run(["pwsh", "-NoProfile", "-File", "sim/run.ps1", "peer", "-CompileOnly"], check=True)
    else:
        Path("build").mkdir(exist_ok=True)
        subprocess.run(["iverilog", "-g2012", "-s", "tb_peer", "-o", "build/tb_peer.vvp",
                        "-f", "rtl/files.f", "sim/tb_peer.sv"], check=True)
    with subprocess.Popen(["vvp", "-i", "build/tb_peer.vvp", f"+gen={gen}"], text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        watchdog = Timer(60, proc.kill)
        watchdog.start()
        try:
            link = Link(proc, gen)
            exercise(link)
            proc.stdin.close()
            if proc.wait(timeout=5):
                raise SystemExit("Icarus failed")
        finally:
            watchdog.cancel()
            if proc.poll() is None:
                proc.kill()
    print(f"PASS independent Gen{gen} partner: {link.seq} host TLPs, {link.ep_seq} EP TLPs, "
          f"both replay directions, configuration, BAR, partial writes, MSI and DMA, "
          f"P/NP header and data limits {list(link.limits.values())}")
