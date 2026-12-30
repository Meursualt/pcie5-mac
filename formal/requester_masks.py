"""Keep the 4096-byte response RAM write enable shallow for SMT solvers."""
from pathlib import Path
import re


def compact(line):
    prefix, sep, body = line.partition("(concat ")
    if not sep or "_m:W0M dut.response_" not in prefix:
        return line
    width = int(re.search(r"\(_ BitVec (\d+)\) $", prefix)[1])
    bit = body[:body.index(")")+1]
    # Replace only an exact replication of the same one-bit expression.
    expanded = ("(concat " + bit + " ")*(width-1) + bit + ")"*width
    if line.partition(";")[0].rstrip() != prefix + expanded:
        raise ValueError("Expected a shared write enable for " + prefix)
    return f"{prefix}((_ repeat {width}) {bit}))"


for role in ("ep", "rp"):
    base = Path(f"build/requester_{role}_store.smt2")
    lines = base.read_text(encoding="utf-8").splitlines()
    model = "\n".join(map(compact, lines)) + "\n"
    if model.count("(_ repeat 32768)") != 1:
        raise ValueError(f"Expected one full payload write mask in {base}")
    base.with_name(f"requester_{role}_compact.smt2").write_text(model, encoding="utf-8")
