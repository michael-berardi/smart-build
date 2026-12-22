"""Edge cases found in review: names, blocked readers, closed descriptors, odd bytes, damaged state. Real processes."""

from __future__ import annotations

import hashlib
import json
import os
import signal
import subprocess
import sys
import threading
import time
import unittest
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

    def test_a_command_goes_on_while_its_reader_is_behind(self) -> None:
        """Up to 1 MiB of each stream waits for the reader, so the command's own writes are not held up."""
        done = self.tmp / "done"
        writes = "import os; [os.write(fd, bytes([97 + i]) * 65536) for i in range(10) for fd in (1, 2)]"
        script = f'"{sys.executable}" -c "{writes}" && echo yes > "{done}"; sleep 3'
        proc = subprocess.Popen([*COMMAND, "-q", "--coalesce", "--", "sh", "-c", script], cwd=self.work, env=self.env(),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(proc.kill)
        end = time.monotonic() + 2.5
        while not done.exists() and time.monotonic() < end:
            time.sleep(0.02)
        self.assertTrue(done.exists(), "the command waited for the reader")
        out, err = proc.communicate(timeout=30)
        whole = b"".join(bytes([97 + i]) * 65536 for i in range(10))
        self.assertEqual((out == whole, err == whole, proc.returncode), (True, True, 0))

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

    def full_pipe(self) -> tuple[int, int]:
        """The two ends of a pipe that takes no more, in blocking mode: a reader that has stopped."""
        reads, writes = os.pipe()
        os.set_blocking(writes, False)
        try:
            while True:
                os.write(writes, b"x" * 4096)
        except BlockingIOError:
            os.set_blocking(writes, True)
        self.addCleanup(lambda: [os.close(fd) for fd in (reads, writes)])
        return reads, writes

    def test_own_messages_wait_for_nobody(self) -> None:
        _, err = self.full_pipe()
        began = time.monotonic()
        proc = subprocess.Popen([*COMMAND, "-q", "--coalesce", "--timeout", "0.25", "--", "sh", "-c", "echo END >&2; exit 23"], cwd=self.work, env=self.env(), stdout=subprocess.DEVNULL, stderr=err)
        self.procs.append(proc)
        self.assertEqual(proc.wait(20), 124)
        self.assertLess(time.monotonic() - began, 10)

    @unittest.skipIf(os.geteuid() == 0, "root may write everywhere")
    def test_an_error_before_the_start_does_not_keep_the_turn(self) -> None:
        self.run_cli("-q", "--", "true")
        (self.state / "runs").chmod(0o500)
        _, err = self.full_pipe()
        proc = subprocess.Popen([*COMMAND, "-q", "--coalesce", "--", "true"], cwd=self.work, env=self.env(), stdout=subprocess.DEVNULL, stderr=err)
        self.procs.append(proc)
        self.assertEqual(proc.wait(10), 126)
        self.assertEqual(self.run_cli("-q", "--no-wait", "--", "true").returncode, 0)

    def shared_pair(self, script: str, *follower: str, limit: tuple[str, ...] = ()) -> tuple[subprocess.Popen, subprocess.Popen]:
        """A build and one that shares it, both started as soon as the blocker before them ends."""
        shared = self.project("shared")
        _, release = self.gate()
        self.start("--slots", "1", "-q", "--", "sh", "-c", f'while [ ! -e "{release}" ]; do sleep 0.05; done', cwd=self.project("blocker"))
        self.wait_for(lambda: [t for t in self.tickets() if t.state == queue.STATE_RUNNING], what="the blocker")
        args = ("--coalesce", "-q", "--slots", "1")
        leader = subprocess.Popen([*limit, *COMMAND, *args, "--", "sh", "-c", script], cwd=shared, env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.procs.append(leader)
        self.wait_for(lambda: len(self.tickets()) == 2, what="the leader")
        second = self.start(*args, *follower, "--", "sh", "-c", script, cwd=shared)
        self.wait_for(lambda: [t for t in self.tickets() if t.state == queue.STATE_FOLLOWING], what="the follower")
        release.touch()
        return leader, second

    def test_a_follower_that_keeps_reading_still_has_a_time_limit(self) -> None:
        leader, follower = self.shared_pair("head -c 4000000 /dev/zero; exit 23", "--timeout", "0.3")
        reading = threading.Thread(target=leader.communicate)
        reading.start()
        while follower.stdout.buffer.raw.read(4096):  # some 0.8 MB/s: five seconds for all of it
            time.sleep(0.005)
        reading.join()
        self.assertEqual((leader.returncode, follower.wait(20)), (23, 124))

    def test_a_time_limit_ends_the_wait_for_what_the_command_left_running(self) -> None:
        began = time.monotonic()
        proc = self.start("-q", "--coalesce", "--timeout", "1", "--", "sh", "-c", "sleep 8 & echo out; exit 23")
        self.assertEqual((proc.stdout.readline(), proc.wait(20)), ("out\n", 23))
        self.assertLess(time.monotonic() - began, 6)
        self.assertIn("not waiting for output of what the command left running", proc.stderr.read())

    def test_late_output_of_what_the_command_left_running_reaches_both(self) -> None:
        both = self.shared_pair("(sleep 6; echo end >&2) & echo started; exit 23")
        self.assertEqual([(p.communicate(timeout=60), p.returncode) for p in both], [(("started\n", "end\n"), 23)] * 2)

    # Files of this program and its children end at 24 KiB, as on a full disk.
    LIMITED = (sys.executable, "-c", "import os,resource,signal,sys; signal.signal(signal.SIGXFSZ, signal.SIG_IGN); resource.setrlimit(resource.RLIMIT_FSIZE, (24576, 24576)); os.execv(sys.argv[1], sys.argv[1:])")

    def test_nothing_is_lost_when_the_shared_output_cannot_be_written(self) -> None:
        script = "import os; os.write(1, b'A' * 49152); os.write(1, b'B' * 32768)"
        for pause in (0, 1):
            proc = subprocess.Popen([*self.LIMITED, *COMMAND, "-q", "--coalesce", "--", sys.executable, "-c", script], cwd=self.work, env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.procs.append(proc)
            time.sleep(pause)
            out, err = proc.communicate(timeout=30)
            self.assertEqual((proc.returncode, out), (0, "A" * 49152 + "B" * 32768))
            self.assertIn("cannot write the shared output", err)
            self.assertEqual(list((self.state / "runs").glob("*.result")), [])

    def test_who_shares_a_build_without_a_result_says_so(self) -> None:
        both = self.shared_pair("head -c 49152 /dev/zero; sleep 1", limit=self.LIMITED)
        (out, err), (again, said) = [p.communicate(timeout=60) for p in both]
        self.assertEqual((len(out), both[0].returncode, both[1].returncode), (49152, 0, 0))
        self.assertIn("cannot write the shared output", err)
        self.assertEqual(len(again), 24576 + 49152)
        self.assertIn("the output so far is incomplete, and starts again from here", said)

    def paused_follower(self, *options: str) -> tuple[str, str, int]:
        """What a follower says whose shared build was stopped while nobody read its full stderr, once somebody does."""
        once = self.tmp / "once"
        script = f'echo START; [ -e "{once}" ] || {{ touch "{once}"; head -c 131072 /dev/zero >&2; sleep 20; }}; echo OK'
        leader, follower = self.shared_pair(script, *options)
        self.assertEqual((leader.stdout.readline(), follower.stdout.readline()), ("START\n",) * 2)
        time.sleep(0.5)
        leader.terminate()
        leader.communicate(timeout=30)
        time.sleep(3)
        return (*follower.communicate(timeout=30), follower.returncode)

    def test_a_paused_reader_still_learns_that_the_output_starts_again(self) -> None:
        out, err, code = self.paused_follower()
        self.assertEqual((out, code), ("START\nOK\n", 0))
        self.assertIn("starts again from here", err)

    def test_a_paused_reader_does_not_suspend_the_time_limit(self) -> None:
        out, _, code = self.paused_follower("--timeout", "2")
        self.assertEqual((out, code), ("", 124))

    def test_shared_output_in_use_is_never_removed(self) -> None:
        count = self.tmp / "count"
        leader, follower = self.shared_pair(f'echo x >> "{count}"; echo begin; sleep 2; echo finish; echo error >&2; exit 23')
        self.assertEqual(leader.stdout.readline(), "begin\n")
        for path in (self.state / "runs").iterdir():
            os.utime(path, (time.time() - 3700,) * 2)
        self.assertEqual(self.run_cli("-q", "--no-wait", "--slots", "9", "--", "true", cwd=self.project("other")).returncode, 0)
        self.assertEqual((leader.communicate(timeout=30), follower.communicate(timeout=30)), (("finish\n", "error\n"), ("begin\nfinish\n", "error\n")))
        self.assertEqual((leader.returncode, follower.returncode, count.read_text()), (23, 23, "x\n"))
        kept = list((self.state / "runs").iterdir())
        for path in kept:
            os.utime(path, (time.time() - 3700,) * 2)
        self.run_cli("-q", "--", "true", cwd=self.project("other"))
        self.assertEqual((len(kept), [p for p in kept if p.exists()]), (3, []))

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

    def test_a_held_counter_does_not_hold_up_a_signal(self) -> None:
        self.run_cli("-q", "--", "true")
        fd = queue.try_lock(self.state / "sequence")
        try:
            proc = self.start("-q", "--", "true")
            time.sleep(0.5)
            proc.send_signal(signal.SIGTERM)
            self.assertEqual(proc.wait(10), -signal.SIGTERM)
        finally:
            os.close(fd)

    def test_a_damaged_counter_lets_nobody_pass_a_waiter(self) -> None:
        self.run_cli("-q", "--", "true")
        (self.state / "sequence").write_text("100\n")
        command, release = self.gate()
        holder = self.start("-q", "--", *command)
        self.wait_for(lambda: self.tickets(), what="the holder")
        waiters = []
        for text in (b"1 damaged", b"1\0damaged", b"1\n", b"", b"-5", b"9" * 40, b"9" * 18):
            (self.state / "sequence").write_bytes(text)
            waiters.append(self.start("-q", "--", "true"))
            self.wait_for(lambda: len(self.tickets()) == 1 + len(waiters), what="the waiter")
        self.assertEqual([int(t.id[:20]) for t in self.tickets()], list(range(101, 109)))
        release.touch()
        self.assertEqual([p.wait(30) for p in (holder, *waiters)], [0] * 8)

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
        script = "echo https://pub.example/a && curl https://user:SECRET1@priv.example/b ftp://u:SECRET2@h/ http://a:b/c@d http://:SECRET5@h http://u:SECRET6@SECRET7@h"
        self.run_cli("--dry-run", "-q", "--", "sh", "-c", script, "--auth", "--password=SECRET3", "--token", "SECRET4", "x")
        written = "".join(p.read_text() for p in self.state.rglob("*") if p.is_file())
        self.assertNotIn("SECRET", written)
        self.assertIn("https://user:***@priv.example/b ftp://u:***@h/ http://a:b/c@d http://:***@h http://u:***@h --auth --password=*** --token *** x", written)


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

    def test_no_wait_wins_wherever_it_stands(self) -> None:
        command, release = self.gate()
        holder = self.start("-q", "--", *command)
        self.wait_for(lambda: self.tickets(), what="the holder")
        for args in (("--no-wait", "--max-wait", "30s"), ("--max-wait", "30s", "--no-wait")):
            self.assertEqual(self.run_cli("-q", *args, "--", "true", timeout=20).returncode, 75)
        release.touch()
        self.assertEqual(holder.wait(30), 0)

    def test_values_and_short_names_that_0x_took(self) -> None:
        for args in (("--project", "-14", "--", "true"), ("--slots", "+2", "--", "true"), ("--weight=+1", "--", "true"), ("status", "--js"), ("stats", "--sin", "5"), ("stats", "--since=5", "--j"),
                     ("--slots", "0_2", "--", "true"), ("--slots", "0000000000000000001", "--", "true"), ("--project", "-some name", "--", "true"), ("update", "--au", "status"), ("update", "--au=off")):
            done = self.run_cli(*args)
            self.assertEqual(done.returncode, 0, f"{args}: {done.stderr}")
        for args in (("--slots", "-2", "--", "true"), ("--project", "-x", "--", "true"), ("status", "--since", "5"), ("status", "--json=1"), ("stats", "--"), ("update", "--chec"), ("update", "--no"), ("--slots", "1__2", "--", "true"), ("--slots", "_1", "--", "true")):
            self.assertEqual(self.run_cli(*args).returncode, 2, args)

    def test_text_without_an_interpreter_line_is_not_run(self) -> None:
        script = self.work / "text"
        script.write_text("echo ran\n")
        script.chmod(0o755)
        for args in ((), ("--coalesce",)):
            for name in ("./text", "text"):
                done = self.run_cli("-q", *args, "--", name, PATH=f"{self.work}:{os.environ['PATH']}")
                self.assertEqual((done.returncode, done.stdout), (126, ""))
                self.assertIn("cannot run", done.stderr)
        self.assertEqual(self.run_cli("-q", "--", "no-such-program").returncode, 127)
