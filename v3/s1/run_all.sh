#!/bin/bash
# E5 matrix of ../gpu5/run_all.sh against this tree with detection from the quiet's return (build q), plus the no-fault
# baseline of the gpu5 source on base391 (391) and on this tree (bu). Sequential (one GPU), configurations interleaved.
#  q-chk-*: MON=1 SNAP=1   q-time-*, 391-time-N-*, bu-time-N-*: MON=0 SNAP=0 IDLE_MS=300
cd $HOME/rdma-recovery/block-unit/s1; TR=${TR:-30}
for t in $(seq $TR); do
  for bs in 65536 1048576; do
    for c in "N 0" "F 1" "F 32" "F 63" "W 1" "W 32" "W 63"; do set -- $c
      MON=1 SNAP=1 ./run_e5.sh q $1 64 $bs $2 q-chk-$1-$bs-k$2
      MON=0 SNAP=0 IDLE_MS=300 ./run_e5.sh q $1 64 $bs $2 q-time-$1-$bs-k$2
    done
    for b in 391 bu; do MON=0 SNAP=0 IDLE_MS=300 ./run_e5.sh $b N 64 $bs 0 $b-time-N-$bs-k0; done
  done
  echo "trial $t done $(date +%T)"
done
echo ALL DONE $(date +%T)
