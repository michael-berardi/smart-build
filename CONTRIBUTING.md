# Contributing

## Tests

```sh
clack build --release . && clack test .
python3 -m unittest discover -s tests   # drives .clack-out/smart-build
./scripts/test-linux.sh   # the same suite on Linux, in Linack or Docker
```

The tests start real processes and take real locks in a temporary folder. The optional neutrality audit reads `OSS_PRIVATE_TERMS` when configured.
Timing depends on the host.

## Changes

1. Keep the queue crash-safe: no state that the kernel does not release when a process dies.
2. Add a test in `tests/` that fails without the change.
3. Update `README.md` and `docs/DESIGN.md` where behaviour changes, in the same commit.
4. For anything that touches waiting or starting, run `python3 bench/compare.py` before and after and include both.

## Style

Policy lives in the Clack sources (`src/`); `c/native.c` only wraps the operating system. No libraries. Every refusal names its cause. No silent fallbacks.
