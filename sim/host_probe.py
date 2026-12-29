"""Enumerate a PIPE Endpoint or two connected RTL ports with cocotbext-pcie."""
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
    def __init__(self, port):
        self.port = port
        self.log = logging.getLogger("host")
        self.mem_address_space = AddressSpace(1 << 64)
        self.msi = MsiRegion(self)
        self.mem_address_space.register_region(self.msi, 0xfee00000)
        self.msi_alloc_vectors = self.msi.alloc_vectors

    def transfer(self, dev, addr, size, data=None):
        offset = addr & 3
        assert size and offset + size <= 4
        mask = ((1 << size)-1) << offset
        word = int.from_bytes(data, "little") << (8*offset) if data is not None else None
        value = self.config_dw(dev, addr & ~3, mask, word)
        return value.to_bytes(4, "little")[offset:offset+size]

    def config_dw(self, dev, addr, mask, word):
        # The dual-port model has one Root Port in slot 1.
        if not dev.bus and int(dev) != 8:
            return 0xffffffff
        cmd = ((word is not None) << 64 | int(dev) << 48 | addr << 36 | mask << 32 | (word or 0))
        self.port.stdin.write(f"{cmd:x}\n")
        self.port.stdin.flush()
        for line in self.port.stdout:
            if line.startswith("CFG "):
                self.accesses[bool(dev.bus)] += 1
                return int(line[4:], 16)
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

    async def probe(self, bus=0):
        self.accesses = [0, 0]
        bridge = PciHostBridge(self)
        bridge.bus.bus_num = bus
        bridge.io_limit = 0x1000
        bridge.mem_limit = 0xc0000000
        bridge.prefetchable_mem_limit = 0x1_90000000
        await bridge.probe()
        rp = None if bus else bridge.find_device(PcieId(0, 1, 0))
        ep = bridge.find_device(PcieId(bus or 1, 0, 0))
        assert ep.header_type == 0 and ep.pcie_type() == 0 and ep.upstream_bridge() is rp
        if not bus:
            assert rp.header_type == 1 and rp.pcie_type() == 4
            assert await rp.config_read_dword(0x18) == 0x10100
        assert ep.bar_size[0] == 4096 and ep.bar_addr[0] == 0x1_90000000
        assert await ep.config_read_qword(0x10) == ep.bar_addr[0] | 12
        await ep.enable_device()
        await ep.set_master()
        for dev in ((ep,) if bus else (rp, ep)):
            assert (dev.vendor_id, dev.device_id) == (0x1234, 5)
            assert dev.capabilities == [(1, 0x40), (5, 0x50), (16, 0x60)]
            link_caps = await dev.config_read_dword(0x6c)
            assert link_caps & 0x7c00 == 0x7000  # L0s exit latency 111, ASPM unsupported
            speed = link_caps & 15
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
            # The bench checks RP retention and EP reset at re-enumeration.
            assert await dev.config_read_byte(0x0c) == 0
            await dev.config_write_byte(0x0c, 16)
            assert await dev.config_read_dword(0x0c) == (dev.header_type << 16 | 16)
            # Exercise every byte enable while MSI is still disabled.
            upper = dev.get_capability_offset(PciCapId.MSI) + 8
            expected = 0
            for lane, value in enumerate((0x12, 0x34, 0x56, 0x78)):
                expected |= value << (8*lane)
                await dev.config_write_byte(upper+lane, value)
                assert await dev.config_read_dword(upper) == expected
            assert await dev.enable_msi_range(1, 1) == 1
            assert await dev.config_read_dword(upper) == dev.msi_vectors[0].addr >> 32
        print(f"Probe {rp.pcie_id if rp else 'PIPE'} -> {ep.pcie_id}: BAR0={ep.bar_addr[0]:#x}, "
              f"size={ep.bar_size[0]}, CSR/Type0={self.accesses}")
        return ep

    async def run(self):
        received, expected = [0, 0], None
        for line in self.port.stdout:
            if line == "HOST_SCAN\n":
                ep = await self.probe()
                for slot in range(1, 32):
                    assert await self.config_read_dword(PcieId(1, slot, 0), 0) == 0xffffffff
                assert await self.config_read_dword(PcieId(1, 0, 7), 0) == 0xffffffff
                await self.config_write(PcieId(1, 31, 0), 4, bytes(2))
                assert await ep.config_read_word(4) & 6 == 6
                print("PASS 31 absent Devices, absent Function 7 and local write isolation")
                vectors = [ep.msi_vectors[0], ep.upstream_bridge().msi_vectors[0]]
                assert vectors[0].data != vectors[1].data
                self.port.stdin.write("0\n")
                self.port.stdin.flush()
                continue
            print(line, end="")
            if line.startswith("MSI_COUNT "):
                expected = [int(v) for v in line.split()[1:]]
            elif line.startswith(("MSI ", "RP_MSI ")):
                kind, address, data = line.split()
                port = int(kind == "RP_MSI")
                vector = vectors[port]
                assert int(address, 16) == vector.addr and int(data, 16) == vector.data
                await self.mem_address_space.write(vector.addr, vector.data.to_bytes(4, "little"))
                assert vector.event.is_set() and not vectors[1-port].event.is_set()
                vector.event.clear()
                received[port] += 1
        assert self.port.wait() == 0
        assert received == expected
        print(f"PASS host enumeration, resource assignment, bus mastering and MSI delivery EP/RP={received}")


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
