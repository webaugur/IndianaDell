#!/usr/bin/env bash
# Build llama-server for Thumper (TITAN Xp sm_61, Ivy Bridge: AVX + F16C, no AVX2/FMA)
# inside a CUDA 12.9 container, and package it as out/llama-thumper.tar.gz with the
# CUDA runtime libs it needs (cudart, cublas, cublasLt) under lib/ (RPATH $ORIGIN/../lib).
set -euo pipefail
cd "$(dirname "$0")/.."
source versions.env
OUT=$PWD/out; SRC=$PWD/cache/llama.cpp
mkdir -p "$OUT" cache
if [[ -f $OUT/llama-thumper.tar.gz && -f $OUT/llama-thumper.commit && "$(cat $OUT/llama-thumper.commit)" == "$LLAMA_COMMIT" ]]; then
  echo "[llama] up to date ($LLAMA_TAG)"; exit 0; fi
if [[ ! -d $SRC/.git ]]; then git clone -q https://github.com/ggml-org/llama.cpp "$SRC"; fi
git -C "$SRC" fetch -q --tags origin
git -C "$SRC" -c advice.detachedHead=false checkout -q "$LLAMA_TAG"
got=$(git -C "$SRC" rev-parse HEAD)
[[ $got == "$LLAMA_COMMIT" ]] || { echo "tag $LLAMA_TAG is $got, expected $LLAMA_COMMIT" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker required" >&2; exit 1; }
JOBS=${JOBS:-6}
docker run --rm -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" -v "$SRC":/src -v "$OUT":/out -w /src "$CUDA_IMAGE" bash -euo pipefail -c "
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends cmake >/dev/null
  rm -rf /tmp/b && cmake -S /src -B /tmp/b -G 'Unix Makefiles' \
    -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=$CUDA_ARCH \
    -DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_AVX2=OFF -DGGML_FMA=OFF \
    -DGGML_AVX512=OFF -DGGML_BMI2=OFF -DGGML_CUDA_NCCL=OFF -DLLAMA_CURL=OFF -DLLAMA_OPENSSL=OFF \
    -DBUILD_SHARED_LIBS=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=ON \
    -DCMAKE_BUILD_RPATH='\$ORIGIN/../lib' -DCMAKE_INSTALL_RPATH='\$ORIGIN/../lib' >/tmp/cmake.log
  cmake --build /tmp/b -j$JOBS --target llama-server llama-cli llama-bench
  rm -rf /tmp/pkg && mkdir -p /tmp/pkg/llama/bin /tmp/pkg/llama/lib
  cp /tmp/b/bin/llama-server /tmp/b/bin/llama-cli /tmp/b/bin/llama-bench /tmp/pkg/llama/bin/
  for l in libcudart.so.12 libcublas.so.12 libcublasLt.so.12; do cp -L /usr/local/cuda/lib64/\$l /tmp/pkg/llama/lib/; done
  cp /src/LICENSE /tmp/pkg/llama/LICENSE.llama.cpp
  cp /usr/local/cuda/EULA.txt /tmp/pkg/llama/EULA.cuda.txt 2>/dev/null || true
  ldd /tmp/pkg/llama/bin/llama-server | tee /tmp/pkg/llama/ldd.txt
  # every NEEDED lib must be bundled, come from the NVIDIA driver (libcuda) or from base Ubuntu packages
  for n in \$(readelf -d /tmp/pkg/llama/bin/llama-server | sed -n 's/.*NEEDED.*\[\(.*\)\]/\1/p'); do
    case \$n in libcuda.so.1|libgomp.so.1|libstdc++.so.6|libm.so.6|libgcc_s.so.1|libc.so.6|ld-linux-x86-64.so.2) ;;
      *) [ -f /tmp/pkg/llama/lib/\$n ] || { echo \"unbundled dependency: \$n\" >&2; exit 1; } ;; esac
  done
  echo '$LLAMA_TAG $LLAMA_COMMIT cuda=$CUDA_IMAGE arch=sm_$CUDA_ARCH' > /tmp/pkg/llama/BUILDINFO
  tar -C /tmp/pkg --owner=0 --group=0 -czf /out/llama-thumper.tar.gz llama
  chown \$HOST_UID:\$HOST_GID /out/llama-thumper.tar.gz
"
echo "$LLAMA_COMMIT" > "$OUT/llama-thumper.commit"
ls -la "$OUT/llama-thumper.tar.gz"
