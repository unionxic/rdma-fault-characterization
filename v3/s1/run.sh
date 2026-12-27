#!/bin/bash
# One qpq run on sunny: 2 PEs on one GPU, P2P off so traffic goes through the NIC (IBGDA); launch as ../gpu5/run_e5.sh.
# usage: [QPERR_MS=ms [QPERR_PE=0|1]] run.sh <binary in s1> <tag> <mode args...>   binaries ending in 391 use the unmodified base391 build.
# Appends PE 0's and PE 1's result lines to qres/<tag>.txt; logs in qlogs/<tag>/<n>.pe{0,1}.log.
R=$HOME/rdma-recovery; S=$R/block-unit/s1; BN=$1; BIN=$S/$1; TAG=$2; shift 2
case $BIN in *391) export RR_ROOT=$R/base391;; *_B1) export RR_ROOT=$S/tree-B1;; *) export RR_ROOT=$R/block-unit;; esac
mkdir -p $S/qlogs/$TAG $S/qres; I=$(( $(ls $S/qlogs/$TAG | grep -c 'pe0.log$') + 1 )); L=$S/qlogs/$TAG/$I
export NVSHMEM_IB_ENABLE_IBGDA=1 NVSHMEM_IBGDA_NIC_HANDLER=gpu NVSHMEM_DISABLE_P2P=1 NVSHMEM_SYMMETRIC_SIZE=1G \
  NVSHMEM_DEBUG=${DBG:-WARN}
PE0ENV=; PE1ENV=
if [ -n "$QPERR_MS" ]; then  # QPERR_PE=1 (default): PE 0 sees retry exceeded; QPERR_PE=0: PE 0's own QPs go to ERR
  export NVSHMEM_IB_TIMEOUT=${IBTO:-14} NVSHMEM_IB_RETRY_CNT=7
  Q="LD_PRELOAD=$R/repro/libqperr.so QPERR_RANK=${QPERR_PE:-1} OMPI_COMM_WORLD_RANK=${QPERR_PE:-1} QPERR_AFTER_MS=$QPERR_MS"
  if [ "${QPERR_PE:-1}" = 0 ]; then PE0ENV=$Q; else PE1ENV=$Q; fi
fi
P=$((40000 + RANDOM % 10000))
env $PE0ENV timeout -s KILL 90 $R/env.sh $BIN 0 127.0.0.1 $P "$@" > $L.pe0.log 2>&1 & p0=$!
env $PE1ENV timeout -s KILL 90 $R/env.sh $BIN 1 127.0.0.1 $P "$@" > $L.pe1.log 2>&1 & p1=$!
until grep -q '^PE 0 ready' $L.pe0.log || ! kill -0 $p0 2>/dev/null; do sleep 0.1; done  # which NVSHMEM files PE 0 mapped
for p in $(pgrep -f "^$BIN 0 "); do grep -o '/[^ ]*nvshmem[^ ]*' /proc/$p/maps 2>/dev/null; done | sort -u > $L.maps
wait $p0; rc0=$?; wait $p1; rc1=$?
{ echo "# run $I bin=$BN args=$* pe0_rc=$rc0 pe1_rc=$rc1 lib=$(grep -o 'tree-B1\|block-unit/nvshmem\|base391' $L.maps | sort -u | tr '\n' ' ')"
  grep -hE '^(ITER|CHECK|PRE|STEP|DFLT|RETRY|LAUNCH|EMPTY|QPERR rank=. round)' $L.pe0.log $L.pe1.log
  grep -hE '^PE . (TIMEOUT|kernel failed)|failed|^Segmentation|cudaError|rror:' $L.pe*.log | sed 's/^/  ! /'; } >> $S/qres/$TAG.txt
pgrep -f "^$BIN" > /dev/null && echo "  ! STRAY processes left" >> $S/qres/$TAG.txt
true
