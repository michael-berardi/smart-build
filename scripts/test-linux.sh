#!/usr/bin/env bash
# Run the test suite on Linux in a throwaway container (python:3.10 and python:3.13 images).
# The program comes from dist/release, where scripts/build-release.sh puts it. Needs Docker. With Colima, a VM this script starts is stopped again when it exits.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
archive=$(ls "$root"/dist/release/smart-build-*-linux-arm64.tar.gz 2>/dev/null) || { echo "test-linux: run scripts/build-release.sh first" >&2; exit 2; }
program=$(mktemp -d "${TMPDIR:-/tmp}/smart-build-linux.XXXXXX")
mkdir "$program/.clack-out"
tar -xzf "$archive" -C "$program/.clack-out" smart-build
started_colima=0
cleanup() { rm -rf "$program"; if [ "$started_colima" = 1 ]; then colima stop >/dev/null 2>&1 || true; fi; }
trap cleanup EXIT
if ! docker info >/dev/null 2>&1; then
  if command -v colima >/dev/null; then
    colima start --arch aarch64 --vm-type vz --vz-rosetta >/dev/null
    started_colima=1
  else
    echo "test-linux: Docker is not running" >&2
    exit 2
  fi
fi
for image in python:3.10-slim python:3.13-slim; do
  echo "== $image"
  # The sources go in through stdin, so this works whatever folders the Docker VM shares.
  # scripts comes along for tests/test_installer.py, the rest because tests/test_neutrality.py scans it.
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$root" -cf - src tests scripts README.md PRIVACY.md docs skills bench c packaging -C "$program" .clack-out | docker run --rm -i "$image" sh -c \
    '{ apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates; } >/dev/null 2>&1; mkdir /w && tar -xf - -C /w && cd /w && python3 -W error::ResourceWarning -m unittest discover -s tests'
done
