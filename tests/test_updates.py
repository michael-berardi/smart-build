"""Update checks, notices, preferences, installs and rollback of the built binary: a local release server, no network."""

import hashlib
import json
import os
import pty
import select
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BINARY = os.environ.get("SMART_BUILD_TEST_BIN") or str(Path(__file__).resolve().parents[1] / ".clack-out" / "smart-build")
NEWER = "99.9.9"
INSTALLER = b"""#!/bin/sh
printf '%s\\n' "$SMART_BUILD_VERSION" "$SMART_BUILD_RELEASE_BASE" "$SMART_BUILD_NO_UPDATE_CHECK" > "$SMART_BUILD_HOME/installed"
echo "installer ran"
exit "${FAKE_INSTALLER_EXIT:-0}"
"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        server = self.server
        server.requests.append((self.path, {k.lower(): v for k, v in self.headers.items()}))
        body, status = (json.dumps(server.record).encode(), server.status) if self.path == "/release" else (server.files.get(self.path[8:]), 200)
        if body is None:
            body, status = b"not found", 404
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


@unittest.skipUnless(BINARY, "SMART_BUILD_TEST_BIN names the built binary")
class Updates(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="smart-build-updates-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "tool"
        (self.home / "bin").mkdir(parents=True)
        self.binary = self.home / "bin" / "smart-build"
        shutil.copy2(BINARY, self.binary)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.requests, self.server.status = [], 200
        self.base = f"http://127.0.0.1:{self.server.server_port}"
        self.server.files = {"install.sh": INSTALLER, "SHA256SUMS": f"{hashlib.sha256(INSTALLER).hexdigest()}  install.sh\n".encode()}
        self.server.record = {"tag_name": f"v{NEWER}", "body": "Faster queue wakes\n\nFixed a lock race\n",
                              "assets": [{"name": n, "browser_download_url": f"{self.base}/assets/{n}"} for n in self.server.files]}
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.cache = self.tmp / "cache" / "smart-build" / "update.json"

    def env(self, **extra):
        drop = {"CI", "CLAUDECODE", "CODEX_SANDBOX", "PI_AGENT", "ANTIGRAVITY", "DSH_AGENT", "SMART_BUILD_AGENT", "SMART_BUILD_TICKET", "SMART_BUILD_NO_UPDATE_CHECK", "NO_COLOR"}
        base = {k: v for k, v in os.environ.items() if k not in drop}
        return {**base, "HOME": str(self.tmp), "TERM": "xterm", "XDG_CACHE_HOME": str(self.tmp / "cache"), "SMART_BUILD_HOME": str(self.home),
                "SMART_BUILD_STATE_DIR": str(self.tmp / "state"), "SMART_BUILD_UPDATE_API": self.base + "/release", **extra}

    def cli(self, *args, binary=None, **extra):
        return subprocess.run([str(binary or self.binary), *args], env=self.env(**extra), capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)

    def terminal(self, *args, answers="", **extra):
        pid, fd = pty.fork()
        if pid == 0:
            os.execve(str(self.binary), [str(self.binary), *args], self.env(**extra))
        out, end = b"", time.time() + 20
        if answers:
            os.write(fd, answers.encode())
        while time.time() < end:
            if select.select([fd], [], [], 0.1)[0]:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                out += chunk
        os.close(fd)
        return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), out.decode()

    def state(self):
        return json.loads(self.cache.read_text())

    def wait_for_check(self):
        end = time.time() + 10
        while time.time() < end and not (self.cache.exists() and self.state()["checkedAt"]):
            time.sleep(0.05)
        self.assertTrue(self.state()["checkedAt"], "the background check never finished")

    def test_check_is_one_anonymous_get_and_reports(self):
        result = self.cli("update", "--check")
        self.assertEqual(result.returncode, 10, result.stderr)
        self.assertIn(f"smart-build {NEWER} available", result.stdout)
        self.assertIn("Faster queue wakes", result.stdout)
        (path, headers), = self.server.requests
        self.assertEqual((path, headers["user-agent"]), ("/release", "smart-build-update-check"))
        self.assertLessEqual(set(headers), {"host", "user-agent", "accept"})
        self.assertEqual(self.cache.stat().st_mode & 0o777, 0o600)

    def test_only_newer_stable_releases_count(self):
        for change in ({"tag_name": "v0.0.1"}, {"tag_name": "v99.0.0-rc1"}, {"draft": True}, {"prerelease": True}, {"tag_name": "nightly"}):
            saved = dict(self.server.record)
            self.server.record.update(change)
            self.assertEqual(self.cli("update", "--check").returncode, 0, change)
            self.server.record = saved

    def test_failed_check_names_its_cause(self):
        self.server.status = 503
        result = self.cli("update", "--check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("503", result.stderr)
        self.assertIn("503", self.cli("update", "--auto", "status").stdout)

    def test_missing_curl_is_named(self):
        result = self.cli("update", "--check", PATH="/nonexistent")
        self.assertEqual((result.returncode, "curl is not installed" in result.stderr), (1, True), result.stderr)

    def test_verified_installer_runs_with_release_version_and_base(self):
        result = self.cli("update")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "installed").read_text().split(), [NEWER, self.base + "/assets", "1"])
        self.assertIn("installer ran", result.stdout)

    def test_tampered_or_unlisted_installer_never_runs(self):
        for sums in (b"0" * 64 + b"  install.sh\n", b"", hashlib.sha256(INSTALLER).hexdigest().encode() + b"  other.sh\n"):
            self.server.files["SHA256SUMS"] = sums
            result = self.cli("update")
            self.assertEqual(result.returncode, 2)
            self.assertIn("nothing was installed", result.stderr)
            self.assertFalse((self.home / "installed").exists())

    def test_failed_installer_is_reported(self):
        result = self.cli("update", FAKE_INSTALLER_EXIT="7")
        self.assertEqual(result.returncode, 2)
        self.assertIn("exit status 7", result.stderr)

    def test_a_stop_signal_waits_for_the_installer_to_put_things_back(self):
        script = b"""#!/bin/sh
