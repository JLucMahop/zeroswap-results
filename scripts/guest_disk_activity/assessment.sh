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
  /mnt/sdb/test/firecracker/build/cargo_target/x86_64-unknown-linux-musl/debug/firecracker \
  --api-sock /tmp/firecracker00.socket \
  --config-file /mnt/sdb/vm/zerbalconf.json #> /mnt/sdb/logs/firecracker.log 2>&1 &
" &
sleep 240
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
       rm ~/swap_write_latencies.csv
'"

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
  if sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "grep -q 'Return=OK' /root/logs/app.log"; then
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

# Starting metrics collection
# Starting metrics collection
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup dstat -TdD vda --output swap_write_latencies.csv 1 &' &

start_time=$(date +%s.%N)
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup sudo dmesg -C' &
nohup bash -c '
while true; do
  if sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "dmesg | grep -q \"Out of memory\""; then
    echo "OOM TRIGGERED: ABORTING THIS BENCH"
        end_time=$(date +%s.%N)
        duration_ms=$(echo "($end_time - $start_time) * 1000" | bc)
        echo "OOM TRIGGERED: BENCH Balloon_{BENCH_NAME}_{duration_ms}" >> /mnt/sdb/results/oom 

 sleep 10
    sudo reboot
    break
  fi
  sleep 10
done
' &

# Starting Bench app as VM2
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c ' pushd /root/matmul;
  stdbuf -oL $BENCH_CLI > /root/logs/bench.log 2>&1 &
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
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pkill dstat"
echo "Apps stopped In Guest"
#Parse csv file
# Full path of the bench
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")
FULL_BENCH_NAME="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${BENCH_TIMESTAMP}_${duration_ms}.csv"
#Copy bench result
echo "Copying metrics on Cloudlab node"
sudo -u $FC_VM_USER scp $FIRECRACKER_VM:~/swap_write_latencies.csv /mnt/sdb/results/$BENCH_DOC/gdactivity/"assessment_"$FULL_BENCH_NAME
sudo reboot
