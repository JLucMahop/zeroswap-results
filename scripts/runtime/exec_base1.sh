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
  /mnt/sdb/bench/base/build/cargo_target/x86_64-unknown-linux-gnu/debug/firecracker \
  --api-sock /tmp/firecracker0.socket \
  --config-file /mnt/sdb/vm/vmconfig.json #> /mnt/sdb/logs/firecracker.log 2>&1 &
" &
sleep 60
# Configuring Cgroup in VM
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
	mkdir /sys/fs/cgroup/fcvm &&\
	echo $GUEST_CGROUP_SIZE | tee /sys/fs/cgroup/fcvm/memory.max
'"
# Configuring VM cgroup
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
  rm -r /root/logs
  mkdir -p /root/logs'"
# Starting PROC1 in VM
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
  stdbuf -oL $PROC1_CLI > /root/logs/app.log 2>&1 &
  echo \$! | tee /sys/fs/cgroup/fcvm/cgroup.procs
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
sudo sh -c "echo \$\$ >> /sys/fs/cgroup/fcvm/cgroup.procs && exec /mnt/sdb/vm/app_host 19" &
echo "Local disturber started, waiting until it prints 'Blocking now'..."

# Poll the remote log until the app is ready
while true; do
  if grep -q 'Blocking now' /mnt/sdb/logs/app_host.log; then
    echo "Host disturber ready!"
    break
  fi
  sleep 2
done
#Kill the Host disturber
sudo bash -c  "killall app_host"

# Starting metrics collection
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup bpftrace /root/swaplat.bt > swap_write_latencies.csv  2>&1 &' &

#start_time=$(date +%s.%N)
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup sudo dmesg -C' &
nohup bash -c '
while true; do
  if sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "dmesg | grep -q \"Memory cgroup out of memory\""; then
    echo "OOM TRIGGERED: ABORTING THIS BENCH"
    sleep 10
    sudo reboot
    break
  fi
  sleep 10
done
' &
start_time=$(date +%s.%N)
# Starting Bench app as VM2
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
  stdbuf -oL $BENCH_CLI > /root/logs/bench.log 2>&1 &
  echo \$! | tee /sys/fs/cgroup/fcvm/cgroup.procs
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
echo "Stopping Guest Apps"
# Kill bench
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $BENCH_NAME | xargs -r kill -9"
# Kill Proc 1
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $PROC1_NAME | xargs -r kill -9"
# Kill metric collection app
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $METRIC_APP_NAME | xargs -r kill -9"
#pkill -f cpu_usage.sh
echo "Apps stopped In Guest"
#Parse csv file
# Full path of the bench
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")
FULL_BENCH_NAME="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${BENCH_TIMESTAMP}_${duration_ms}.csv"
#Copy bench result 
echo "Copying metrics on Cloudlab node"
sudo -u $FC_VM_USER scp $FIRECRACKER_VM:~/swap_write_latencies.csv /mnt/sdb/results/$BENCH_DOC/latency/$FULL_BENCH_NAME
#echo $BENCH_DOC"_"$FULL_BENCH_NAME >> /mnt/sdb/results/ssd/runtime
#sudo reboot
sudo rm /tmp/firecracker*.socket
sudo reboot
