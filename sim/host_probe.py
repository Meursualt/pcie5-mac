"""Have cocotbext-pcie enumerate the two connected RTL ports in tb_controller."""
import asyncio
import logging
from pathlib import Path
import subprocess
import sys

from cocotbext.axi import AddressSpace
from cocotbext.pcie.core.msi import MsiRegion
from cocotbext.pcie.core.caps import PciCapId
from cocotbext.pcie.core.pci import PciHostBridge
from cocotbext.pcie.core.utils import PcieId


class Host:
    def __init__(self, proc):
        self.proc = proc
        self.log = logging.getLogger("host")
        self.mem_address_space = AddressSpace(1 << 64)
        self.msi = MsiRegion(self)
        self.mem_address_space.register_region(self.msi, 0xfee00000)
        self.msi_alloc_vectors = self.msi.alloc_vectors
        self.accesses = [0, 0]

    def transfer(self, dev, addr, size, data=None):
        # Only slot 1 is populated on the host bus. The enumerator
        # discovers the secondary bus by programming the real Type 1 header.
        if not dev.bus and int(dev) != 8:
            return b"\xff"*size
        offset = addr & 3
        assert size and offset + size <= 4
        mask = ((1 << size)-1) << offset
        word = int.from_bytes(data, "little") << (8*offset) if data is not None else 0
        cmd = ((data is not None) << 64 | int(dev) << 48 | (addr & ~3) << 36 |
               mask << 32 | word)
        self.proc.stdin.write(f"{cmd:x}\n")
        self.proc.stdin.flush()
        for line in self.proc.stdout:
            if line.startswith("CFG "):
                self.accesses[bool(dev.bus)] += 1
                return int(line[4:], 16).to_bytes(4, "little")[offset:offset+size]
            print(line, end="")
        raise RuntimeError("Simulation ended during configuration")

    async def config_read(self, dev, addr, length, timeout=0, timeout_unit="ns"):
        data = bytearray()
        while len(data) < length:
            at = addr + len(data)
            data.extend(self.transfer(dev, at, min(length-len(data), 4-(at & 3))))
        return bytes(data)

    async def config_read_dword(self, dev, addr, byteorder="little", timeout=0, timeout_unit="ns"):
        return int.from_bytes(self.transfer(dev, addr, 4), byteorder)

    async def config_write(self, dev, addr, data, timeout=0, timeout_unit="ns"):
        self.transfer(dev, addr, len(data), data)

    async def run(self):
        bridge = PciHostBridge(self)
        bridge.io_limit = 0x1000
        bridge.mem_limit = 0xc0000000
        bridge.prefetchable_mem_limit = 0x1_90000000
        await bridge.probe()
        rp = bridge.find_device(PcieId(0, 1, 0))
        ep = bridge.find_device(PcieId(1, 0, 0))
        assert rp.header_type == 1 and rp.pcie_type() == 4
        assert ep.header_type == 0 and ep.pcie_type() == 0
        assert ep.upstream_bridge() is rp
        assert await rp.config_read_dword(0x18) == 0x10100
        assert ep.bar_size[0] == 4096 and ep.bar_addr[0] == 0x1_90000000
        assert await ep.config_read_qword(0x10) == ep.bar_addr[0] | 12
        await ep.enable_device()
        await ep.set_master()
        for dev in (rp, ep):
            assert (dev.vendor_id, dev.device_id) == (0x1234, 5)
            assert dev.capabilities == [(1, 0x40), (5, 0x50), (16, 0x60)]
            speed = (await dev.config_read_dword(0x6c)) & 15
            caps = [(0x25, 0x100)]
            if speed >= 3:
                caps.append((0x19, 0x120))
            if speed >= 4:
                caps.append((0x26, 0x160))
            if speed == 5:
                caps.append((0x2a, 0x1a0))
            if speed >= 4:
                caps.append((0x27, 0x1e0))
            assert dev.ext_capabilities == caps, dev.ext_capabilities
            assert await dev.config_read_word(4) & 6 == 6
            # Exercise every byte enable while MSI is still disabled.
            upper = dev.get_capability_offset(PciCapId.MSI) + 8
            expected = 0
            for lane, value in enumerate((0x12, 0x34, 0x56, 0x78)):
                expected |= value << (8*lane)
                await dev.config_write_byte(upper+lane, value)
                assert await dev.config_read_dword(upper) == expected
            assert await dev.enable_msi_range(1, 1) == 1
            assert await dev.config_read_dword(upper) == dev.msi_vectors[0].addr >> 32
        print(f"Probe {rp.pcie_id} -> {ep.pcie_id}: BAR0={ep.bar_addr[0]:#x}, "
              f"size={ep.bar_size[0]}, CSR/Type0={self.accesses}")
        self.proc.stdin.close()
        received = []
        for line in self.proc.stdout:
            print(line, end="")
            if line.startswith("MSI "):
                _, address, data = line.split()
                await self.mem_address_space.write(int(address, 16), int(data, 16).to_bytes(4, "little"))
                received.append(int(data, 16))
        assert self.proc.wait() == 0
        assert received == [ep.msi_vectors[0].data] and ep.msi_vectors[0].event.is_set()
        print("PASS host enumeration, resource assignment, bus mastering and MSI delivery")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Enable Python assertions")
    image = Path(sys.argv[1] if len(sys.argv) > 1 else "build/tb_controller.vvp")
    cmd = ["vvp", "-i", str(image)] if image.suffix == ".vvp" else [str(image.resolve())]
    with subprocess.Popen(cmd, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
        try:
            asyncio.run(Host(process).run())
        finally:
            if process.poll() is None:
                process.kill()
