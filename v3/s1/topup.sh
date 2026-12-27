#!/bin/bash
# Tops each configuration up to TR complete trials (a launch that failed has no TRIAL line), as ../gpu5/topup.sh.
cd $HOME/rdma-recovery/block-unit/s1; TR=${TR:-30}
for f in results/*-chk-*.txt results/*-time-*.txt; do tag=$(basename $f .txt); IFS=- read -ra p <<< "$tag"
  [ ${p[1]} = chk ] && e="MON=1 SNAP=1" || e="MON=0 SNAP=0 IDLE_MS=300"
  for try in 1 2 3 4 5; do [ $(grep -c '^TRIAL mode' $f) -ge $TR ] && break; env $e ./run_e5.sh ${p[0]} ${p[2]} 64 ${p[3]} ${p[4]#k} $tag; done
done
echo TOPUP DONE
