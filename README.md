# flash-attn-wheels

Prebuilt [FlashAttention](https://github.com/Dao-AILab/flash-attention) wheels for the
torch / Python / CUDA combinations upstream does not publish.

Wheels here are built from the **unmodified upstream sdist**. No patches, no forks —
only build parameters differ.

## Why this exists

FlashAttention extension modules link against a specific torch build, and that
constraint cannot be expressed in Python packaging metadata: there is no way for a
wheel to declare "I require torch 2.9 compiled against CUDA 12". Upstream therefore
publishes wheels as GitHub release assets, encoding the ABI in the local-version
segment of the filename, and ships only an sdist to PyPI.

The consequence is that a combination upstream has not built simply does not exist,
and the source build takes hours. As of 2026-08, no cp311 wheel is published for
torch >= 2.9 — only cp312 — even though upstream's own build matrix declares
Python 3.10 through 3.13 for torch 2.9.1 and 2.10.0. The gap is an artefact of their
release pipeline rather than a deliberate exclusion; see
[Dao-AILab/flash-attention#2769](https://github.com/Dao-AILab/flash-attention/issues/2769).

This repository fills the gaps we need.

**Plan for it being permanent.** It was opened as a stopgap until upstream fixed their
pipeline, and the fix is reported in
[Dao-AILab/flash-attention#2769](https://github.com/Dao-AILab/flash-attention/issues/2769)
— but that repo carries roughly a thousand open issues, and the FA2 line is in
maintenance while development has moved to FA4. Treat a response as a bonus, not a
plan. In practice that means every torch bump on a consuming service needs a wheel
built here first, and the cost of that is the honest price of staying current on torch.

If it ever does get fixed, going back is a one-line change: point the consumer at
upstream's URL and delete our release. Their default arch set (`80;90;100;120`) is a
superset of ours, so nothing needs revalidating.

## What's published

Each release holds one wheel plus a `SHA256SUMS` file. The release tag names the
combination.

| Release tag | Python | torch | CUDA | GPU arch | Status |
|---|---|---|---|---|---|
| `flash-attn-2.8.3.post1-cu12torch2.10-cp311` | 3.11 | 2.10.0 | 12.x | `sm_80` + `sm_120` | **current** |
| `flash-attn-2.8.3.post1-cu12torch2.9-cp311` | 3.11 | 2.9.1 | 12.x | `sm_120` only | superseded |

The current wheel is what `veolia-sophos-doc-miner` and `veolia-sophos-inference` both
install. `sm_120` covers staging's RTX 5070; `sm_80` covers production's L4, because
CUDA cubins are forward-compatible across minor revisions of a major version, so
`sm_80` code runs on `sm_86` and `sm_89`. Both paths are exercised in production.

**Wheels are architecture-specific**, and an uncovered GPU fails at *kernel launch*,
not at import — so the traceback points nowhere near the wheel. Check the table before
reusing one. `sm_90` (H100) and `sm_100` (B200) are omitted deliberately: no such
hardware here, and each architecture costs build time and roughly 55 MB.

Every architecture you add multiplies the compile, which is the whole reason these
wheels are cheap to produce: one arch is ~12 minutes against upstream's ~5 hours for
four.

## Using a wheel

Download by URL, verify the hash, install, discard — do not add this repository as a
package index.

```dockerfile
RUN FLASH_ATTN_URL="https://github.com/codeinchq/flash-attn-wheels/releases/download/\
<release-tag>/<wheel-filename>" && \
    FLASH_ATTN_SHA256="<from the release's SHA256SUMS>" && \
    curl -fsSL "$FLASH_ATTN_URL" -o /tmp/flash_attn.whl && \
    echo "${FLASH_ATTN_SHA256}  /tmp/flash_attn.whl" | sha256sum -c - && \
    pip install --no-cache /tmp/flash_attn.whl && \
    rm /tmp/flash_attn.whl
```

The hash check is not ceremony: release assets are mutable, so pinning the tag alone
does not pin the bytes.

## Building a new wheel

No GPU is required — nvcc cross-compiles. What matters is a CUDA `devel` toolchain, a
matching torch, and the right glibc.

Run in a container based on `nvidia/cuda:<ver>-devel-ubuntu22.04`. **Ubuntu 22.04 is
deliberate**: its glibc (2.35) is older than the Debian 12 (2.36) runtime image, so the
extension loads there. Building on 24.04 produces a wheel that cannot load on bookworm.

```bash
export PATH="/opt/venv/bin:$PATH"          # see the note below — this one matters
uv venv --python 3.11 /opt/venv
uv pip install --python /opt/venv torch==2.9.1 \
  --index-url https://download.pytorch.org/whl/cu128
uv pip install --python /opt/venv ninja packaging setuptools wheel pip psutil

curl -sL <sdist-url-from-pypi> -o fa.tar.gz && tar xzf fa.tar.gz
cd flash_attn-<version>

export FLASH_ATTN_CUDA_ARCHS=120           # ONLY the arch you will run on
export FLASH_ATTENTION_FORCE_BUILD=TRUE
export FLASH_ATTENTION_FORCE_CXX11_ABI=TRUE
export MAX_JOBS=8 NVCC_THREADS=2           # keep the product at your CPU limit

python setup.py bdist_wheel --dist-dir=dist
```

Then rename the wheel to carry the ABI, matching upstream's convention:

```bash
sed "s/-/+cu12torch2.9cxx11abiTRUE-/2"     # applied to the basename
```

### Two traps

- **`ninja` must be on `PATH`.** torch's `BuildExtension` probes for a `ninja`
  executable and, not finding one, falls back to the serial distutils backend while
  ignoring `MAX_JOBS` entirely. It warns and continues, so the only symptom is the
  build taking five times longer. Installing the `ninja` package is not enough if its
  `bin` directory is not on `PATH`.
- **`psutil` and `pip` are build-time requirements.** `setup.py` shells out to
  `pip wheel psutil` through `setup_requires`, which fails in a bare `uv` venv.

For reference, a single-architecture build with `MAX_JOBS=8` compiles 73 translation
units in roughly ten minutes on a 32-core host. Upstream's four-architecture builds at
`MAX_JOBS=1` take about five hours.

## Verifying a wheel

On the target GPU:

```python
import torch, flash_attn
from flash_attn import flash_attn_func
q = k = v = torch.randn(1, 8, 4, 64, dtype=torch.float16, device="cuda")
print(flash_attn.__version__, flash_attn_func(q, k, v).shape)
```

An architecture mismatch surfaces here as a kernel launch failure, not at import.

## Licence and provenance

FlashAttention is BSD 3-Clause, copyright its respective contributors. The upstream
licence is reproduced in [`LICENSE`](LICENSE) and applies to the wheels published here,
which contain upstream's code compiled without modification.

This repository adds only build configuration. It is not affiliated with or endorsed by
the FlashAttention authors, and these builds carry no warranty from them — report bugs
in FlashAttention itself upstream, not here.
