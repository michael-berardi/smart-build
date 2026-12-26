#!/usr/bin/env bash
# Run the test suite on Linux in a throwaway container (python:3.10 and python:3.13 images).
# The program comes from dist/release, where scripts/build-release.sh puts it. Needs Linack, or a running Docker.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
archive=$(ls "$root"/dist/release/smart-build-*-linux-arm64.tar.gz 2>/dev/null) || { echo "test-linux: run scripts/build-release.sh first" >&2; exit 2; }
program=$(mktemp -d "${TMPDIR:-/tmp}/smart-build-linux.XXXXXX")
mkdir "$program/.clack-out"
tar -xzf "$archive" -C "$program/.clack-out" smart-build
trap 'rm -rf "$program"' EXIT
# Linux containers run in Linack microVMs when linack is installed, else in Docker. CONTAINER_ENGINE=docker|linack chooses.
engine="${CONTAINER_ENGINE:-}"
if [ -z "$engine" ]; then engine=docker; ! command -v linack >/dev/null 2>&1 || engine=linack; fi
command -v "$engine" >/dev/null 2>&1 || { echo "test-linux: needs $engine" >&2; exit 2; }
if [ "$engine" = docker ] && ! docker info >/dev/null 2>&1; then
  echo "test-linux: Docker is not running" >&2
  exit 2
fi
for image in python:3.10-slim python:3.13-slim; do
  echo "== $image"
  # The sources go in through stdin, so this works whatever folders the container VM shares.
  # scripts comes along for tests/test_installer.py, the rest because tests/test_neutrality.py scans it.
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$root" -cf - src tests scripts README.md PRIVACY.md docs skills bench c packaging -C "$program" .clack-out | "$engine" run --rm -i "$image" sh -c \
    '{ apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates; } >/dev/null 2>&1; mkdir /w && tar -xf - -C /w && cd /w && python3 -W error::ResourceWarning -m unittest discover -s tests'
done
