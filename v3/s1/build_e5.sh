#!/bin/bash
# E5 binaries of stage 1 (compile line of ../gpu5/build.sh): e5_resend_391 (gpu5 source, base391), e5_resend_bu (gpu5
# source, this tree), e5_resend_q (s1 source with -DQRET, this tree; needs change B2).
R=$HOME/rdma-recovery; cd $R/block-unit/s1
b() { /usr/local/cuda/bin/nvcc -std=c++17 -O3 -DNDEBUG -arch=sm_86 -rdc=true -D__STDC_CONSTANT_MACROS -D__STDC_LIMIT_MACROS \
  -I$1/build/src/include "${@:3}" -o $2 -L$1/build/src/lib -lnvshmem_host -lnvshmem_device -Xlinker -rpath -Xlinker $1/build/src/lib; }
for v in ${@:-391 bu q}; do case $v in
  391) b $R/base391/nvshmem e5_resend_391 -DNO_OPERR ../gpu5/e5_resend.cu || exit 1;;
  bu) b $R/block-unit/nvshmem e5_resend_bu -DNO_OPERR ../gpu5/e5_resend.cu || exit 1;;
  q) b $R/block-unit/nvshmem e5_resend_q -DQRET e5_resend.cu || exit 1;;
esac; done
ls -la e5_resend_*
