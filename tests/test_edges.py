"""Edge cases found in review: names, blocked readers, closed descriptors, odd bytes, damaged state. Real processes."""

from __future__ import annotations

import hashlib
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

from test_smart_build import COMMAND, Harness, _alive, queue


def lock_name_0x(key: str) -> str:
    """The rule of Smart Build 0.x, word for word: both versions must use one file per key."""
    digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    base = Path(key).name or "project"
    safe = "".join(c for c in base if c.isalnum() or c in "-_.").strip("-.").lower()[:32] or "project"
    return f"{safe}-{digest}.lock"


class Names(Harness):
    def test_lock_files_are_named_as_in_0x(self) -> None:
        labels = ["café", "Ünïcode-Ärger", "a" * 31 + "-bbb", "a" * 31 + ".bbb", "-.dots.-", "漢字 かな", "ΟΔΟΣ", "İstanbul", "Жук" * 15, "!!!", "x_Y.z",
                  "a/b/.", "a/.", "a/b/./", "a/b//", "/.", "/./", ".", "..", "a/..", "a/./b", "./", "//x//.//", "a/. ", "a/b/.c"]
        for label in labels:
            self.assertEqual(self.run_cli("-q", f"--project={label}", "--", "true").returncode, 0, label)
        made = {p.name for p in (self.state / "projects").iterdir()}
        for label in labels:
            self.assertIn(lock_name_0x(f"label:{label}"), made)

    def test_state_directory_has_one_spelling(self) -> None:
        nested = " ".join([*COMMAND, "--no-wait", "--", "echo", "nested"])
        for spelling in (f"{self.state}/", f"{self.tmp}//./state", f"{self.state}/."):
            env = self.env(SMART_BUILD_STATE_DIR=spelling)
            done = subprocess.run([*COMMAND, "--", "sh", "-c", f'echo "$SMART_BUILD_STATE_DIR_RESOLVED"; SMART_BUILD_STATE_DIR="{self.state}" {nested}'],
                                  cwd=self.work, env=env, capture_output=True, text=True, timeout=60)
            self.assertEqual((done.returncode, done.stdout.split()), (0, [str(self.state), "nested"]), done.stderr)

    def test_a_tilde_in_xdg_state_home_is_the_home_folder(self) -> None:
        env = self.env(HOME=str(self.tmp), XDG_STATE_HOME="~/states/.")
        del env["SMART_BUILD_STATE_DIR"]
        done = subprocess.run([*COMMAND, "-q", "--", "sh", "-c", 'echo "$SMART_BUILD_STATE_DIR_RESOLVED"'], cwd=self.work, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual((done.returncode, done.stdout), (0, f"{self.tmp}/states/smart-build\n"), done.stderr)
        self.assertEqual(list(self.work.iterdir()), [])

    def test_bytes_that_are_not_utf8_do_not_hide_a_build(self) -> None:
        command, release = self.gate()
        odd = subprocess.Popen([os.fsencode(c) for c in [*COMMAND, "-q", "--", *command]] + [b"bad\xffarg"], cwd=self.work, env=self.env())
        self.procs.append(odd)
        self.wait_for(lambda: [t for t in self.tickets() if t.state == queue.STATE_RUNNING], what="the build to run")
        builds = json.loads(self.run_cli("status", "--json").stdout)["builds"]
        self.assertEqual(builds[0]["command"][-1], "bad\ufffdarg")
        release.touch()
        self.assertEqual(odd.wait(60), 0)


class Output(Harness):
    WRITER = "import sys,time; sys.stdout.write('A'*500000); sys.stdout.flush(); time.sleep(float(sys.argv[1]))"

    def stuck(self, *args: str) -> subprocess.Popen:
        """A shared build whose reader never reads."""
        return self.start("--coalesce", "--grace", "0.5s", *args, "--", sys.executable, "-c", self.WRITER, "30")

    def test_a_reader_that_stopped_does_not_hold_up_the_time_limit(self) -> None:
        began = time.monotonic()
        proc = self.stuck("--timeout", "1s")
        self.assertEqual(proc.wait(20), 124)
        self.assertLess(time.monotonic() - began, 15)
        self.assertIn("timed out after 1s", proc.stderr.read())

    def test_a_reader_that_stopped_does_not_hold_up_a_signal(self) -> None:
        proc = self.stuck("-q")
        self.wait_for(lambda: [t for t in self.tickets() if t.state == queue.STATE_RUNNING], what="the build to run")
        time.sleep(0.5)
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(20), -signal.SIGTERM)
        self.assertEqual(self.tickets(), [])

    def ended_unread(self, *args: str) -> subprocess.Popen:
        """A shared build whose command has ended while its reader still has not read a byte."""
        proc = self.start("--coalesce", "-q", *args, "--", sys.executable, "-c", self.WRITER.replace("500000", "80000"), "0")
        self.wait_for(lambda: '"finished"' in (self.state / "events.jsonl").read_text() if (self.state / "events.jsonl").exists() else False, what="the command to end")
        return proc

    def test_a_reader_that_stopped_does_not_keep_the_turn(self) -> None:
        proc = self.ended_unread()
        self.wait_for(lambda: not self.tickets(), timeout=5, what="the lease to be released")
        done = self.run_cli("--slots", "1", "--max-wait", "2s", "-q", "--", "echo", "next")
        self.assertEqual((done.returncode, done.stdout), (0, "next\n"), done.stderr)
        self.assertIsNone(proc.poll())
        self.assertEqual((len(proc.communicate(timeout=30)[0]), proc.returncode), (80000, 0))

    def test_the_time_limit_also_ends_the_wait_for_a_reader(self) -> None:
        began = time.monotonic()
        proc = self.ended_unread("--timeout", "2s")
        self.assertEqual(proc.wait(20), 124)
        self.assertLess(time.monotonic() - began, 10)
        self.assertIn("timed out after 2s waiting for the output to be read; the command ended with exit status 0", proc.stderr.read())

    def test_a_signal_ends_the_wait_for_a_reader_at_once(self) -> None:
        proc = self.ended_unread()
        time.sleep(0.2)
        began = time.monotonic()
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(20), -signal.SIGTERM)
        self.assertLess(time.monotonic() - began, 2)

    def test_a_signal_after_the_command_ended_stops_what_it_left_running(self) -> None:
        pid = self.tmp / "pid"
        proc = self.start("--coalesce", "--grace", "0.5s", "-q", "--", "sh", "-c", f'sleep 60 & echo $! > "{pid}"; echo ready')
        self.assertEqual(proc.stdout.readline(), "ready\n")
        time.sleep(0.5)  # the command itself has ended; the sleep holds its output open
        left = int(pid.read_text())
        os.kill(left, 0)
        began = time.monotonic()
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(20), -signal.SIGTERM)
        self.assertLess(time.monotonic() - began, 3)
        self.wait_for(lambda: not _alive(left), timeout=3, what="the process left behind to end")

    def test_a_slow_reader_gets_everything(self) -> None:
        proc = self.start("--coalesce", "-q", "--", sys.executable, "-c", self.WRITER, "0")
        time.sleep(6)  # longer than the time allowed for pipes that something else holds open
        out, _ = proc.communicate(timeout=30)
        self.assertEqual((proc.returncode, len(out)), (0, 500000))

    def test_a_follower_with_a_slow_reader_gets_everything(self) -> None:
        shared = self.project("shared")
        _, release = self.gate()
        blocker = self.start("--slots", "1", "-q", "--", "sh", "-c", f'while [ ! -e "{release}" ]; do sleep 0.05; done')
        self.wait_for(lambda: [t for t in self.tickets() if t.state == queue.STATE_RUNNING], what="the blocker")
        args = ("--coalesce", "-q", "--slots", "1", "--", sys.executable, "-c", self.WRITER, "0")
        leader = self.start(*args, cwd=shared)
        self.wait_for(lambda: len(self.tickets()) == 2, what="the leader")
        follower = self.start(*args, cwd=shared)
        self.wait_for(lambda: [t for t in self.tickets() if t.state == queue.STATE_FOLLOWING], what="the follower")
        release.touch()
        self.assertEqual(len(leader.communicate(timeout=60)[0]), 500000)
        time.sleep(1)
        self.assertEqual(len(follower.communicate(timeout=60)[0]), 500000)
        self.assertEqual((blocker.wait(60), leader.returncode, follower.returncode), (0, 0, 0))

    def test_closed_descriptors_never_become_lock_files(self) -> None:
        line = " ".join([*COMMAND, "--coalesce", "--", "sh", "-c", "'echo out-line; echo err-line >&2; cat; exit 3'"])
        done = subprocess.run(["sh", "-c", f"{line} <&- >&- 2>&-; exit $?"], cwd=self.work, env=self.env(), timeout=60)
        self.assertEqual(done.returncode, 3)
        locks = [*self.state.glob("projects/*.lock"), *self.state.glob("slots/*.lock")]
        self.assertTrue(locks)
        self.assertEqual([p.read_bytes() for p in locks if p.stat().st_size], [])


