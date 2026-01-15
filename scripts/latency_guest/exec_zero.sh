#!/bin/bash

sudo rm -f /mnt/sdb/logs/app_host.log

# Network setup
sudo /mnt/sdb/vm/tap_config.sh
sudo /mnt/sdb/vm/tap_config.sh
# (removed duplicate tap_config.sh)
sudo mkdir -p /sys/fs/cgroup/fcvm
echo 21474836480 | sudo tee /sys/fs/cgroup/fcvm/memory.max
# -------------------------------------------------------------------
# Launch Firecracker (cgroups)
# -------------------------------------------------------------------
sudo bash -c '
  echo $$ > /sys/fs/cgroup/fcvm/cgroup.procs
  exec /mnt/sdb/bench/fc-tess/build/cargo_target/x86_64-unknown-linux-gnu/debug/firecracker \
    --api-sock /tmp/firecracker0.socket \
    --config-file /mnt/sdb/vm/zerbalconf.json
' &

# Wait for VM boot (keeping your original behavior)
sleep 75

# -------------------------------------------------------------------
# Guest setup (NO cgroups)
# -------------------------------------------------------------------
sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "bash -c '
  rm -rf /root/logs
  mkdir -p /root/logs
'"

# -------------------------------------------------------------------
# Start PROC1 in VM (NO cgroups)
# -------------------------------------------------------------------
sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "bash -c '
  stdbuf -oL $PROC1_CLI > /root/logs/app.log 2>&1 &
  echo \$! > /root/proc1.pid
'" &

echo "PROC1 started, waiting until it prints 'Blocking now'..."

while true; do
  if sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" \
       "grep -q 'Blocking now' /root/logs/app.log"; then
    echo "Remote PROC1 ready!"
    break
  fi
  sleep 2
done

# -------------------------------------------------------------------
# Start Host disturber (NO cgroups)
# -------------------------------------------------------------------
sudo -u "$FC_VM_USER" bash -c '
  rm -rf /mnt/sdb/logs
  mkdir -p /mnt/sdb/logs
'

sudo bash -c '
  echo $$ > /sys/fs/cgroup/fcvm/cgroup.procs
  exec /mnt/sdb/vm/app_host 19
' &

echo "Local disturber started, waiting until it prints 'Blocking now'..."

while true; do
  if grep -q 'Blocking now' /mnt/sdb/logs/app_host.log; then
    echo "Host disturber ready!"
    break
  fi
  sleep 2
done

# Kill host disturber safely
sudo killall app_host

# -------------------------------------------------------------------
# Start metrics collection (NO cgroups)
# -------------------------------------------------------------------
sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" \
  'nohup bpftrace /root/swaplat.bt > swap_write_latencies.csv 2>&1 &' &

# Clear dmesg (still useful for system-wide OOMs)
sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" 'sudo dmesg -C' &

# Optional: system OOM watcher (NOT cgroup OOM)
#sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" 'nohup bash -c "
#while true; do
#  if dmesg | grep -q \"Out of memory\"; then
#    echo \"SYSTEM OOM TRIGGERED IN VM: ABORTING THIS BENCH\"
#    sleep 10
#    sudo reboot
#    break
#  fi
#  sleep 10
#done
#" > /root/oom_watchdog.log 2>&1 &' &


# -------------------------------------------------------------------
# Start benchmark
# -------------------------------------------------------------------
start_time=$(date +%s.%N)

sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "bash -c '
  stdbuf -oL $BENCH_CLI > /root/logs/bench.log 2>&1 &
 # echo \$! > /root/logs/bench.pid
'" &

echo "Remote Bench started, waiting until it prints readiness message..."

while true; do
  if sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" \
       "grep -q \"$CHECKOUT_MSG\" /root/logs/bench.log"; then
    echo "Remote Bench ready!"
    break
  fi
  sleep 2
done

end_time=$(date +%s.%N)
duration_ms=$(echo "($end_time - $start_time) * 1000" | bc)

# -------------------------------------------------------------------
# Cleanup
# -------------------------------------------------------------------
echo "Stopping Guest Apps"

sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" \
  "pidof $BENCH_NAME | xargs -r kill -9"

sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" \
  "pidof $PROC1_NAME | xargs -r kill -9"

sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" \
  "pidof bpftrace | xargs -r kill -9"

echo "Apps stopped in Guest"

# -------------------------------------------------------------------
# Copy results
# -------------------------------------------------------------------
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")
FULL_BENCH_NAME="${BENCH_NAME}_NOCGROUP_${BENCH_TIMESTAMP}_${duration_ms}.csv"

echo "Copying metrics on CloudLab node"

sudo -u "$FC_VM_USER" scp \
  "$FIRECRACKER_VM:~/swap_write_latencies.csv" \
  "/mnt/sdb/results/$BENCH_DOC/latency/$FULL_BENCH_NAME"

sudo reboot
