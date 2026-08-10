# flash-attn-wheels — working notes

Prebuilt FlashAttention wheels for torch/Python/CUDA combinations upstream does not
publish. One script, one README, and releases carrying binaries. There is no
application here.

## What this repo is for

`veolia-sophos-doc-miner` and `veolia-sophos-inference` both install flash-attn from
here. Upstream ships an sdist to PyPI and puts its wheels on GitHub releases, because
a wheel that links against a specific torch build cannot express that in Python
packaging metadata. When upstream has not built your combination, it does not exist —
and a source build needs a CUDA toolkit and hours.

**Assume this repo is permanent.** It was opened as a stopgap pending
[Dao-AILab/flash-attention#2769](https://github.com/Dao-AILab/flash-attention/issues/2769),
but that repo carries ~1000 open issues and the FA2 line is in maintenance while
development moved to FA4. Every torch bump in a consuming service needs a wheel built
here first. If upstream ever fixes it, going back is a one-line change — their default
arch set is a superset of ours, so nothing needs revalidating.

## Rules

- **Never commit a wheel.** They are 128–256 MB and GitHub hard-rejects pushed files
  over 100 MB. Wheels are release assets, always.
- **Never publish an architecture claim you have not verified from the artifact.** Run
  `cuobjdump --list-elf` on the extracted `.so`. Do *not* scrape it from the build log:
  `build.sh` runs under `set -x`, its verification output interleaves with the trace,
  and a naive grep under-reports. That mistake shipped four releases with an empty
  architecture column and no not-verified caveat.
- **Say what was not tested.** We own no H100 or B200, so `sm_90`/`sm_100` are compiled
  and never executed here. Every all-arch release states this. Do not quietly imply
  coverage.
- **glibc floor must stay ≤ 2.36.** Build on `ubuntu22.04` (glibc 2.35); the runtime
  image is `python:3.11-slim-bookworm` (Debian 12, 2.36). A 24.04 build produces a
  wheel that cannot load there. The *host's* OS is irrelevant — containers carry their
  own userspace.

## Building

`build.sh` is parameterised by env: `FA_VERSION`, `PYTHON_VERSION`, `TORCH_VERSION`,
`TORCH_INDEX`, `CUDA_ARCHS`, `CXX11_ABI`, `MAX_JOBS`, `NVCC_THREADS`. It derives the
`cu12`/`cu13` label from `TORCH_INDEX` — a cu13 wheel mislabelled `cu12` is
indistinguishable from a real one until it fails to load.

Run it inside a CUDA devel container, never on a workstation. For cu130 builds use a
CUDA 13 image (`nvidia/cuda:13.0.3-devel-ubuntu22.04`); nvcc must be new enough for the
torch you link against.

**Memory, not cores, is the limit:** `peak ≈ MAX_JOBS × archs × ~8 GB`, because
`NVCC_THREADS=2` compiles a unit's architectures concurrently *within* each job.
`NVCC_THREADS=1, MAX_JOBS=8` is the best default found — ~64 GB peak, and *faster*
than fewer wider jobs. Measured: two archs ~26 min, four archs ~50 min on 32 cores.

## Gotchas that have already cost time

- **`ninja` must be on `PATH` before `setup.py` runs.** torch's `BuildExtension` probes
  for the executable and silently falls back to a serial build ignoring `MAX_JOBS`. It
  only warns; the sole symptom is a 5× slower build.
- **`psutil` and `pip` must be installed** — `setup.py` shells out to `pip wheel psutil`
  via `setup_requires` and fails in a bare uv venv.
- **`gh` is unauthenticated inside scripts.** The zsh wrapper that injects `GH_TOKEN`
  does not exist in a bash script, so every call 401s. Use
  `GH_TOKEN=$(~/.claude/local/scripts/_gh-oauth/token.sh) gh ...`.
- **Markdown backticks in release notes.** Build notes from a template with placeholder
  substitution. Backticks inside an unquoted heredoc or a double-quoted bash string are
  command substitution — this broke publishing three separate times, once shipping
  releases with an empty architecture column.
- **Large files out of a pod need `kubectl cp --retries=-1`.** Plain `cp` and
  `exec -- cat` both truncate silently; hashes caught it three times. Always verify
  against the checksum recorded at build time.
