"""crc32_d8: check value, golden frame FCS, residue, single-bit error."""
import cocotb
from cocotb.triggers import Timer
from common import GOLDEN_ARP


async def crc_bytes(dut, data, init=0xFFFFFFFF):
    c = init
    for b in data:
        dut.crc_in.value = c
        dut.data.value = b
        await Timer(1, unit="ns")
        c = int(dut.crc_out.value)
    return c


@cocotb.test()
async def crc_checks(dut):
    c = await crc_bytes(dut, b"123456789")
    assert (~c & 0xFFFFFFFF) == 0xCBF43926, f"C1 check value {~c & 0xFFFFFFFF:08X}"
    c = await crc_bytes(dut, GOLDEN_ARP[:60])
    fcs = (~c & 0xFFFFFFFF).to_bytes(4, "little")
    assert fcs == GOLDEN_ARP[60:], f"C2 FCS {fcs.hex()}"
    c = await crc_bytes(dut, GOLDEN_ARP)
    assert c == 0xDEBB20E3, f"C3 residue {c:08X}"
    bad = bytearray(GOLDEN_ARP)
    bad[17] ^= 0x10
    c = await crc_bytes(dut, bytes(bad))
    assert c != 0xDEBB20E3, "C4 corrupted frame must fail"
