#!/bin/bash
# Test binaries of stage 1, compile line of ../gpu5/build.sh. usage: build.sh <suffix> [extra nvcc flags]
# suffix 391 links the unmodified base391 build, any other suffix links this tree (block-unit/nvshmem) as it is now;
# the device library is static, so a binary keeps the library stage it was built at (A, B2, ...).
# suffix B1 links tree-B1 (a copy of this tree with B2 reversed). suffix dbg-bu / dbg-391: the debug device library of build_dbg.sh with the release host library, no -DNDEBUG.
R=$HOME/rdma-recovery; S=$R/block-unit/s1; cd $S; SUF=$1; shift
case $SUF in 391|dbg-391) L=$R/base391/nvshmem;; B1) L=$S/tree-B1/nvshmem;; *) L=$R/block-unit/nvshmem;; esac
case $SUF in dbg-*) D="-L$S/$SUF/lib";; *) D=-DNDEBUG;; esac
b() { /usr/local/cuda/bin/nvcc -std=c++17 -O3 -arch=sm_86 -rdc=true -D__STDC_CONSTANT_MACROS -D__STDC_LIMIT_MACROS \
  -I$L/build/src/include "$@" $D -L$L/build/src/lib -lnvshmem_host -lnvshmem_device \
  -Xlinker -rpath -Xlinker $L/build/src/lib; }
b qpq.cu -o qpq_$SUF "$@" || exit 1
ls -la qpq_$SUF
