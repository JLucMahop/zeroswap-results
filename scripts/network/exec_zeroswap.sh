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
  --config-file /mnt/sdb/vm/remconfig.json #> /mnt/sdb/logs/firecracker.log 2>&1 &
" &
sleep 180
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
sudo sh -c "echo \$\$ >> /sys/fs/cgroup/fcvm/cgroup.procs && exec /mnt/sdb/vm/app_host 19" &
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

# ============ START NFS TRAFFIC MONITORING (REPLACES SWAPLAT) ============

# Prepare the filename for NFS traffic monitoring
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")
FULL_BENCH_NAME="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${BENCH_TIMESTAMP}"
NFS_TRAFFIC_LOG="/mnt/sdb/results/$BENCH_DOC/nfs_traffic/${FULL_BENCH_NAME}.csv"

# Create directory if it doesn't exist
sudo mkdir -p /mnt/sdb/results/$BENCH_DOC/nfs_traffic

# Create stop signal file path
NFS_STOP_SIGNAL="/tmp/nfs_monitor_stop_${BENCH_NAME}_${BENCH_TIMESTAMP}"

# Start NFS traffic monitoring in background
echo "Starting NFS traffic monitoring..."
sudo python3 /mnt/sdb/vm/nfs_traffic_monitor_integrated.py \
  --server amd011.utah.cloudlab.us \
  --mount /mnt/sdb/shared \
  --interval 1 \
  --log "$NFS_TRAFFIC_LOG" \
  --stop-signal "$NFS_STOP_SIGNAL" > /mnt/sdb/logs/nfs_monitor.log 2>&1 &

NFS_MONITOR_PID=$!
echo "NFS monitor started with PID: $NFS_MONITOR_PID"

# ============ END NFS TRAFFIC MONITORING SETUP ============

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

# Poll the remote log until the Bench is ready
while true; do
  if sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "grep -q '"$CHECKOUT_MSG"' /root/logs/bench.log"; then
    echo "Remote Bench ready!"
    break
  fi
  sleep 2
done
end_time=$(date +%s.%N)
duration_ms=$(echo "($end_time - $start_time) * 1000" | bc)
sleep 10
# ============ STOP NFS TRAFFIC MONITORING ============
echo "Stopping NFS traffic monitoring..."
# Create stop signal file
sudo touch "$NFS_STOP_SIGNAL"
# Wait longer to ensure all data is flushed to disk (important for capturing bursts)
echo "Waiting for final data flush (10 seconds)..."
sleep 10
# Kill if still running
if ps -p $NFS_MONITOR_PID > /dev/null 2>&1; then
    echo "Sending SIGTERM to monitor..."
    sudo kill $NFS_MONITOR_PID 2>/dev/null || true
    # Wait for graceful shutdown
    sleep 3
    # Force kill if still alive
    if ps -p $NFS_MONITOR_PID > /dev/null 2>&1; then
        echo "Force killing monitor..."
        sudo kill -9 $NFS_MONITOR_PID 2>/dev/null || true
    fi
fi
# Clean up stop signal
sudo rm -f "$NFS_STOP_SIGNAL"
echo "NFS monitor stopped"
# ============ END NFS TRAFFIC MONITORING STOP ============

echo "Stopping Guest Apps"
# Kill bench
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $BENCH_NAME | xargs -r kill -9"
# Kill Proc 1
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $PROC1_NAME | xargs -r kill -9"
# Kill metric collection app
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $METRIC_APP_NAME | xargs -r kill -9"
echo "Apps stopped In Guest"

# Update the final filename with duration
FULL_BENCH_NAME_WITH_DURATION="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${BENCH_TIMESTAMP}_${duration_ms}"
FINAL_NFS_TRAFFIC_LOG="/mnt/sdb/results/$BENCH_DOC/nfs_traffic/${FULL_BENCH_NAME_WITH_DURATION}.csv"

# Rename the NFS traffic log to include duration
if [ -f "$NFS_TRAFFIC_LOG" ]; then
    sudo mv "$NFS_TRAFFIC_LOG" "$FINAL_NFS_TRAFFIC_LOG"
    echo "NFS traffic log saved to: $FINAL_NFS_TRAFFIC_LOG"
fi

# ============ CLEANUP SECTION ============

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
echo "NFS traffic data saved to: $FINAL_NFS_TRAFFIC_LOG"

exit 0
