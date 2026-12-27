#!/bin/bash
# ../gpu5/run_e5.sh for stage 1. builds (build_e5.sh): 391 = gpu5 source on base391; bu = gpu5 source (handle twice,
# verify-always) on this tree; q = s1 source (-DQRET: one handle, detection from the quiet's return) on this tree.
# usage: [SNAP=1] [MON=1] [POLLMS=0] [HOLD_S=0] [DBG=WARN] run_e5.sh <391|bu|q> <N|F|W> <nblocks> <bytes> <k> <tag>
# Appends one line (PE 0 TRIAL | PE 1 FINAL | proxy WARN psn | exit codes) to results/<tag>.txt; logs in logs/<tag>/.
R=$HOME/rdma-recovery; G=$R/block-unit/s1; B=$1; M=$2; NB=$3; BS=$4; K=$5; TAG=$6
case $B in 391) export RR_ROOT=$R/base391;; bu|q) export RR_ROOT=$R/block-unit;; *) exit 2;; esac
BIN=$G/e5_resend_$B; mkdir -p $G/logs/$TAG $G/results; I=$(( $(ls $G/logs/$TAG | grep -c 'pe0.log$') + 1 )); L=$G/logs/$TAG/$I
export NVSHMEM_IB_ENABLE_IBGDA=1 NVSHMEM_IBGDA_NIC_HANDLER=gpu NVSHMEM_DISABLE_P2P=1 NVSHMEM_SYMMETRIC_SIZE=1G \
  NVSHMEM_DEBUG=${DBG:-WARN}
P=$((40000 + RANDOM % 10000))
timeout -s KILL 60 $R/env.sh $BIN 0 127.0.0.1 $P $M $NB $BS $K > $L.pe0.log 2>&1 & p0=$!
timeout -s KILL 60 $R/env.sh $BIN 1 127.0.0.1 $P $M $NB $BS $K > $L.pe1.log 2>&1 & p1=$!
until grep -q '^PE 0 ready' $L.pe0.log || ! kill -0 $p0 2>/dev/null; do sleep 0.1; done  # which NVSHMEM files PE 0 mapped
for p in $(pgrep -f "^$BIN 0 "); do grep -o '/[^ ]*nvshmem[^ ]*' /proc/$p/maps 2>/dev/null; done | sort -u > $L.maps
wait $p0; rc0=$?; wait $p1; rc1=$?
W=$(grep -ho 'IBGDA error CQE.*class=[0-9]* [a-z_]*=[^ .]*\( next_psn=[0-9]*\)\?' $L.pe0.log | head -1)
echo "$(grep -h '^TRIAL' $L.pe0.log || echo TRIAL MISSING) | $(grep -h '^FINAL' $L.pe1.log || echo FINAL MISSING) | warn: ${W:-none} | barrier2_ok=$(cat $L.pe*.log | grep -c 'barrier2 ok') | build=$B pe0_rc=$rc0 pe1_rc=$rc1 trial=$I" >> $G/results/$TAG.txt
grep -hE '^PE . (TIMEOUT|kernel failed)|_failed|failed$|^Segmentation|cudaError|^VIOL' $L.pe*.log | sed "s/^/  [$TAG $I] /" >> $G/results/$TAG.txt
pgrep -f "^$BIN" > /dev/null && echo "  [$TAG $I] STRAY e5_resend processes left" >> $G/results/$TAG.txt
true
