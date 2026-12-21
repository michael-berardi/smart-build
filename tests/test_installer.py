"""scripts/install.sh interrupted before every one of its lines: it finishes or puts back what was there, and leaves nothing."""

from __future__ import annotations

import hashlib
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import time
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

    def install(self, before: str, script: list[str], name: str, prepare=lambda machine: None, shell: str = "sh", tail: str = "", tools: str = "") -> tuple[Machine, subprocess.CompletedProcess]:
        folder = self.tmp / name
        folder.mkdir()
        machine = Machine(folder, before)
        prepare(machine)
        path = folder / "install.sh"
        path.write_text("".join(script))
        env = {**os.environ, "HOME": str(folder), "SMART_BUILD_HOME": str(machine.home), "SMART_BUILD_BIN_DIR": str(machine.bin),
               "SMART_BUILD_RELEASE_BASE": self.base, "TMPDIR": str(machine.scratch)}
        env.pop("SMART_BUILD_VERSION", None)
        if tools:
            env["PATH"] = f"{tools}:{env['PATH']}"
        command = ["bash", "-c", f'{shell} "$0" {tail}; exit ${{PIPESTATUS[0]}}', str(path)] if tail else [shell, str(path)]
        return machine, subprocess.run(command, env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)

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
            good = [(machine.before, old_program, [])] if done.returncode else [(self.new, self.new, [])]  # the status tells which
            return "" if seen in good else f"{before}, {how!r} before line {line + 1} {SCRIPT[line].strip()[:60]!r}: exit {done.returncode}, {seen}, {done.stderr[-200:]}"

        jobs = [(line, before, how) for line in self.points() for before in ("none", "0.x", "0.x after a rollback", "1.x") for how in ("kill -TERM $$", "false")]
        with ThreadPoolExecutor(8) as pool:
            wrong = [w for w in pool.map(stopped, jobs) if w]
        self.assertFalse(wrong, f"{len(wrong)} of {len(jobs)}:\n" + "\n".join(wrong[:20]))

    def test_a_reader_that_leaves_early_changes_nothing(self) -> None:
        for shell in filter(shutil.which, ("sh", "dash", "bash")):
            machine, done = self.install("0.x", SCRIPT, f"early-{shell}", shell=shell, tail="| head -n 1")
            self.assertEqual((done.returncode, machine.version(machine.launcher), machine.debris()), (0, self.new, []), done.stderr)
            self.assertEqual(machine.version(machine.home / "venv.previous" / "bin" / "smart-build"), "0.4.0")
            switched = next(i for i, line in enumerate(SCRIPT) if line.startswith("  # A 0.x install is a Python venv."))
            machine, done = self.install("0.x", [*SCRIPT[:switched], "  die 'stopped here'\n", *SCRIPT[switched:]], f"early-fail-{shell}", shell=shell, tail="2>&1 | head -n 1")
            self.assertEqual((done.returncode, machine.version(machine.launcher), machine.debris()), (1, "0.4.0", []))

    def test_two_at_once_leave_one_working_install(self) -> None:
        pause = next(i for i, line in enumerate(SCRIPT) if line.startswith("  # A 0.x install is a Python venv."))
        for n, before in enumerate(("none", "0.x", "1.x")):
            folder = self.tmp / f"two-{n}"
            folder.mkdir()
            machine = Machine(folder, before)
            env = {**os.environ, "HOME": str(folder), "SMART_BUILD_HOME": str(machine.home), "SMART_BUILD_BIN_DIR": str(machine.bin), "SMART_BUILD_RELEASE_BASE": self.base, "TMPDIR": str(machine.scratch)}
            (folder / "first.sh").write_text("".join([*SCRIPT[:pause], f': > "{folder}/ready"; sleep 2; kill -TERM $$\n', *SCRIPT[pause:]]))
            first = subprocess.Popen(["sh", str(folder / "first.sh")], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            while not (folder / "ready").exists():
                time.sleep(0.02)
            second = subprocess.run(["sh", str(ROOT / "scripts" / "install.sh")], env=env, capture_output=True, text=True, timeout=60)
            self.assertEqual((first.wait(30), second.returncode), (143, 0), second.stderr)
            self.assertEqual((machine.version(machine.launcher), machine.version(machine.program), machine.debris()), (self.new, self.new, []), before)

    def test_a_lock_left_by_a_killed_install_is_taken_over(self) -> None:
        gone = subprocess.Popen(["true"])
        gone.wait()
        machine, done = self.install("1.x", SCRIPT, "left", prepare=lambda m: (m.home / ".installing").symlink_to(str(gone.pid)))
        self.assertEqual((done.returncode, machine.version(machine.launcher), machine.debris()), (0, self.new, []), done.stderr)

    def test_two_that_find_a_left_lock_still_take_turns(self) -> None:
        gone = subprocess.Popen(["true"])
        gone.wait()
        found = next(i for i, line in enumerate(SCRIPT) if line.strip() == 'BREAK="$LOCK.$other"')
        locked = next(i for i, line in enumerate(SCRIPT) if line == "  lock\n") + 1
        for shell in filter(shutil.which, ("sh", "dash")):
            folder = self.tmp / f"left-two-{shell}"
            folder.mkdir()
            machine = Machine(folder, "1.x")
            (machine.home / ".installing").symlink_to(str(gone.pid))
            log = folder / "log"
            env = {**os.environ, "HOME": str(folder), "SMART_BUILD_HOME": str(machine.home), "SMART_BUILD_BIN_DIR": str(machine.bin), "SMART_BUILD_RELEASE_BASE": self.base, "TMPDIR": str(machine.scratch)}
            busy = [f'  echo in >> "{log}"; sleep 1; echo out >> "{log}"\n']
            (folder / "first.sh").write_text("".join([*SCRIPT[:found], f'      : > "{folder}/ready"; sleep 1\n', *SCRIPT[found:locked], *busy, *SCRIPT[locked:]]))
            (folder / "second.sh").write_text("".join([*SCRIPT[:locked], *busy, *SCRIPT[locked:]]))
            first = subprocess.Popen([shell, str(folder / "first.sh")], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            while not (folder / "ready").exists():
                time.sleep(0.02)
            second = subprocess.run([shell, str(folder / "second.sh")], env=env, capture_output=True, text=True, timeout=60)
            self.assertEqual((first.wait(60), second.returncode, log.read_text().split()), (0, 0, ["in", "out", "in", "out"]), second.stderr)
            self.assertEqual((machine.version(machine.launcher), machine.debris()), (self.new, []))

    def test_a_folder_where_the_program_goes_is_refused(self) -> None:
        for name in ("smart-build", "smart-build.previous"):
            folder = lambda m: m.home / "bin" / name  # noqa: B023, E731 - used within the turn of the loop
            machine, done = self.install("0.x", SCRIPT, f"folder-{name}", prepare=lambda m: folder(m).mkdir(parents=True))
            self.assertEqual((done.returncode, machine.version(machine.launcher), machine.debris(), list(folder(machine).iterdir())), (1, "0.4.0", [], []))
            self.assertIn("is a folder", done.stderr)

    @unittest.skipIf(os.geteuid() == 0, "root may write everywhere")
    def test_an_older_copy_that_cannot_be_removed(self) -> None:
        def prepare(machine: Machine) -> None:
            locked = machine.home / "venv.previous"
            fake(locked / "bin" / "smart-build", "0.3.0")
            locked.chmod(0o500)
        for shell in filter(shutil.which, ("sh", "dash")):
            machine, done = self.install("0.x", SCRIPT, f"locked-{shell}", prepare=prepare, shell=shell)
            self.assertEqual((done.returncode, machine.version(machine.launcher), machine.debris()), (0, self.new, []), done.stderr)
            self.assertEqual(machine.version(machine.home / "venv.previous" / "bin" / "smart-build"), "0.4.0")

    def test_an_earlier_version_that_cannot_be_kept_undoes_the_install(self) -> None:
        tools = self.tmp / "tools"
        fake(tools / "mv", "")
        (tools / "mv").write_text('#!/bin/sh\nfor last; do :; done\ncase "$last" in *.previous) echo "mv: denied" >&2; exit 1 ;; esac\nexec /bin/mv "$@"\n')
        for shell in filter(shutil.which, ("sh", "dash")):
            for before in ("0.x", "1.x"):
                machine, done = self.install(before, SCRIPT, f"kept-{shell}-{before}", shell=shell, tools=str(tools))
                self.assertEqual((done.returncode, machine.version(machine.launcher), machine.debris()), (1, machine.before, []), done.stderr)
                self.assertIn("cannot keep the earlier version", done.stderr)

    def test_a_command_of_a_package_manager_is_named(self) -> None:
        def prepare(machine: Machine) -> None:
            fake(self.tmp / "uv" / "smart-build", "0.4.0")
            machine.launcher.symlink_to(self.tmp / "uv" / "smart-build")
        machine, done = self.install("none", SCRIPT, "uv", prepare=prepare)
        self.assertEqual((done.returncode, machine.version(machine.launcher), machine.version(machine.program)), (0, "0.4.0", self.new), done.stderr)
        self.assertIn("run this again", done.stdout)

    def test_a_linked_bin_folder_can_still_update_and_roll_back(self) -> None:
        for before in ("0.x", "1.x"):
            def prepare(machine: Machine) -> None:
                elsewhere = machine.home.parent / "elsewhere"
                if (machine.home / "bin").exists():
                    (machine.home / "bin").rename(elsewhere)
                else:
                    elsewhere.mkdir()
                (machine.home / "bin").symlink_to(elsewhere)
                if before == "0.x":  # rollback asks the kept Python copy for its version
                    fake(machine.home / "venv" / "bin" / "python3", "0.4.0")
            machine, done = self.install(before, SCRIPT, f"linked-{before}", prepare=prepare)
            self.assertEqual(done.returncode, 0, done.stderr)
            shutil.copy(BINARY, machine.program)
            env = {**os.environ, "HOME": str(machine.home.parent), "XDG_CACHE_HOME": str(machine.home.parent / "cache"), "SMART_BUILD_HOME": str(machine.home), "SMART_BUILD_NO_UPDATE_CHECK": "1"}
            back = subprocess.run([str(machine.program), "update", "--rollback"], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual((back.returncode, machine.version(machine.launcher)), (0, machine.before), back.stderr)
