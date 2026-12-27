#!/bin/bash
# Debug build (CMAKE_BUILD_TYPE=debug: -O0 -g -G, assert on, NVSHMEM_IBGDA_DEBUG) of the device library only, which
# holds the IBGDA quiet (transfer_device.cu); the test links it with the release host library of the same tree.
# usage: build_dbg.sh <bu|391>   bu: this tree; 391: a copy of the v3.9.1-0 sources in s1/src391 (base391 is not touched)
R=$HOME/rdma-recovery; S=$R/block-unit/s1
case $1 in bu) SRC=$R/block-unit/nvshmem; OUT=$S/dbg-bu;; 391) SRC=$S/src391; OUT=$S/dbg-391;; *) exit 2;; esac
export CUDA_HOME=/usr/local/cuda PATH=/usr/local/cuda/bin:$PATH
cmake -S $SRC/src/device -B $OUT/device -DCMAKE_BUILD_TYPE=debug -DCMAKE_CUDA_ARCHITECTURES=86 \
  -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc -DCMAKE_CUDA_STANDARD=17 -DPROJECT_VERSION=3.9.1.0 \
  -DNVSHMEM_PREFIX=$OUT/install -DNVSHMEM_DEBUG=OFF -DNVSHMEM_ENABLE_ALL_DEVICE_INLINING=OFF -DNVSHMEM_BUILD_P2P_ONLY=OFF \
  -DNVSHMEM_GPUNETIO_SUPPORT=OFF -DNVSHMEM_BUILD_WITH_CUTLASS=OFF > $OUT.configure.log 2>&1 || exit 1
make -C $OUT/device -j32 > $OUT.build.log 2>&1 || { tail -20 $OUT.build.log; exit 1; }
ls -la $OUT/lib/libnvshmem_device.a
