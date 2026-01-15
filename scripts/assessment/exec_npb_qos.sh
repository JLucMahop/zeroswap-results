#!/bin/bash

sudo rm /mnt/sdb/logs/app_host.log
sudo /mnt/sdb/vm/tap_config.sh
sudo /mnt/sdb/vm/tap_config.sh
#sudo mount $REMOTE_GDISK:/mnt/sdc/ /mnt/sdb/nfs-rootfs/
sudo mkdir /sys/fs/cgroup/fcvm

sudo bash -c  " echo $HOST_CGROUP_SIZE | sudo tee /sys/fs/cgroup/fcvm/memory.max" 

# Launch Firecracker
sudo bash -c "
  echo \$\$ > /sys/fs/cgroup/fcvm/cgroup.procs && \
  /mnt/sdb/bench/fc-tess/build/cargo_target/x86_64-unknown-linux-gnu/debug/firecracker \
  --api-sock /tmp/firecracker0.socket \
  --config-file /mnt/sdb/vm/assconfig.json #> /mnt/sdb/logs/firecracker.log 2>&1 &
" &
sleep 75
# Configuring Cgroup in VM
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
       swapon -a
'"
# Configuring VM cgroup
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
  rm -r /root/logs
  mkdir -p /root/logs'"
# Starting PROC1 in VM
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
  stdbuf -oL $PROC1_CLI > /root/logs/app.log 2>&1 &
  echo \$! > /root/proc1.pid
'" &

echo "PROC1 started, waiting until it prints 'Blocking now'..."

# Poll the remote log until the app is ready
while true; do
  if sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "grep -q 'Blocking now' /root/logs/app.log"; then
    echo "Remote PROC1 ready!"
    break
  fi
  sleep 2
done

# Starting disturber on Host
sudo -u $FC_VM_USER bash -c "
  rm -r /mnt/sdb/logs
  mkdir -p /mnt/sdb/logs
  "
#sudo sh -c "echo \$\$ >> /sys/fs/cgroup/fcvm/cgroup.procs && exec /mnt/sdb/vm/app_host 19 > /mnt/sdb/logs/app_host.log 2>&1 &"&
sudo sh -c "echo \$\$ >> /sys/fs/cgroup/fcvm/cgroup.procs && exec ${HOST_DISTURBER_CLI}" &
echo "Local disturber started, waiting until it prints 'Blocking now'..."

# Poll the remote log until the app is ready
while true; do
  if grep -q 'Blocking now' /mnt/sdb/logs/app_host.log; then
    echo 'Host disturber ready'!
    break
  fi
  sleep 2
done
#Kill the Host disturber 
sudo bash -c  "killall app_host" 

# Starting metrics collection
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup bpftrace /root/swaplat.bt > swap_write_latencies.csv  2>&1 &' &

start_time=$(date +%s.%N)
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup sudo dmesg -C' &
nohup bash -c '
while true; do
  if sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "dmesg | grep -q \"Out of memory\""; then
	end_time=$(date +%s.%N)
	duration_ms=$(echo "($end_time - $start_time) * 1000" | bc)
	echo "OOM $BENCH_NAME" >> /mnt/sdb/results/oom
    	sleep 10
    	sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "reboot"
    break
  fi
  sleep 10
done
' &

#sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "nohup bash -c '
#  while true; do
#    APP_PID=\$(pgrep -x app)
#    if [ -n \"\$APP_PID\" ]; then
#      echo -1000 > /proc/\$APP_PID/oom_score_adj 2>/dev/null
#    fi
#    sleep 2
#  done
#' > /root/logs/oom_protect.log 2>&1 &"

# Starting Bench app as VM2
#sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
#  stdbuf -oL $BENCH_CLI > /root/logs/bench.log 2>&1 &
#  echo \$! > /root/logs/bench.pid
#'" &

sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
  stdbuf -oL bash -c \"$BENCH_CLI\" > /root/logs/bench.log 2>&1 &
  echo \$! > /root/logs/bench.pid
'" &

echo "Remote Bench started, waiting until it prints 'Blocking now'..."

TIMEOUT_OCCURRED=0

