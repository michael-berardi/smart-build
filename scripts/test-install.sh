#!/bin/sh
# Installer tests for Smart Build. Serves the release assets from a local folder, then checks:
#   macOS: install into a temp HOME, re-run, rollback, odd paths, foreign launchers, corrupted and wrong downloads
#   macOS: the published 0.4.0 (Python) updates itself to this release, rolls back, and updates again
#   Linux: install on Debian (curl) and Alpine (wget only), arm64 and x86_64; on Debian also the behaviour suite
#   Windows script: install.ps1 under PowerShell 7 (Linux container) prints the WSL route and fails; it installs nothing
# Needs python3 (3.10+, for the server, the suite and 0.4.0), curl, Linack or Docker, and network access; uses shellcheck when available.
# Usage: scripts/test-install.sh [release-dir]   (default dist/release, as built by scripts/build-release.sh)
# Environment: SMART_BUILD_TEST_PORT (default 18473) for the local release server.
set -eu
cd "$(dirname "$0")/.."
ROOT=$(pwd)
RELEASE="${1:-dist/release}"
PORT="${SMART_BUILD_TEST_PORT:-18473}"
BASE_GOOD="http://127.0.0.1:$PORT/good"
BASE_BAD="http://127.0.0.1:$PORT/bad"
OLD=0.4.0

say() { printf '%s\n' "$*"; }
fail() { printf 'test-install: %s\n' "$*" >&2; exit 1; }
has() { case "$1" in *"$2"*) ;; *) fail "$3: $1" ;; esac; }

