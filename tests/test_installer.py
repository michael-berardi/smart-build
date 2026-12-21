"""scripts/install.sh interrupted before every one of its lines: it finishes or puts back what was there, and leaves nothing."""

from __future__ import annotations

import hashlib
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = os.environ.get("SMART_BUILD_TEST_BIN") or str(ROOT / ".clack-out" / "smart-build")
SCRIPT = (ROOT / "scripts" / "install.sh").read_text().splitlines(keepends=True)


def fake(path: Path, version: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"#!/bin/sh\necho 'smart-build {version}'\n")
    path.chmod(0o755)


class Machine:
    """A home folder with one kind of earlier install in it."""

    def __init__(self, tmp: Path, before: str) -> None:
        self.home, self.bin, self.scratch = tmp / "it's home" / "tool", tmp / "bin", tmp / "tmp"
        for folder in (self.home, self.bin, self.scratch):
            folder.mkdir(parents=True)
        program, launcher = self.home / "bin" / "smart-build", self.bin / "smart-build"
        self.before = {"none": None, "0.x": "0.4.0", "0.x after a rollback": "0.4.0", "1.x": "1.0.0"}[before]
        if before.startswith("0.x"):
            fake(self.home / "venv" / "bin" / "smart-build", "0.4.0")
            (self.home / "venv" / "pyvenv.cfg").write_text("home = /usr\n")
            launcher.write_text(f'#!/bin/sh\n# smart-build-installer-shim\nexec "{self.home}/venv/bin/smart-build" "$@"\n')
        if before == "0.x after a rollback":
            program.parent.mkdir()
            program.symlink_to("../venv/bin/smart-build")
        if before == "1.x":
            fake(program, "1.0.0")
            launcher.write_text(f'#!/bin/sh\n# smart-build-installer-shim\nexec "{program}" "$@"\n')
        if self.before:
            launcher.chmod(0o755)
        self.program, self.launcher = program, launcher

    def version(self, path: Path) -> str | None:
        if not (path.exists() or path.is_symlink()):
            return None
        done = subprocess.run([str(path), "--version"], capture_output=True, text=True, env={**os.environ, "SMART_BUILD_NO_UPDATE_CHECK": "1"})
        return done.stdout.split()[-1] if done.returncode == 0 and done.stdout else f"broken: {done.stderr}"

    def debris(self) -> list[str]:
        known = {"smart-build", "smart-build.previous"}
        return [p.name for p in [*(self.home / "bin").glob("*"), *self.bin.iterdir()] if p.name not in known] \
            + [p.name for p in self.home.iterdir() if p.name not in {"bin", "venv", "venv.previous"}] + [p.name for p in self.scratch.iterdir()]


class Interrupted(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="smart-build-installer-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        release = self.tmp / "release"
        release.mkdir()
        arm = platform.machine() in ("arm64", "aarch64")
        kind = "macos-universal" if platform.system() == "Darwin" else "linux-arm64" if arm else "linux-x86_64"
        self.new = subprocess.run([BINARY, "--version"], capture_output=True, text=True).stdout.split()[1]
        asset = release / f"smart-build-{self.new}-{kind}.tar.gz"
        fake(self.tmp / "smart-build", self.new)
        with tarfile.open(asset, "w:gz") as tar:
            tar.add(self.tmp / "smart-build", "smart-build")
        (release / "SHA256SUMS").write_text(f"{hashlib.sha256(asset.read_bytes()).hexdigest()}  {asset.name}\n")
        self.base = release.as_uri()

    def install(self, before: str, script: list[str], name: str) -> tuple[Machine, subprocess.CompletedProcess]:
        folder = self.tmp / name
        folder.mkdir()
        machine = Machine(folder, before)
        path = folder / "install.sh"
        path.write_text("".join(script))
        env = {**os.environ, "HOME": str(folder), "SMART_BUILD_HOME": str(machine.home), "SMART_BUILD_BIN_DIR": str(machine.bin),
               "SMART_BUILD_RELEASE_BASE": self.base, "TMPDIR": str(machine.scratch)}
        env.pop("SMART_BUILD_VERSION", None)
        return machine, subprocess.run(["sh", str(path)], env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)

    def points(self) -> list[int]:
        """The lines of main() from the first download on before which a command can stand."""
        first = next(i for i, line in enumerate(SCRIPT) if "Downloading Smart Build" in line)
        last = max(i for i, line in enumerate(SCRIPT) if line == "}\n")
        found = []
        for i in range(first, last + 1):
            if SCRIPT[i].strip() and not SCRIPT[i].strip().startswith("#") and \
                    subprocess.run(["sh", "-n"], input="".join([*SCRIPT[:i], ":\n", *SCRIPT[i:]]), capture_output=True, text=True).returncode == 0:
                found.append(i)
        self.assertGreater(len(found), 40)
        return found

    def test_a_plain_run_from_every_state(self) -> None:
        for n, before in enumerate(("none", "0.x", "0.x after a rollback", "1.x")):
            machine, done = self.install(before, SCRIPT, f"plain-{n}")
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual((machine.version(machine.launcher), machine.version(machine.program), machine.debris()), (self.new, self.new, []), before)
            kept = machine.home / "venv.previous" / "bin" / "smart-build" if before.startswith("0.x") else machine.home / "bin" / "smart-build.previous"
            self.assertEqual(machine.version(kept), machine.before, before)

    def test_stopped_before_any_line(self) -> None:
        def stopped(job: tuple[int, str, str]) -> str:
            line, before, how = job
            machine, done = self.install(before, [*SCRIPT[:line], how + "\n", *SCRIPT[line:]], f"{line}-{before}-{how[:4].strip()}")
            seen = (machine.version(machine.launcher), machine.version(machine.program), machine.debris())
            shutil.rmtree(self.tmp / f"{line}-{before}-{how[:4].strip()}")
            old_program = None if before in ("none", "0.x") else machine.before
            good = [(self.new, self.new, [])] + ([(machine.before, old_program, [])] if done.returncode else [])  # 0: never got there
            return "" if seen in good else f"{before}, {how!r} before line {line + 1} {SCRIPT[line].strip()[:60]!r}: exit {done.returncode}, {seen}, {done.stderr[-200:]}"

        jobs = [(line, before, how) for line in self.points() for before in ("none", "0.x", "0.x after a rollback", "1.x") for how in ("kill -TERM $$", "false")]
        with ThreadPoolExecutor(8) as pool:
            wrong = [w for w in pool.map(stopped, jobs) if w]
        self.assertFalse(wrong, f"{len(wrong)} of {len(jobs)}:\n" + "\n".join(wrong[:20]))
