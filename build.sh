#!/usr/bin/env bash
#
# Build a FlashAttention wheel from the unmodified upstream sdist.
#
# Runs INSIDE a CUDA devel container — it installs packages and writes to /opt
# and /build, so do not run it on a workstation. Ubuntu 22.04 is deliberate:
# its glibc (2.35) is older than the Debian 12 (2.36) runtime image we deploy
# to, so the extension loads there. Building on 24.04 yields a wheel that
# cannot load on bookworm.
#
# Typical invocation (k8s; ~12 min for one arch on 16 cores):
#
#   kubectl -n default run fa-build --restart=Never \
#     --image=nvidia/cuda:12.9.1-devel-ubuntu22.04 \
#     --overrides='{"spec":{"containers":[{"name":"fa-build",
#       "image":"nvidia/cuda:12.9.1-devel-ubuntu22.04","command":["sleep","infinity"],
#       "resources":{"requests":{"cpu":"4","memory":"8Gi"},
#                    "limits":{"cpu":"16","memory":"64Gi"}}}]}}'
#   kubectl cp build.sh default/fa-build:/build.sh
#   kubectl exec fa-build -- bash -c 'chmod +x /build.sh && nohup /build.sh > /build.log 2>&1 &'
#
# No GPU is needed: nvcc cross-compiles. Cap MAX_JOBS x NVCC_THREADS at the
# pod's CPU limit so the build cannot starve co-tenant workloads.
set -euxo pipefail

# ─── Parameters ───────────────────────────────────────────────────────────────
FA_VERSION="${FA_VERSION:-2.8.3.post1}"
PYTHON_VERSION="${PYTHON_VERSION:-3.11}"
TORCH_VERSION="${TORCH_VERSION:-2.9.1}"
TORCH_INDEX="${TORCH_INDEX:-https://download.pytorch.org/whl/cu128}"

# CUDA major, used only in the wheel's local-version tag. Upstream labels by
# major (cu12 covers any 12.x), so this tracks TORCH_INDEX rather than the exact
# toolkit: cu128/cu129 -> cu12, cu130 -> cu13. Derived rather than hardcoded,
# because a cu13 build mislabelled cu12 is indistinguishable from a real cu12
# wheel until it fails to load next to a CUDA 12 torch.
case "$TORCH_INDEX" in
  *cu13*) CUDA_TAG="${CUDA_TAG:-cu13}" ;;
  *)      CUDA_TAG="${CUDA_TAG:-cu12}" ;;
esac

# ONLY the architectures you will actually run on. This is the single biggest
# lever on build time: upstream compiles 73 translation units for four archs
# and takes ~5 hours; one arch takes ~12 minutes. sm_120 = RTX 50xx (Blackwell),
# sm_90 = H100, sm_89 = L4 / RTX 40xx, sm_80 = A100.
CUDA_ARCHS="${CUDA_ARCHS:-120}"

# torch >= 2.7 pip wheels are built with the C++11 ABI, so TRUE is correct for
# any modern torch. It must match the torch you link against or the extension
# fails to import with an undefined-symbol error.
CXX11_ABI="${CXX11_ABI:-TRUE}"

# Parallelism is bounded by RAM, not cores. Rough peak:
#
#     peak ≈ MAX_JOBS × (number of archs) × ~8 GB
#
# because NVCC_THREADS=2 compiles the architectures of a translation unit
# concurrently *within* each job — so adding an arch doubles per-job memory as
# well as total work. Measured: 1 arch at MAX_JOBS=8 fits in 64 GB; 2 archs at
# MAX_JOBS=14 was OOMKilled at 96 GB; 2 archs at MAX_JOBS=5 peaks near 80 GB.
#
# Size accordingly and leave headroom for whatever else shares the node — these
# builds run on the staging cluster. Upstream caps MAX_JOBS=1 for the same
# reason on 16 GB GitHub runners. To go wider without more RAM, set
# NVCC_THREADS=1: archs then compile sequentially inside each job, halving peak
# memory at the cost of a longer per-job wall time.
MAX_JOBS="${MAX_JOBS:-8}"
NVCC_THREADS="${NVCC_THREADS:-2}"

# ─── Toolchain ────────────────────────────────────────────────────────────────
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends curl ca-certificates xz-utils

curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="/root/.local/bin:$PATH"

uv venv --clear --python "$PYTHON_VERSION" /opt/venv
uv pip install --python /opt/venv "torch==${TORCH_VERSION}" --index-url "$TORCH_INDEX"

# psutil and pip are build-time requirements: setup.py shells out to
# `pip wheel psutil` via setup_requires, which fails in a bare uv venv.
uv pip install --python /opt/venv ninja packaging setuptools wheel pip psutil

# The venv's bin MUST be on PATH before setup.py runs. torch's BuildExtension
# probes for a `ninja` EXECUTABLE; not finding one it falls back to the serial
# distutils backend and ignores MAX_JOBS entirely. It only warns, so the sole
# symptom is a build that takes five times longer than it should.
export PATH="/opt/venv/bin:$PATH"
ninja --version

# ─── Source ───────────────────────────────────────────────────────────────────
# The PyPI sdist is self-contained — it bundles cutlass — so no clone or fork of
# the upstream repository is required.
mkdir -p /build && cd /build
pip download "flash-attn==${FA_VERSION}" --no-binary :all: --no-deps --no-build-isolation -d .
tar xzf "flash_attn-${FA_VERSION}.tar.gz"
cd "flash_attn-${FA_VERSION}"

# ─── Build ────────────────────────────────────────────────────────────────────
export FLASH_ATTN_CUDA_ARCHS="$CUDA_ARCHS"
export FLASH_ATTENTION_FORCE_BUILD=TRUE
export FLASH_ATTENTION_FORCE_CXX11_ABI="$CXX11_ABI"
export MAX_JOBS NVCC_THREADS

python setup.py bdist_wheel --dist-dir=/build/dist

# ─── Name and checksum ────────────────────────────────────────────────────────
# Match upstream's convention, encoding the ABI in the local-version segment:
#   flash_attn-<ver>+<cuda_tag>torch<M.m>cxx11abi<TRUE or FALSE>-cp311-...whl
cd /build/dist
torch_mm="$(echo "$TORCH_VERSION" | cut -d. -f1,2)"
orig="$(ls ./*.whl | head -1)"
newname="$(basename "$orig" | sed "s/-/+${CUDA_TAG}torch${torch_mm}cxx11abi${CXX11_ABI}-/2")"
mv "$orig" "$newname"

sha256sum "$newname" | tee /build/dist/SHA256SUMS

# ─── Verify what was actually produced ────────────────────────────────────────
# Confirms the compiled architectures and the glibc floor without needing a GPU.
# The .so must require a glibc no newer than the runtime image's.
python -m zipfile -e "$newname" /tmp/whl >/dev/null
so="$(find /tmp/whl -name 'flash_attn_2_cuda*.so' | head -1)"
echo "compiled architectures:"
cuobjdump --list-elf "$so" | grep -oE 'sm_[0-9]+' | sort -u
echo "max glibc symbol required:"
objdump -T "$so" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | tail -1

echo "BUILD_OK $newname"
