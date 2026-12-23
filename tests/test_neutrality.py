"""Neutrality test for Smart Build's shipped files.

Smart Build is a generic build queue. Its source, docs, skill and benchmark ship no
built-in model, provider or fallback choice and no person's, client's or project's
names: those belong to the operator and the machine, never to the tool. This test
keeps it that way, modelled on Carl's neutrality test.

Not scanned, by design:
- LICENSE keeps legal attribution (the copyright holder), not shipped product behaviour.
- The neutrality test itself contains pattern examples.
"""

from __future__ import annotations

import os
import re
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# Shipped product text. scripts/ and changelog/legal files are attribution or repo
# plumbing; the leaf's shipped set is source, skill, docs, benchmark and README.
SHIPPED_DIRS = ("src", "c", "packaging", "skills", "docs", "bench")
SHIPPED_FILES = ("README.md", "PRIVACY.md")

# Concrete model ids and paid-route markers that only an operator should choose.
# A provider-adapter module, if one is ever added, may name its own provider's
# catalog but must not set defaults; list it in ADAPTERS with a comment explaining
# why its names are the provider's own catalog. There is no adapter code today.
MODEL_CHOICE = re.compile(
    r"gpt-[56][a-z0-9.-]*|deepseek[a-z0-9.-]*|opencode-go/|openrouter/|:exacto|"
    r"mimo-v[0-9][a-z0-9.-]*|glm-[0-9][a-z0-9.-]*|"
    r"claude-[a-z0-9.-]*-5-5|(haiku|sonnet|opus)[ -]?5[.-]5",
    re.IGNORECASE,
)
ADAPTERS: tuple[str, ...] = ()

# Names of the people and organisations this tool was first built for: never in the
# shipped tool. Case-insensitive so a lowercase handle cannot slip through.
PERSONAL = re.compile(
    r"Mike|Berardi|Felix|Mouseia|Liberty Design|"
    r"libertydesign|/Users/",
    re.IGNORECASE,
)

# Only this repository's canonical HTTPS URL is public product identity.
# Require a URL boundary so lookalike repositories and hosts remain forbidden.
OWN_REPO_URL = re.compile(
    r"(?<![\w./@-])https://github\.com/michael-berardi/smart-build"
    r"(?=$|[/@\s\"'<>`)#?])"
)

# The README and its guide may also show this repository's release badge and link to sibling tools of the same publisher.
README_LINK = re.compile(r"https://(?:github\.com|img\.shields\.io/github/v/release)/michael-berardi(?:/[\w-]+)?(?=[/?)])")

# Documented allowlist: {relative path: {line number: reason}}. Empty today; any
# entry added later must say why the match is acceptable (for example a product's
# technical identity such as a bundle id).
ALLOWED: dict[str, dict[int, str]] = {}


def shipped_files(include_tests: bool = False) -> list[Path]:
    """Every shipped file the neutrality scan covers, in a stable order."""
    paths: list[Path] = []
    for name in SHIPPED_FILES:
        path = ROOT / name
        if path.is_file():
            paths.append(path)
    for name in (*SHIPPED_DIRS, *(("tests",) if include_tests else ())):
        base = ROOT / name
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file():
                continue
            if path == Path(__file__) or "__pycache__" in path.parts or path.suffix == ".pyc":
                continue
            if str(path.relative_to(ROOT)) in ADAPTERS:
                continue
            paths.append(path)
    return paths



def load_private_terms(path=None):
    path = Path(path or os.environ.get("OSS_PRIVATE_TERMS", "~/.config/oss-audit/names.txt")).expanduser()
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return None
    terms = [line.strip() for line in lines if line.strip() and not line.strip().startswith("#")]
    if not terms:
        return None
    patterns = [(r"\b" if term[0].isalnum() or term[0] == "_" else "")
                + re.escape(term)
                + (r"\b" if term[-1].isalnum() or term[-1] == "_" else "")
                for term in terms]
    return re.compile("|".join(patterns), re.IGNORECASE)


class NeutralityTests(unittest.TestCase):
    def test_own_repository_url_exception_is_narrow(self):
        base = "https://github.com/michael-berardi/smart-build"
        for suffix in ("", "/releases/latest/download/install.sh", "@v1.0.0"):
            self.assertNotRegex(OWN_REPO_URL.sub("", base + suffix), PERSONAL)
        for text in (
            base + "-other", base + ".evil", base.replace("smart-build", "other"),
            base.replace("github.com", "github.com.evil"),
            "https://evil.example/" + base,
            base + " Berardi", "Michael Berardi",
        ):
            self.assertRegex(OWN_REPO_URL.sub("", text), PERSONAL)

    def test_private_terms_loader(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "terms.txt"
            path.write_text("# comment\n\nzzqx-private-term\n", encoding="utf-8")
            pattern = load_private_terms(path)
            self.assertIsNotNone(pattern)
            text = Path(directory) / "sample.txt"
            text.write_text("a ZZQX-private-term here", encoding="utf-8")
            self.assertRegex(text.read_text(encoding="utf-8"), pattern)
            text.write_text("a neutral text", encoding="utf-8")
            self.assertNotRegex(text.read_text(encoding="utf-8"), pattern)
            self.assertNotRegex("azzqx-private-termz", pattern)
            self.assertIsNone(load_private_terms(Path(directory) / "missing"))

    def _scan(self, pattern: re.Pattern[str], include_tests: bool = False) -> list[str]:
        hits: list[str] = []
        for path in shipped_files(include_tests):
            rel = path.relative_to(ROOT).as_posix()
            text = path.read_text(encoding="utf-8", errors="ignore")
            for lineno, line in enumerate(text.splitlines(), start=1):
                if lineno in ALLOWED.get(rel, {}):
                    continue
                scanned = OWN_REPO_URL.sub("", line)
                if rel in ("README.md", "docs/guide.md"):
                    scanned = README_LINK.sub("", scanned)
                for match in pattern.finditer(scanned):
                    hits.append(f"{rel}:{lineno}: {match.group(0)!r} in {line.strip()[:120]}")
        return hits

    def test_shipped_files_are_present(self) -> None:
        missing = [name for name in SHIPPED_FILES if not (ROOT / name).is_file()]
        missing += [name for name in SHIPPED_DIRS if not (ROOT / name).is_dir()]
        self.assertEqual(missing, [], "Neutrality scan cannot see shipped files: " + ", ".join(missing))

    def test_shipped_files_have_no_model_or_provider_choice(self) -> None:
        hits = self._scan(MODEL_CHOICE)
        self.assertEqual(hits, [], "Built-in model or provider choices found in shipped files:\n" + "\n".join(hits))

    def test_shipped_files_have_no_personal_names(self) -> None:
        hits = self._scan(PERSONAL, include_tests=True)
        private = load_private_terms()
        if private:
            hits += self._scan(private, include_tests=True)
        self.assertEqual(hits, [], "Personal or project names found in shipped files:\n" + "\n".join(hits))


if __name__ == "__main__":
    unittest.main()