class State(Harness):
    def test_an_unusable_slot_file_is_named_at_once(self) -> None:
        self.run_cli("-q", "--", "true")
        slot = self.state / "slots" / "slot-000.lock"
        slot.unlink(missing_ok=True)
        slot.symlink_to(self.tmp / "elsewhere")
        for slots in ("1", "2"):
            done = self.run_cli("--slots", slots, "--max-wait", "5s", "--", "true", timeout=4)
            self.assertEqual(done.returncode, 2, done.stderr)
            self.assertIn("lock file unusable", done.stderr)
            self.assertIn("slot-000.lock", done.stderr)
        self.assertEqual(self.tickets(), [])

    def test_a_lost_counter_and_a_foreign_ticket(self) -> None:
        self.run_cli("-q", "--", "true")
        (self.state / "sequence").unlink()
        fd = queue.try_lock(self.state / "tickets" / "abc.lock")
        (self.state / "tickets" / "abc.json").write_text(json.dumps({"id": "abc", "state": "queued"}))
        try:
            self.assertEqual(self.run_cli("-q", "--dry-run", "--", "true").returncode, 0)
        finally:
            os.close(fd)

    def test_statistics_survive_absurd_numbers(self) -> None:
        self.run_cli("-q", "--", "true")
        with (self.state / "events.jsonl").open("a") as log:
            log.write('{"time": 1e400, "event": "finished", "project": "p", "exit": 0, "duration": 1e100, "waited": 1e100}\n')
            log.write('{"time": 9e9, "event": "finished", "project": "bad\\udcff", "exit": 1, "duration": 1e308, "waited": 1e308}\n')
        done = self.run_cli("stats", "--json")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertGreaterEqual(json.loads(done.stdout)["builds"], 2)
        self.assertEqual(self.run_cli("stats").returncode, 0)

    def test_an_empty_home_is_an_error_not_a_crash(self) -> None:
        done = self.run_cli("--", "true", HOME="", SMART_BUILD_STATE_DIR="~")
        self.assertIn(done.returncode, (0, 2), done.stderr)

    def test_every_secret_is_masked(self) -> None:
        script = "echo https://pub.example/a && curl https://user:SECRET1@priv.example/b ftp://u:SECRET2@h/ http://a:b/c@d"
        self.run_cli("--dry-run", "-q", "--", "sh", "-c", script, "--auth", "--password=SECRET3", "--token", "SECRET4", "x")
        written = "".join(p.read_text() for p in self.state.rglob("*") if p.is_file())
        self.assertNotIn("SECRET", written)
        self.assertIn("https://user:***@priv.example/b ftp://u:***@h/ http://a:b/c@d --auth --password=*** --token *** x", written)


class CommandLine(Harness):
    def test_help_of_each_command(self) -> None:
        for command, option in (("status", "--json"), ("stats", "--since"), ("update", "--rollback")):
            done = self.run_cli(command, "--help")
            self.assertEqual((done.returncode, done.stderr), (0, ""))
            self.assertIn(f"usage: smart-build {command}", done.stdout)
            self.assertIn(option, done.stdout)

    def test_short_options_together_and_help_with_a_value(self) -> None:
        self.assertIn("usage: smart-build", self.run_cli("-qh").stdout)
        self.assertEqual(self.run_cli("-qq", "--", "true").stderr, "")
        done = self.run_cli("--help=1")
        self.assertEqual(done.returncode, 2)
        self.assertIn("ignored explicit argument", done.stderr)
