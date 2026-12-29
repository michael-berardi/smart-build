#!/bin/sh
# Builds the Smart Build release assets into <out> (default dist/release), from the committed sources:
#   smart-build-<version>-macos-universal.tar.gz   arm64 + x86_64, macOS 13 or newer, signed and notarized
#   smart-build-<version>-linux-arm64.tar.gz       static, runs on any distribution
#   smart-build-<version>-linux-x86_64.tar.gz      static, runs on any distribution
#   install.sh, install.ps1                        the installers
#   SHA256SUMS                                     checksums of everything above
# Usage: scripts/build-release.sh [out-dir]   (macOS, from a clean checkout of the release tag, with Linack, or Docker running)
# Environment: CLACK_SOURCE (a Clack checkout, default ../clack), CLACK_REF (default the version pinned below),
# SIGNING_IDENTITY and NOTARY_PROFILE (both required, unless SMART_BUILD_UNSIGNED=1 for a test build).
set -eu
cd "$(dirname "$0")/.."
OUT="${1:-dist/release}"
CLACK_SOURCE="${CLACK_SOURCE:-../clack}"
CLACK_REF="${CLACK_REF:-v0.10.12}"
die() { echo "build-release: $*" >&2; exit 1; }
[ "$(uname -s)" = Darwin ] || die "needs macOS, for the macOS build"
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "the working tree has changes; build from a clean checkout"
if [ -z "${SMART_BUILD_UNSIGNED:-}" ] && { [ -z "${SIGNING_IDENTITY:-}" ] || [ -z "${NOTARY_PROFILE:-}" ]; }; then
  die "set SIGNING_IDENTITY and NOTARY_PROFILE, or SMART_BUILD_UNSIGNED=1 for a test build"
fi
git -C "$CLACK_SOURCE" rev-parse -q --verify "$CLACK_REF^{commit}" >/dev/null || die "no $CLACK_REF in $CLACK_SOURCE; set CLACK_SOURCE to a Clack checkout"
# Linux containers run in Linack microVMs when linack is installed, else in Docker. CONTAINER_ENGINE=docker|linack chooses.
ENGINE="${CONTAINER_ENGINE:-}"
if [ -z "$ENGINE" ]; then ENGINE=docker; ! command -v linack >/dev/null 2>&1 || ENGINE=linack; fi
command -v "$ENGINE" >/dev/null 2>&1 || die "needs $ENGINE; the Linux programs are built in a container"
[ "$ENGINE" != docker ] || docker info >/dev/null 2>&1 || die "Docker is not running; the Linux programs are built in a container"
VERSION=$(sed -n 's/^version = "\(.*\)"$/\1/p' clack.toml)
[ -n "$VERSION" ] || die "clack.toml names no version"

rm -rf "$OUT"; mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd -P)
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/smart-build-release.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/clack" "$STAGE/smart-build" "$STAGE/linux"
git -C "$CLACK_SOURCE" archive "$CLACK_REF" | tar -xf - -C "$STAGE/clack"
git archive HEAD | tar -xf - -C "$STAGE/smart-build"

# pack <platform> <program>: one archive with the program, its licence and nothing else, byte-identical per input.
pack() {
  mkdir -p "$STAGE/pack-$1"
  cp "$2" "$STAGE/pack-$1/smart-build"; cp LICENSE "$STAGE/pack-$1/LICENSE"; chmod 755 "$STAGE/pack-$1/smart-build"
  touch -t 202001010000 "$STAGE/pack-$1/"*
  COPYFILE_DISABLE=1 tar --no-xattrs --uid 0 --gid 0 --uname root --gname root -C "$STAGE/pack-$1" -cf - smart-build LICENSE \
    | gzip -n -9 > "$OUT/smart-build-$VERSION-$1.tar.gz"
}

echo "== macOS"
(cd "$STAGE/clack" && ./build.sh >/dev/null)
for arch in aarch64 x86_64; do
  (cd "$STAGE/smart-build" && MACOSX_DEPLOYMENT_TARGET=13.0 CLACK_CACHE_DIR="$STAGE/cache" \
    "$STAGE/clack/build/clack" build --release --strip --target "$arch-apple-darwin" -o "$STAGE/macos-$arch" .)
done
lipo -create -output "$STAGE/smart-build-macos" "$STAGE/macos-aarch64" "$STAGE/macos-x86_64"
[ "$(otool -l -arch all "$STAGE/smart-build-macos" | grep -c 'minos 13.0')" = 2 ] || die "a macOS slice does not target macOS 13.0"
if [ -z "${SMART_BUILD_UNSIGNED:-}" ]; then
  codesign --force --timestamp --options runtime --identifier io.github.michael-berardi.smart-build --sign "$SIGNING_IDENTITY" "$STAGE/smart-build-macos"
  codesign --verify --strict --verbose=1 "$STAGE/smart-build-macos"
  ditto -c -k --norsrc "$STAGE/smart-build-macos" "$STAGE/notarize.zip"
  xcrun notarytool submit "$STAGE/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$STAGE/notary.log"
  grep -q 'status: Accepted' "$STAGE/notary.log" || die "Apple did not accept the macOS program"
fi
pack macos-universal "$STAGE/smart-build-macos"

echo "== Linux"
# One arm64 container builds both: the x86_64 program is cross-compiled, never emulated.
if [ "$ENGINE" = linack ]; then set -- --memory 6g; else set --; fi
COPYFILE_DISABLE=1 tar --no-xattrs -C "$STAGE" --exclude build -cf - clack smart-build | "$ENGINE" run --rm -i "$@" --platform linux/arm64 debian:bookworm-slim sh -euc '
  { apt-get update -qq && apt-get install -y -qq --no-install-recommends gcc libc6-dev gcc-x86-64-linux-gnu libc6-dev-amd64-cross; } >/dev/null 2>&1
  # The cross libm.a is a linker script that names its parts by their native paths.
  mkdir -p /usr/lib/x86_64-linux-gnu && ln -sf /usr/x86_64-linux-gnu/lib/*.a /usr/lib/x86_64-linux-gnu/
  mkdir /w && tar -xf - -C /w && cd /w/clack && ./build.sh >/dev/null
  printf "#!/bin/sh\nexec gcc -static-pie \"\$@\"\n" > /usr/local/bin/gcc-static
  printf "#!/bin/sh\nexec x86_64-linux-gnu-gcc -static-pie \"\$@\"\n" > /usr/local/bin/x86_64-linux-gnu-static-gcc
  chmod 755 /usr/local/bin/*
  cd /w/smart-build
  CC=gcc-static /w/clack/build/clack build --release --strip -o /w/linux-arm64 . >&2
  CC=x86_64-linux-gnu-static-gcc AR=x86_64-linux-gnu-ar /w/clack/build/clack build --release --strip --target x86_64-unknown-linux-gnu -o /w/linux-x86_64 . >&2
  tar -C /w -cf - linux-arm64 linux-x86_64
' > "$STAGE/linux.tar" || die "the Linux build failed"
tar -xf "$STAGE/linux.tar" -C "$STAGE/linux"
for arch in arm64 x86_64; do
  file "$STAGE/linux/linux-$arch" | grep -Eq 'static-pie linked|statically linked' || die "the Linux $arch program is not static"
  pack "linux-$arch" "$STAGE/linux/linux-$arch"
done

cp scripts/install.sh scripts/install.ps1 "$OUT/"
(cd "$OUT" && shasum -a 256 install.ps1 install.sh smart-build-*.tar.gz > SHA256SUMS)
echo "built $OUT for $(git rev-parse HEAD) with Clack $CLACK_REF"
ls -l "$OUT"
