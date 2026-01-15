#!/bin/bash

sudo rm /mnt/sdb/logs/app_host.log
sudo /mnt/sdb/vm/tap_config.sh
sudo /mnt/sdb/vm/tap_config.sh
#sudo mount $REMOTE_GDISK:/mnt/sdc/ /mnt/sdb/nfs-rootfs/
sudo mkdir /sys/fs/cgroup/fcvm

rm /mnt/sdb/results/go_numbers.txt
rm /mnt/sdb/results/dbs_numbers.txt
rm /mnt/sdb/results/in_numbers.txt
rm /mnt/sdb/results/dbsin_numbers.txt


sudo bash -c  " echo $HOST_CGROUP_SIZE | sudo tee /sys/fs/cgroup/fcvm/memory.max" 

# Launch Firecracker
sudo bash -c "
  echo \$\$ > /sys/fs/cgroup/fcvm/cgroup.procs && \
  /mnt/sdb/bench/fc-tess/build/cargo_target/x86_64-unknown-linux-gnu/debug/firecracker \
  --api-sock /tmp/firecracker00.socket \
  --config-file /mnt/sdb/vm/zerbalconf.json #> /mnt/sdb/logs/firecracker.log 2>&1 &
" &
sleep 60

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

# Starting metrics collection
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup bpftrace /root/swaplat.bt > swap_write_latencies.csv  2>&1 &' &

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

sudo -u "$FC_VM_USER" ssh "$FIRECRACKER_VM" "bash -c '
  stdbuf -oL \
  killall mosquitto; \
  pushd /mnt/vdb/mosquitto/src > /dev/null; \
  nohup ./mosquitto -c ../mosquitto.conf & \
  popd > /dev/null; \
  sleep 20; \
  pushd /mnt/vdb/kilian > /dev/null; \
  nohup ./mosquitto_injector $MOSQUITTO_MAX > /root/logs/bench.log 2>&1 & \
  popd > /dev/null; \
' &" &


# Starting Bench app as VM2
#sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "bash -c '
#  stdbuf -oL $BENCH_CLI > /root/logs/bench.log 2>&1 &
#  echo \$! > /root/logs/bench.pid
#'" &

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
echo "Apps stopped In Guest"
#Parse csv file
# Full path of the bench
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")

v1=$(cat /sys/kernel/myvals/v1) # host_out_total
v2=$(cat /sys/kernel/myvals/v2) # host_in_total
v3=$(cat /sys/kernel/myvals/v3) # host_blank_realloc
echo "values: $v1 $v2 $v3"

gonum=$(tail -n 1 /mnt/sdb/results/go_numbers.txt)
dbsnum=$(tail -n 1 /mnt/sdb/results/dbs_numbers.txt)
innum=$(tail -n 1 /mnt/sdb/results/in_numbers.txt)
dbsinnum=$(tail -n 1 /mnt/sdb/results/dbsin_numbers.txt)

sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "tail /root/logs/bench.log"

FULL_BENCH_NAME="${BENCH_NAME}_H${v1}-${v2}-${v3}_GO${gonum}-${dbsnum}-GI${innum}-${dbsinnum}_${BENCH_TIMESTAMP}_${duration_ms}.csv"
#Copy bench result
echo "Copying metrics on Cloudlab node"

sudo -u $FC_VM_USER scp $FIRECRACKER_VM:~/swap_write_latencies.csv /mnt/sdb/results/$BENCH_DOC/latency/$FULL_BENCH_NAME
sudo reboot
