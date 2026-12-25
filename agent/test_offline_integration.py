"""Run the standalone offline checks with their own argv and process state."""

from pathlib import Path
import subprocess
import sys

import pytest


AGENT = Path(__file__).resolve().parent


@pytest.mark.parametrize("command", [
    "test_real_exec.py",
    "demo_real.py",
    "test_crash_resume.py",
    "test_skill_reuse.py",
    "bench_consistency.py --events 150 --seed 7 --restarts 2",
    "test_memd.py",
    "test_standing.py",
    "demo_memd.py --show-rejected",
])
def test_offline_driver(command):
    script, *args = command.split()
    subprocess.run([sys.executable, str(AGENT / script), *args], check=True)