trap 'sleep 0.3; echo back > "$SMART_BUILD_HOME/back"; exit 143' TERM
echo $$ > "$SMART_BUILD_HOME/started"
sleep 60
"""
        self.server.files.update({"install.sh": script, "SHA256SUMS": f"{hashlib.sha256(script).hexdigest()}  install.sh\n".encode()})
        scratch = self.tmp / "scratch"
        scratch.mkdir()
        proc = subprocess.Popen([str(self.binary), "update"], env=self.env(TMPDIR=str(scratch)), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(proc.kill)
        end = time.time() + 20
        while time.time() < end and not (self.home / "started").exists():
            time.sleep(0.02)
        self.assertEqual(len(list(scratch.iterdir())), 1)
        time.sleep(0.2)
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(20), -signal.SIGTERM)
        self.assertEqual(((self.home / "back").read_text(), list(scratch.iterdir())), ("back\n", []))
        self.assertRaises(ProcessLookupError, os.kill, int((self.home / "started").read_text()), 0)

    def test_a_copy_not_from_the_installer_is_never_replaced(self):
        result = self.cli("update", binary=BINARY)
        self.assertEqual(result.returncode, 2)
        self.assertIn("not installed by install.sh", result.stderr)
        self.assertFalse((self.home / "installed").exists())

    def test_rollback_restores_the_kept_copy_and_skips_this_version(self):
        kept = self.home / "bin" / "smart-build.previous"
        kept.write_text("#!/bin/sh\necho smart-build 0.4.0\n")
        kept.chmod(0o755)
        result = self.cli("update", "--rollback")
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "smart-build: restored 0.4.0"), result.stderr)
        self.assertEqual(self.cli("--version").stdout, "smart-build 0.4.0\n")
        self.assertRegex(self.state()["skipped"], r"^\d+\.\d+\.\d+$")

    def test_rollback_copy_goes_after_the_first_build(self):
        kept = self.home / "bin" / "smart-build.previous"
        kept.write_text("old")
        self.assertEqual(self.cli("--version").returncode, 0)
        self.assertTrue(kept.exists())
        self.assertEqual(self.cli("--", "true").returncode, 0)
        self.assertFalse(kept.exists())
        self.assertEqual(self.cli("update", "--rollback").returncode, 2)

    def test_preferences_persist(self):
        self.assertIn("automatic updates: off", self.cli("update", "--auto", "status").stdout)
        self.cli("update", "--auto", "on")
        self.assertIn("automatic updates: on", self.cli("update", "--auto=status").stdout)
        self.cli("update", "--checks", "off")
        self.assertIn("automatic checks: off", self.cli("update", "--auto", "status").stdout)
        self.assertEqual(self.cli("update", "--auto", "maybe").returncode, 2)

    def test_terminal_notice_once_a_day_and_never_when_skipped(self):
        code, _ = self.terminal("--version")  # starts the one background check
        self.assertEqual(code, 0)
        self.wait_for_check()
        text = self.terminal("status")[1]
        self.assertIn(f"smart-build {NEWER} available", text)
        self.assertIn("\x1b[2mturn on automatic updates", text)
        self.assertNotIn("available (you have", self.terminal("status")[1])
        self.assertEqual(len(self.server.requests), 1)
        state = self.state()
        self.cache.write_text(json.dumps({**state, "shownAt": 0}))
        self.assertEqual(self.cli("update", "--skip").returncode, 0)
        self.assertNotIn("available (you have", self.terminal("status")[1])

    def test_no_check_or_notice_in_builds_ci_agents_json_or_when_opted_out(self):
        self.terminal("--", "true")
        self.terminal("status", "--json")
        self.cli("status")
        for name in ("CI", "CLAUDECODE", "SMART_BUILD_TICKET", "SMART_BUILD_NO_UPDATE_CHECK"):
            self.assertNotIn("available (you have", self.terminal("status", **{name: "1"})[1])
        time.sleep(0.5)
        self.assertEqual(self.server.requests, [])

    def test_update_asks_and_offers_automatic_updates_once(self):
        self.assertIn("Install 99.9.9 now? [Y/n]", self.terminal("update", answers="n\n")[1])
        self.assertFalse((self.home / "installed").exists())
        self.assertIn("Install future updates automatically? [y/N]", self.terminal("update", answers="y\ny\n")[1])
        self.assertTrue((self.home / "installed").exists())
        self.assertTrue(self.state()["autoInstall"])

    def test_automatic_install_records_a_failure_and_logs_privately(self):
        self.cli("update", "--auto", "on")
        self.terminal("--version", FAKE_INSTALLER_EXIT="3")
        end = time.time() + 15
        while time.time() < end and not self.state()["autoError"]:
            time.sleep(0.1)
        self.assertIn("exit status 3", self.state()["autoError"] or "")
        log = self.cache.with_name("update.log")
        self.assertIn("installer ran", log.read_text())
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)


    def test_a_build_that_was_running_during_an_update_keeps_the_rollback_copy(self):
        previous = self.home / "bin" / "smart-build.previous"
        old = subprocess.Popen([str(self.binary), "-q", "--", "sleep", "1.5"], env=self.env())
        time.sleep(0.5)
        os.link(self.binary, previous)
        staged = self.home / "bin" / "smart-build.new"
        shutil.copy2(BINARY, staged)
        os.replace(staged, self.binary)
        self.assertEqual(old.wait(30), 0)
        self.assertTrue(previous.exists(), "the old version removed its own rollback copy")
        self.assertEqual(self.cli("-q", "--", "true").returncode, 0)
        self.assertFalse(previous.exists())

    def test_an_installer_at_an_unexpected_address_is_refused(self):
        self.server.files["x"] = INSTALLER
        for address in (f"{self.base}/assets/x", "x"):
            self.server.record["assets"][0]["browser_download_url"] = address
            done = self.cli("update")
            self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
            self.assertIn("unexpected address", done.stderr)
        self.assertFalse((self.home / "installed").exists())

if __name__ == "__main__":
    unittest.main()
