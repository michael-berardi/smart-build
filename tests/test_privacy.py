"""Privacy regressions: no telemetry path in the tool, private local state by default."""

from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = os.environ.get("SMART_BUILD_TEST_BIN") or str(ROOT / ".clack-out" / "smart-build")
SOURCES = sorted([*(ROOT / "src").glob("*.cl"), *(ROOT / "c").glob("*.c")])
# Any of these in the sources would add a network path. The update check runs curl instead, from updates.cl only.
NETWORK = re.compile(r"std::(http|net)\b|\b(socket|connect|getaddrinfo)\s*\(|<(sys/socket|netdb|netinet/in)\.h>|\"(curl|wget)\"")
ENDPOINTS = ("sentry", "posthog", "segment.io", "mixpanel", "google-analytics", "datadoghq")
SECRETS = ("secret-value-xyz", "abc-secret", "pw-secret")
TELEMETRY_OFF = ("DO_NOT_TRACK", "NEXT_TELEMETRY_DISABLED", "ASTRO_TELEMETRY_DISABLED", "HF_HUB_DISABLE_TELEMETRY", "HOMEBREW_NO_ANALYTICS")


class NoTelemetryTests(unittest.TestCase):
    def test_only_the_update_check_reaches_the_network_and_only_github(self) -> None:
        self.assertGreater(len(SOURCES), 5)
        for path in SOURCES:
            code = "\n".join(line.split("//", 1)[0] if '"' not in line else line for line in path.read_text(encoding="utf-8").splitlines())
            code = code.split("#[test]", 1)[0]
            with self.subTest(source=path.name):
                self.assertFalse([word for word in ENDPOINTS if word in code.lower()])
                if path.name == "updates.cl":
                    self.assertEqual(set(re.findall(r"https?://([\w.-]+)", code)), {"api.github.com", "github.com"})
                else:
                    self.assertIsNone(NETWORK.search(code))
                    self.assertNotRegex(code, r"https?://")

    def test_dependency_telemetry_is_off_by_default_without_overriding_the_caller(self) -> None:
        with tempfile.TemporaryDirectory(prefix="smart-build-privacy-") as directory:
            def seen(**extra: str) -> dict[str, str]:
                env = {"PATH": os.environ["PATH"], "HOME": directory, "SMART_BUILD_STATE_DIR": directory + "/state", "SMART_BUILD_MEMORY_FLOOR": "0", **extra}
                out = subprocess.run([BINARY, "-q", "--", "env"], cwd=directory, env=env, capture_output=True, text=True, timeout=60, check=True).stdout
                return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)

            self.assertEqual({name: seen()[name] for name in TELEMETRY_OFF}, dict.fromkeys(TELEMETRY_OFF, "1"))
            self.assertEqual(seen(DO_NOT_TRACK="0")["DO_NOT_TRACK"], "0")


class StorageTests(unittest.TestCase):
    def test_state_records_hide_secrets_and_are_private(self) -> None:
        with tempfile.TemporaryDirectory(prefix="smart-build-privacy-") as directory:
            state = Path(directory) / "state"
            env = {key: value for key, value in os.environ.items() if not key.startswith("SMART_BUILD")}
            env.update(SMART_BUILD_STATE_DIR=str(state), SMART_BUILD_MEMORY_FLOOR="0")
            command = [BINARY, "--slots", "2", "--", "true", "--token", SECRETS[0], f"API_KEY={SECRETS[1]}",
                       "--url", f"https://user:{SECRETS[2]}@example.test/x"]
            result = subprocess.run(command, cwd=directory, env=env, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            files = [path for path in state.rglob("*") if path.is_file()]
            self.assertTrue(files, "the build wrote no state")
            for path in files:
                content = path.read_bytes()
                for secret in SECRETS:
                    self.assertNotIn(secret.encode(), content, f"{path.name} contains a command secret")
                self.assertEqual(stat.S_IMODE(path.stat().st_mode) & 0o077, 0, f"{path.name} is not private")
            for folder in (state, *(path for path in state.rglob("*") if path.is_dir())):
                self.assertEqual(stat.S_IMODE(folder.stat().st_mode) & 0o077, 0, f"{folder} is not private")


if __name__ == "__main__":
    unittest.main()