# Linux containers run in Linack microVMs when linack is installed, else in Docker. CONTAINER_ENGINE=docker|linack chooses.
ENGINE="${CONTAINER_ENGINE:-}"
if [ -z "$ENGINE" ]; then ENGINE=docker; ! command -v linack >/dev/null 2>&1 || ENGINE=linack; fi
for t in python3 curl "$ENGINE"; do command -v "$t" >/dev/null 2>&1 || fail "needs $t"; done
[ -f "$RELEASE/SHA256SUMS" ] || fail "no release in $RELEASE; build it with scripts/build-release.sh"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck scripts/*.sh || fail "shellcheck reported problems"
else
  say "shellcheck not found; skipping lint"
fi
(cd "$RELEASE" && shasum -a 256 -c SHA256SUMS >/dev/null) || fail "the release does not match its SHA256SUMS"
VERSION=$(sed -n 's/^version = "\(.*\)"$/\1/p' clack.toml)
unset SMART_BUILD_HOME SMART_BUILD_BIN_DIR SMART_BUILD_VERSION SMART_BUILD_STATE_DIR SMART_BUILD_TICKET

# The workspace lives under dist/ (gitignored): the container VM shares the checkout's path, not $TMPDIR.
mkdir -p dist
WORK=$(mktemp -d "$ROOT/dist/test-install.XXXXXX")
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$WORK/www/good" "$WORK/www/bad" "$WORK/old"
cp "$RELEASE/"* "$WORK/www/good/"
cp "$RELEASE/"* "$WORK/www/bad/"
for f in "$WORK/www/bad/"smart-build-*.tar.gz; do printf 'corrupted' >> "$f"; done
python3 - "$VERSION" "$BASE_GOOD" > "$WORK/www/release" <<'RECORD'
import json, sys
version, base = sys.argv[1:]
names = ("install.sh", "SHA256SUMS")
print(json.dumps({"tag_name": "v" + version, "body": "test", "assets": [{"name": n, "browser_download_url": f"{base}/{n}"} for n in names]}))
RECORD

if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then fail "port $PORT is already in use"; fi
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/www" >/dev/null 2>&1 &
SERVER_PID=$!
i=0
until curl -fsS -o /dev/null "$BASE_GOOD/SHA256SUMS" 2>/dev/null; do
  i=$((i + 1)); [ "$i" -lt 30 ] || fail "the local release server did not start on port $PORT"
  sleep 1
done
install_to() { # install_to <home> [VAR=value ...]: run this checkout's installer with a private HOME
  h="$1"; shift
  env HOME="$h" SMART_BUILD_RELEASE_BASE="$BASE_GOOD" "$@" /bin/sh scripts/install.sh 2>&1
}

say "== macOS: install, re-run, rollback, the kept copy goes after the first build"
H="$WORK/home"; mkdir -p "$H"
out=$(install_to "$H") || fail "install failed: $out"
SB="$H/.local/bin/smart-build"; TOOL="$H/.smart-build"
[ "$("$SB" --version)" = "smart-build $VERSION" ] || fail "the installed command does not report $VERSION"
[ "$(lipo -archs "$TOOL/bin/smart-build")" = "x86_64 arm64" ] || fail "the macOS program is not universal"
[ ! -e "$TOOL/bin/smart-build.previous" ] || fail "a first install kept a previous version"
out=$(install_to "$H") || fail "re-run failed: $out"
[ -f "$TOOL/bin/smart-build.previous" ] || fail "a re-run kept no previous version"
out=$(HOME="$H" "$SB" update --rollback 2>&1) || fail "rollback failed: $out"
has "$out" "restored $VERSION" "rollback restored the wrong version"
out=$(install_to "$H") || fail "install after a rollback failed: $out"
HOME="$H" "$SB" -q -- true || fail "a build failed"
[ ! -e "$TOOL/bin/smart-build.previous" ] || fail "the kept copy outlived the first build"
if out=$(HOME="$H" "$SB" update --rollback 2>&1); then fail "rollback succeeded with nothing kept: $out"; fi
[ "$(find "$TOOL" -type f | wc -l | tr -d ' ')" = 1 ] || fail "the tool folder holds more than the program: $(find "$TOOL" -type f)"

say "== macOS: a path with spaces, | & and backslash; our launcher is rewritten, a foreign one is left alone"
W="$WORK/home-weird"; mkdir -p "$W"; WEIRD="$W/a b|c&d\\e"
out=$(install_to "$W" SMART_BUILD_HOME="$WEIRD/tool" SMART_BUILD_BIN_DIR="$WEIRD/bin") || fail "install under an odd path failed: $out"
[ "$("$WEIRD/bin/smart-build" --version)" = "smart-build $VERSION" ] || fail "the launcher is broken under an odd path"
grep -qF "# smart-build-installer-shim" "$WEIRD/bin/smart-build" || fail "the launcher carries no marker"
printf '#!/bin/sh\nexec "%s/venv/bin/smart-build" "$@"\n' "$(cd "$WEIRD/tool" && pwd -P)" > "$WEIRD/bin/smart-build"  # as 0.3.0 wrote it
out=$(install_to "$W" SMART_BUILD_HOME="$WEIRD/tool" SMART_BUILD_BIN_DIR="$WEIRD/bin") || fail "install over a 0.3.0 launcher failed: $out"
grep -qF "# smart-build-installer-shim" "$WEIRD/bin/smart-build" || fail "a 0.3.0 launcher was not adopted"
printf '#!/bin/sh\necho mine\n' > "$WEIRD/bin/smart-build"
out=$(install_to "$W" SMART_BUILD_HOME="$WEIRD/tool" SMART_BUILD_BIN_DIR="$WEIRD/bin") || fail "a foreign launcher made the install fail: $out"
has "$out" "alone: it was not written by this installer" "no notice for a foreign launcher"
[ "$("$WEIRD/bin/smart-build")" = "mine" ] || fail "a foreign launcher was overwritten"

say "== macOS: a path the shell would expand; an install that cannot finish leaves the earlier version"
D="$WORK/home-dollar"; mkdir -p "$D"; DOLLAR="$D/my\$dir's \"\`q\`"
out=$(install_to "$D" SMART_BUILD_HOME="$DOLLAR/tool" SMART_BUILD_BIN_DIR="$DOLLAR/bin") || fail "install under a path with \$ and quotes failed: $out"
[ "$("$DOLLAR/bin/smart-build" --version)" = "smart-build $VERSION" ] || fail "the launcher is broken under a path with \$ and quotes"
before=$(ls -i "$DOLLAR/tool/bin/smart-build")
chmod 555 "$DOLLAR/bin"
if out=$(install_to "$D" SMART_BUILD_HOME="$DOLLAR/tool" SMART_BUILD_BIN_DIR="$DOLLAR/bin"); then chmod 755 "$DOLLAR/bin"; fail "an install without a launcher reported success: $out"; fi
chmod 755 "$DOLLAR/bin"
has "$out" "the earlier state is back" "a failed install did not say what it left"
[ "$(ls -i "$DOLLAR/tool/bin/smart-build")" = "$before" ] || fail "a failed install did not restore the earlier program"
[ "$(find "$DOLLAR/tool" -type f | wc -l | tr -d ' ')" = 1 ] || fail "a failed install left files behind: $(find "$DOLLAR/tool" -type f)"
N="$WORK/home-none"; mkdir -p "$N/bin"; chmod 555 "$N/bin"
if out=$(install_to "$N" SMART_BUILD_BIN_DIR="$N/bin"); then chmod 755 "$N/bin"; fail "a first install without a launcher reported success: $out"; fi
chmod 755 "$N/bin"
[ ! -e "$N/.smart-build/bin/smart-build" ] || fail "a failed first install left its program behind"

say "== macOS: corrupted, unlisted and wrong-version downloads change nothing"
B="$WORK/home-bad"; mkdir -p "$B"
if out=$(install_to "$B" SMART_BUILD_RELEASE_BASE="$BASE_BAD"); then fail "a corrupted program was accepted"; fi
has "$out" "checksum mismatch" "wrong error for a corrupted program"
if out=$(install_to "$B" SMART_BUILD_VERSION=9.9.9); then fail "another version than the requested one was accepted"; fi
has "$out" "not the requested 9.9.9" "wrong error for another version"
if out=$(install_to "$B" SMART_BUILD_RELEASE_BASE="$BASE_GOOD/missing"); then fail "a missing release was accepted"; fi
has "$out" "download failed" "wrong error for a missing release"
[ ! -e "$B/.smart-build" ] && [ ! -e "$B/.local/bin/smart-build" ] || fail "a refused install left files behind"

say "== macOS: the published $OLD updates itself to $VERSION, rolls back and updates again"
for f in install.sh SHA256SUMS "smart_build-$OLD-py3-none-any.whl"; do
  curl -fsSL -o "$WORK/old/$f" "https://github.com/michael-berardi/smart-build/releases/download/v$OLD/$f" || fail "cannot download $OLD"
done
O="$WORK/home-old"; mkdir -p "$O"; OSB="$O/mybin/smart-build"; OT="$O/.smart-build"
out=$(env HOME="$O" SMART_BUILD_BIN_DIR="$O/mybin" SMART_BUILD_RELEASE_BASE="file://$WORK/old" /bin/sh "$WORK/old/install.sh" 2>&1) || fail "installing $OLD failed: $out"
[ "$("$OSB" --version)" = "smart-build $OLD" ] || fail "$OLD did not install"
old_env() { env HOME="$O" XDG_CACHE_HOME="$O/cache" SMART_BUILD_UPDATE_API="http://127.0.0.1:$PORT/release" "$@"; }
cp "$OSB" "$O/custom-launcher"  # a launcher in a place the new installer cannot know
out=$(old_env "$OSB" update </dev/null 2>&1) || fail "$OLD could not update itself: $out"
has "$out" "smart-build $VERSION is installed" "$OLD did not report the new version"
for launcher in "$O/custom-launcher" "$OSB" "$O/.local/bin/smart-build"; do
  [ "$("$launcher" --version)" = "smart-build $VERSION" ] || fail "$launcher does not lead to $VERSION"
done
out=$(old_env "$OSB" update --rollback 2>&1) || fail "rolling back to $OLD failed: $out"
has "$out" "restored $OLD" "rollback restored the wrong version"
for launcher in "$O/custom-launcher" "$OSB" "$O/.local/bin/smart-build"; do
  [ "$("$launcher" --version)" = "smart-build $OLD" ] || fail "$launcher does not lead back to $OLD"
done
old_env "$OSB" -q -- true || fail "$OLD does not build after a rollback"
chmod 555 "$O/mybin"
if out=$(install_to "$O" SMART_BUILD_BIN_DIR="$O/mybin"); then chmod 755 "$O/mybin"; fail "an upgrade without a launcher reported success: $out"; fi
chmod 755 "$O/mybin"
for launcher in "$O/custom-launcher" "$OSB"; do
  [ "$("$launcher" --version)" = "smart-build $OLD" ] || fail "a failed upgrade did not leave $OLD in place for $launcher"
done
out=$(old_env "$OSB" update </dev/null 2>&1) || fail "$OLD could not update itself again: $out"
old_env "$OSB" -q -- true || fail "$VERSION does not build after the upgrade"
[ ! -e "$OT/venv.previous" ] || fail "the 0.x copy outlived the first build"
[ "$("$O/custom-launcher" --version)" = "smart-build $VERSION" ] || fail "a 0.x launcher broke once the old copy was gone"

for arch in arm64 amd64; do
  say "== Linux $arch: Alpine (wget only) and Debian (curl), then the behaviour suite on the installed program"
  "$ENGINE" run --rm --platform "linux/$arch" -v "$WORK/www:/www:ro" -v "$ROOT/scripts:/scripts:ro" alpine:3 sh -euc '
    (cd /www && busybox httpd -p 127.0.0.1:8000 2>/dev/null || { apk add -q busybox-extras >/dev/null 2>&1; httpd -p 127.0.0.1:8000 -h /www; })
    ! command -v curl >/dev/null
    SMART_BUILD_RELEASE_BASE=http://127.0.0.1:8000/good sh /scripts/install.sh | tail -3
    "$HOME/.local/bin/smart-build" -q -- echo "built on Alpine"
    if out=$("$HOME/.local/bin/smart-build" update --check 2>&1); then echo "update --check passed without curl" >&2; exit 1; fi
    case "$out" in *curl*) ;; *) echo "the missing curl is not named: $out" >&2; exit 1 ;; esac
  '
  "$ENGINE" run --rm --platform "linux/$arch" -v "$WORK/www:/www:ro" -v "$ROOT:/src:ro" python:3.13-slim-bookworm sh -euc '
    (apt-get update -qq && apt-get install -y -qq curl git procps) >/dev/null 2>&1
    useradd -m tester; cp -R /src/tests /src/src /src/c /src/README.md /src/PRIVACY.md /src/docs /src/skills /src/bench /src/packaging /src/scripts /home/tester/
    chown -R tester /home/tester; cd /home/tester
    su tester -c "SMART_BUILD_RELEASE_BASE=file:///www/good sh /src/scripts/install.sh"
    BAD=$(mktemp -d)
    if out=$(HOME="$BAD" SMART_BUILD_RELEASE_BASE=file:///www/bad sh /src/scripts/install.sh 2>&1); then echo "a corrupted program was accepted" >&2; exit 1; fi
    case "$out" in *"checksum mismatch"*) ;; *) echo "wrong checksum error: $out" >&2; exit 1 ;; esac
    [ ! -e "$BAD/.smart-build" ] || { echo "the corrupted install left files behind" >&2; exit 1; }
    su tester -c "SMART_BUILD_TEST_BIN=/home/tester/.smart-build/bin/smart-build python3 -B -W ignore -m unittest discover -s tests" 2>&1 | tail -40
  ' | tee "$WORK/linux.log"
  grep -q '^OK' "$WORK/linux.log" || fail "the behaviour suite failed on Linux $arch"
done

# mcr.microsoft.com/powershell publishes no arm64 Linux image (amd64 and 32-bit arm only), so the
# PowerShell 7 tests run in a small local image: ubuntu:24.04 plus Microsoft's official tarball.
PS_VERSION=7.4.6
PWSH_IMAGE="pwsh-install-test:$PS_VERSION"
if [ "$ENGINE" = linack ] || ! "$ENGINE" image inspect "$PWSH_IMAGE" >/dev/null 2>&1; then
  mkdir -p "$WORK/pwsh-image"
  cat >"$WORK/pwsh-image/Dockerfile" <<DOCKERFILE
FROM ubuntu:24.04
RUN apt-get update -qq && apt-get install -y -qq ca-certificates curl libicu74 >/dev/null \\
 && case "\$(uname -m)" in aarch64) a=arm64 ;; x86_64) a=x64 ;; *) echo "unsupported CPU \$(uname -m)" >&2; exit 1 ;; esac \\
 && curl -fsSL --retry 3 -o /tmp/ps.tgz "https://github.com/PowerShell/PowerShell/releases/download/v$PS_VERSION/powershell-$PS_VERSION-linux-\$a.tar.gz" \\
 && mkdir -p /opt/powershell && tar -xzf /tmp/ps.tgz -C /opt/powershell && chmod +x /opt/powershell/pwsh \\
 && ln -s /opt/powershell/pwsh /usr/bin/pwsh && rm /tmp/ps.tgz
DOCKERFILE
  "$ENGINE" build -t "$PWSH_IMAGE" "$WORK/pwsh-image" >/dev/null || fail "cannot build the PowerShell $PS_VERSION test image"
fi
say "== install.ps1 under PowerShell 7 (Linux container): WSL route, non-zero exit"
if out=$("$ENGINE" run --rm -v "$WORK/www/good:/rel:ro" "$PWSH_IMAGE" pwsh -NoProfile -File /rel/install.ps1 2>&1); then
  fail "install.ps1 exited 0; it must explain the WSL route and exit non-zero"
fi
case "$out" in *WSL*) ;; *) fail "install.ps1 does not mention WSL: $out" ;; esac
case "$out" in *install.sh*) ;; *) fail "install.ps1 does not print the WSL one-liner: $out" ;; esac

say "== install.ps1 under iex: the session survives, nothing leaks"
out=$("$ENGINE" run --rm -v "$WORK/www/good:/rel:ro" "$PWSH_IMAGE" pwsh -NoProfile -Command '
  $before = $ErrorActionPreference
  try { Invoke-Expression (Get-Content /rel/install.ps1 -Raw) } catch { Write-Host "caught: $($_.Exception.Message)" }
  if ($ErrorActionPreference -ne $before) { Write-Host "LEAK: ErrorActionPreference changed" }
  Write-Host "SESSION-ALIVE"
' 2>&1) || fail "the session did not survive install.ps1 under iex: $out"
case "$out" in *SESSION-ALIVE*) ;; *) fail "the session did not survive install.ps1 under iex: $out" ;; esac
case "$out" in *LEAK*) fail "install.ps1 leaked into the session: $out" ;; esac
case "$out" in *"caught: Smart Build has no native Windows build"*) ;; *) fail "install.ps1 did not throw the expected error: $out" ;; esac

say "== PSScriptAnalyzer (skipped when it does not install)"
if ! "$ENGINE" run --rm -v "$WORK/www/good:/rel:ro" "$PWSH_IMAGE" pwsh -NoProfile -Command '
  try { Install-Module PSScriptAnalyzer -Force -Scope CurrentUser -ErrorAction Stop }
  catch { Write-Host "PSScriptAnalyzer unavailable; skipping"; exit 0 }
  $issues = @(Invoke-ScriptAnalyzer -Path /rel/install.ps1)
  if ($issues.Count -gt 0) { $issues | Format-Table -AutoSize | Out-String | Write-Host }
  if (@($issues | Where-Object Severity -eq "Error").Count -gt 0) { exit 1 }
  Write-Host "PSScriptAnalyzer: no errors"
  exit 0
'; then fail "PSScriptAnalyzer found errors in install.ps1"; fi

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then fail "port $PORT is still serving after the test"; fi
say "all installer tests passed (port $PORT released)"
