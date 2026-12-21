#!/bin/sh
# Smart Build installer for macOS and Linux:
#   curl -fsSL https://github.com/michael-berardi/smart-build/releases/latest/download/install.sh | sh
# Downloads the release for this machine, checks its SHA-256 before anything is installed, and puts the one
# program in ~/.smart-build/bin with a launcher in ~/.local/bin. Nothing else is needed or fetched.
# No sudo, no shell profile edits; re-running upgrades in place, also from the 0.x Python versions.
# Environment: SMART_BUILD_HOME (default ~/.smart-build), SMART_BUILD_BIN_DIR (default ~/.local/bin),
# SMART_BUILD_VERSION (pin a version, e.g. 1.0.0), SMART_BUILD_RELEASE_BASE (download base override, used by tests).
set -eu

REPO="michael-berardi/smart-build"
HOME_DIR="${SMART_BUILD_HOME:-$HOME/.smart-build}"
case "$HOME_DIR" in /*) ;; *) HOME_DIR="$(pwd)/$HOME_DIR" ;; esac
BIN_DIR="${SMART_BUILD_BIN_DIR:-$HOME/.local/bin}"
case "$BIN_DIR" in /*) ;; *) BIN_DIR="$(pwd)/$BIN_DIR" ;; esac
if [ -n "${SMART_BUILD_RELEASE_BASE:-}" ]; then BASE="$SMART_BUILD_RELEASE_BASE"
elif [ -n "${SMART_BUILD_VERSION:-}" ]; then BASE="https://github.com/$REPO/releases/download/v${SMART_BUILD_VERSION#v}"
else BASE="https://github.com/$REPO/releases/latest/download"; fi

say() { printf '%s\n' "$*"; }
die() { printf 'smart-build install: %s\n' "$*" >&2; exit 1; }

if command -v curl >/dev/null 2>&1; then fetch() {
  # An https address never leads to an unencrypted one, whatever it redirects to.
  case "$1" in https://*) curl -fsSL --proto '=https' --retry 3 -o "$2" "$1" ;; *) curl -fsSL --retry 3 -o "$2" "$1" ;; esac || die "download failed: $1"
}
elif command -v wget >/dev/null 2>&1; then fetch() { wget -q -O "$2" "$1" || die "download failed: $1"; }
else die "needs curl or wget (macOS ships curl; on Debian/Ubuntu: apt-get install curl)"; fi
case "$BASE" in file://*) command -v curl >/dev/null 2>&1 || die "a file:// release base needs curl" ;; esac
command -v tar >/dev/null 2>&1 || die "needs tar to unpack the release"

if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else die "needs sha256sum or shasum"; fi

# At any moment of the switch the EXIT trap either finishes it (DONE) or puts the earlier state back. Every step is
# noted before it is taken, and both ways may start over what they had begun.
undo() {
  if [ -n "$SHIM_CHANGED" ]; then
    if [ -f "$TMP/shim.old" ]; then cp "$TMP/shim.old" "$SHIM_NEW" && chmod 755 "$SHIM_NEW" && mv -f "$SHIM_NEW" "$SHIM"; else rm -f "$SHIM"; fi
  fi
  if [ -d "$VENV_OLD" ]; then rm -rf "$VENV"; mv "$VENV_OLD" "$VENV"; fi
  if [ -n "$PROGRAM_CHANGED" ]; then
    if [ -f "$OLD" ] || [ -L "$OLD" ]; then mv -f "$OLD" "$PROGRAM"; else rm -f "$PROGRAM"; fi
  fi
  [ -z "$PROGRAM_CHANGED" ] || printf 'smart-build install: did not finish; the earlier state is back\n' >&2
}
# finish: everything is in place, so the earlier program becomes the one --rollback restores.
finish() {
  if [ -d "$VENV_OLD" ]; then
    rm -f "$OLD" "$PROGRAM.previous"; rm -rf "$VENV.previous" "$VENV.old"; mv "$VENV_OLD" "$VENV.previous"
  elif [ -L "$OLD" ]; then rm -f "$OLD"
  elif [ -f "$OLD" ]; then rm -rf "$VENV.previous"; mv -f "$OLD" "$PROGRAM.previous"; fi
}
# leave <status>: the end of every run that got as far as a temporary folder. Nothing stops this part or stays behind.
leave() {
  trap '' HUP INT TERM
  set +e
  if [ -n "$PROGRAM" ]; then
    if [ -n "$DONE" ]; then finish; else undo; fi
    rm -f "$STAGED" "$SHIM_NEW" "$OLD"
    rm -rf "$VENV.new"
  fi
  rm -rf "$TMP"
  exit "$1"
}

main() {
  case "$(uname -s)" in
    Darwin) PLATFORM=macos-universal ;;
    Linux)
      case "$(uname -m)" in
        x86_64|amd64) PLATFORM=linux-x86_64 ;;
        aarch64|arm64) PLATFORM=linux-arm64 ;;
        *) die "no release for Linux on $(uname -m); build it from source: https://github.com/$REPO#from-source" ;;
      esac ;;
    *) die "runs on macOS and Linux, not $(uname -s); on Windows use WSL" ;;
  esac
  PROGRAM=""; PROGRAM_CHANGED=""; SHIM_CHANGED=""; DONE=""
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/smart-build-install.XXXXXX") || die "cannot create a temporary folder"
  trap 'leave $?' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  say "Downloading Smart Build..."
  fetch "$BASE/SHA256SUMS" "$TMP/SHA256SUMS"
  ASSET=$(awk -v p="-$PLATFORM.tar.gz" '{ f=$2; sub(/^\*/, "", f); if (f ~ /^smart-build-[0-9]+\.[0-9]+\.[0-9]+-[a-z0-9_-]+\.tar\.gz$/ && substr(f, length(f) - length(p) + 1) == p) { print f; exit } }' "$TMP/SHA256SUMS")
  [ -n "$ASSET" ] || die "no Smart Build program for $PLATFORM is listed in SHA256SUMS; this is not a Smart Build 1.x release"
  VERSION=${ASSET#smart-build-}; VERSION=${VERSION%"-$PLATFORM.tar.gz"}
  if [ -n "${SMART_BUILD_VERSION:-}" ] && [ "$VERSION" != "${SMART_BUILD_VERSION#v}" ]; then
    die "the release at $BASE has version $VERSION, not the requested ${SMART_BUILD_VERSION#v}"
  fi
  fetch "$BASE/$ASSET" "$TMP/$ASSET"
  want=$(awk -v n="$ASSET" '{ f=$2; sub(/^\*/, "", f); if (f == n) print $1 }' "$TMP/SHA256SUMS")
  [ "$(sha256 "$TMP/$ASSET")" = "$want" ] || die "checksum mismatch for $ASSET; nothing was installed"
  tar -xzf "$TMP/$ASSET" -C "$TMP" smart-build || die "cannot unpack $ASSET; nothing was installed"

  say "Installing Smart Build $VERSION into $HOME_DIR ..."
  mkdir -p "$HOME_DIR/bin" "$BIN_DIR" || die "cannot create $HOME_DIR/bin or $BIN_DIR"
  HOME_DIR=$(cd "$HOME_DIR" && pwd -P)
  VENV="$HOME_DIR/venv"
  VENV_OLD="$VENV.old.$$"
  SHIM="$BIN_DIR/smart-build"
  SHIM_NEW="$SHIM.tmp.$$"
  STAGED="$HOME_DIR/bin/smart-build.new.$$"
  OLD="$HOME_DIR/bin/smart-build.old.$$"
  PROGRAM="$HOME_DIR/bin/smart-build"
  # Stage on the final file system and prove the program runs here before the old one is touched.
  { cp "$TMP/smart-build" "$STAGED" && chmod 755 "$STAGED"; } || die "cannot write to $HOME_DIR/bin"
  got=$("$STAGED" --version 2>&1) || die "the new copy does not run on this machine: $got"
  [ "$got" = "smart-build $VERSION" ] || die "the new copy reports '$got', not smart-build $VERSION; nothing was changed"

  # Exactly one earlier version stays for `smart-build update --rollback`, until the new one has run a build.
  # If anything fails or stops this script from here on, the earlier version is put back.
  if [ -f "$PROGRAM" ] || [ -L "$PROGRAM" ]; then
    # A second link to the old file, so there is no moment without a program at the final path.
    { [ ! -L "$PROGRAM" ] && ln "$PROGRAM" "$OLD" 2>/dev/null; } || cp -pP "$PROGRAM" "$OLD" || die "cannot keep the old version"
  fi
  PROGRAM_CHANGED=1
  mv -f "$STAGED" "$PROGRAM" || die "cannot move the new version into place"
  # A 0.x install is a Python venv. Its folder is kept whole, and a folder with a link takes its place so that
  # launchers written for 0.x, wherever they are, keep working.
  if [ -f "$VENV/pyvenv.cfg" ]; then
    rm -rf "$VENV.new"
    { mkdir -p "$VENV.new/bin" && ln -s ../../bin/smart-build "$VENV.new/bin/smart-build"; } || die "cannot write to $HOME_DIR"
    { mv "$VENV" "$VENV_OLD" && mv "$VENV.new" "$VENV"; } || die "cannot move the old install aside"
  fi

  # `smart-build` on PATH: a small launcher, so the tool folder can be moved by re-running the installer.
  # Never overwrite a file this installer did not write: ours carries the marker, or (0.3.0, no marker) execs into the tool home.
  MARK="# smart-build-installer-shim"
  if [ -e "$SHIM" ] || [ -L "$SHIM" ]; then
    if [ -L "$SHIM" ] || { ! grep -qF "$MARK" "$SHIM" 2>/dev/null && ! grep -qF "exec \"$HOME_DIR/" "$SHIM" 2>/dev/null; }; then
      say "Left $SHIM alone: it was not written by this installer."
      DONE=1
      say "smart-build $VERSION installed ($PROGRAM)."
      return 0
    fi
    cp "$SHIM" "$TMP/shim.old" || die "cannot read $SHIM"
  fi
  # In single quotes nothing in the path is special to the shell but a single quote itself.
  quoted=$(printf '%s\n' "$PROGRAM" | sed "s/'/'\\\\''/g")
  printf "#!/bin/sh\n%s\nexec '%s' \"\$@\"\n" "$MARK" "$quoted" > "$TMP/shim"
  chmod 755 "$TMP/shim"
  got=$("$TMP/shim" --version 2>&1) || die "the installed command does not run: $got"
  { cp "$TMP/shim" "$SHIM_NEW" && chmod 755 "$SHIM_NEW"; } || die "cannot write $SHIM"
  SHIM_CHANGED=1
  mv -f "$SHIM_NEW" "$SHIM" || die "cannot write $SHIM"
  DONE=1

  say "$got installed ($SHIM)."
  case ":$PATH:" in *":$BIN_DIR:"*) ;; *) say "Add $BIN_DIR to your PATH:  export PATH=\"$BIN_DIR:\$PATH\"" ;; esac
  say "Next: smart-build -- <your build command>   (for example: smart-build -- npm run build)"
}

main "$@"
