#!/bin/bash

BENCH_OWNER="mahopmaj"
REMOTE_HOST="mahopmaj@c220g2-011325.wisc.cloudlab.us"
REMOTE_VARS="/mnt/sdb/logs/bench_vars.sh"

#latency_guest
for benchmark in "network" ; do #network 

for exec_script in "exec_base1.sh" "exec_zeroswap.sh" ; do #exec_zeroswap.sh
# Split test_bench.txt into chunks using awk
awk -v RS='## New Setup.' -v ORS='' '{ if (NF) print > ("setup_" NR ".sh") }' test_bench.txt

BENCH_DOC="ssd"

if [[ "$exec_script" == "exec_zeroswap.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
elif [[ "$exec_script" == "exec_base1.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/base"
elif [[ "$exec_script" == "exec_cgbase.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/base"
elif [[ "$exec_script" == "exec_zero.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
elif [[ "$exec_script" == "exec_tess1.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
elif [[ "$exec_script" == "exec_empty.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
elif [[ "$exec_script" == "exec_normal.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/base"
elif [[ "$exec_script" == "norm.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/base"
elif [[ "$exec_script" == "assessment.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/base"
elif [[ "$exec_script" == "mosquitto.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
elif [[ "$exec_script" == "mosquitto_tess.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
elif [[ "$exec_script" == "mosquitto_base1.sh" ]]; then
    BENCH_DOC="$BENCH_DOC/zeroswap"
else
    echo "Unknown exec_script: $exec_script"
fi

export BENCH_DOC

# For each split config
for file in setup_*.sh; do
  echo "=== Running config: $file ==="

  # Copy the setup file to remote
  sudo -u $BENCH_OWNER scp "$file" "$REMOTE_HOST:$REMOTE_VARS"

  # Run bench_exec.sh remotely with sudo, preserving env
  sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "
    export BENCH_DOC=$BENCH_DOC
    source $REMOTE_VARS && \
    sudo --preserve-env=HOST_CGROUP_SIZE,GUEST_CGROUP_SIZE,FIRECRACKER_VM,REMOTE_DISK_HOST,PROC1_MEM,PROC1_CLI,PROC1_NAME,METRIC_APP_NAME,HOST_DISTURBER_CLI,HOST_DISTURBER_NAME,HOST_DISTURBER_SIZE,BENCH_NAME,BENCH_CLI,FC_VM_USER,BENCH_DOC,CHECKOUT_MSG,MOSQUITTO_MAX /mnt/sdb/scripts/$benchmark/$exec_script
  "

  echo "=== Sleeping for 1 minute ==="
  #sleep 60
 sleep 10
  echo "=== Rebooting remote ==="
#  sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo reboot"

  echo "=== Waiting for remote to come back ==="
  while ! sudo -u $BENCH_OWNER ssh -o ConnectTimeout=5 "$REMOTE_HOST" "echo up" 2>/dev/null; do
    sleep 10
  done
#  sleep 120
  echo "=== Remote is back ==="
done

echo "=== All configs done ==="
done

done
