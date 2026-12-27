"""Prove all Original PIPE clock and handshake selections on each link width."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import shutil
import subprocess
import sys

# Each batch shares inputs and checks each output independently.
recipe = "; ".join(Path("formal/pipe.ys").read_text().splitlines())
checker = ["yosys-smtbmc"]
if os.name == "nt":
    tools = Path(shutil.which("yosys")).parent
    os.environ.setdefault("YOSYS_DATDIR", str(tools.parent / "share/yosys"))
    checker = [sys.executable, str(tools / "yosys-smtbmc-script.py")]


def check(lanes):
    model = f"build/pipe_x{lanes}.smt2"
    for first in range(0, 280, 28):
        options = f"-G LANES={lanes} -G FIRST={first} -G COUNT=28"
        commands = recipe.replace("--top proof_pipe", f"--top proof_pipe {options}")
        commands = commands.replace("build/pipe.smt2", model)
        with open(f"build/pipe_x{lanes}.log", "w") as log:
            subprocess.run(["yosys", "-Q", "-T", "-p", commands], stdout=log, check=True)
            for mode in ([], ["-i"]):
                subprocess.run(checker + ["-s", "bitwuzla", "--noprogress", "-t", "4"]
                               + mode + [model], stdout=log, check=True)
        print(f"PASS x{lanes} profiles {first}..{first+27}, base and induction", flush=True)


Path("build").mkdir(exist_ok=True)
with ThreadPoolExecutor(max_workers=2) as workers:
    list(workers.map(check, (1, 2, 4, 8, 16)))