while true; do
  # Calculate current duration
  current_time=$(date +%s.%N)
  duration_s=$(echo "$current_time - $start_time" | bc)
  
  # Check if duration exceeds MAX_SLOWDOWNED_RUNTIME
  timeout_check=$(echo "$duration_s > $MAX_SLOWDOWNED_RUNTIME" | bc)
  
  if [[ "$timeout_check" -eq 1 ]]; then
    echo "=== TIMEOUT: Duration (${duration_s}s) exceeded MAX_SLOWDOWNED_RUNTIME (${MAX_SLOWDOWNED_RUNTIME}s) ==="
    echo "=== Aborting the bench ==="
    TIMEOUT_OCCURRED=1
    # Optional: cleanup or kill processes here if needed
    break
  fi
  
  # Check if Remote Bench is ready
  if sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "grep -q '"$CHECKOUT_MSG"' /root/logs/bench.log" 2>/dev/null; then
    echo "Remote Bench ready!"
    end_time=$(date +%s.%N)
    duration_s=$(echo "($end_time - $start_time)" | bc)
    echo "=== Benchmark completed in ${duration_ms}ms ==="
    break
  fi
  
  sleep 1
done

echo "Stopping Guest Apps"
# Kill bench
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $BENCH_NAME | xargs -r kill -9"
# Kill Proc 1
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $PROC1_NAME | xargs -r kill -9"
# Kill metric collection app
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $METRIC_APP_NAME | xargs -r kill -9"
echo "Apps stopped In Guest"
#Parse csv file
# Full path of the bench
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")
sync /tmp/dbs_count.mmap 2>/dev/null || true
sync /tmp/swap_out_count.mmap 2>/dev/null || true
sleep 2  # Small delay to ensure memory-mapped data is visible

# Read DBS count from mmap file
DBS_COUNT=0
if [ -f /tmp/dbs_count.mmap ]; then
    # Read 8 bytes as little-endian u64
    DBS_COUNT=$(od -An -td8 -N8 /tmp/dbs_count.mmap 2>/dev/null | tr -d ' ' || echo "0")
fi

# Read DBS count from mmap file
OUT_COUNT=0
if [ -f /tmp/swap_out_count.mmap ]; then
    # Read 8 bytes as little-endian u64
    OUT_COUNT=$(od -An -td8 -N8 /tmp/swap_out_count.mmap 2>/dev/null | tr -d ' ' || echo "0")
fi

#FULL_BENCH_NAME="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${DBS_COUNT}_${duration_ms}.csv"
#FULL_BENCH_NAME="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${BENCH_TIMESTAMP}_${duration_ms}.csv"
FULL_BENCH_NAME="${BENCH_NAME}_${HOST_DISTURBER_SIZE}_${OUT_COUNT}_${DBS_COUNT}_${duration_s}.csv"
#Copy bench result
echo "Copying metrics on Cloudlab node"

if [[ $TIMEOUT_OCCURRED -eq 0 ]]; then
  echo "=== Aborting the bench ==="
  sudo -u $FC_VM_USER scp $FIRECRACKER_VM:~/swap_write_latencies.csv $BENCH_DOC/$FULL_BENCH_NAME
fi

#sudo -u $FC_VM_USER scp $FIRECRACKER_VM:~/swap_write_latencies.csv $BENCH_DOC/$FULL_BENCH_NAME

# ============ CLEANUP SECTION (REPLACE "sudo reboot" WITH THIS) ============

echo "Starting cleanup..."

# Kill the OOM monitoring background job
pkill -f "dmesg | grep -q \"Out of memory\""

# Kill any remaining SSH connections to the VM
pkill -f "ssh.*$FIRECRACKER_VM"

# Give VM a moment to settle
sleep 2

# Shutdown the VM gracefully first
echo "Shutting down Firecracker VM..."
sudo -u $FC_VM_USER ssh -o ConnectTimeout=5 $FIRECRACKER_VM "poweroff" 2>/dev/null || true

# Wait a bit for graceful shutdown
sleep 3

# Force kill Firecracker process
echo "Killing Firecracker process..."
sudo pkill -9 firecracker || true
sudo killall -9 firecracker 2>/dev/null || true

# Remove Firecracker socket files
echo "Removing Firecracker sockets..."
sudo rm -f /tmp/firecracker*.socket
sudo rm -f /tmp/firecracker*
sudo rm -f /tmp/dbs_count.mmap
sudo rm -f /tmp/swap_out_count.mmap
# Clean up cgroups
echo "Cleaning up cgroups..."
if [ -d /sys/fs/cgroup/fcvm ]; then
    # Move any remaining processes out of the cgroup
    sudo bash -c "cat /sys/fs/cgroup/fcvm/cgroup.procs 2>/dev/null | while read pid; do echo \$pid > /sys/fs/cgroup/cgroup.procs 2>/dev/null || true; done"
    # Remove the cgroup
    sudo rmdir /sys/fs/cgroup/fcvm 2>/dev/null || true
fi

# Kill any remaining background jobs from this script
jobs -p | xargs -r kill 2>/dev/null || true

echo "Cleanup complete!"
echo "Benchmark finished. Duration: ${duration_ms}ms"

exit 0
