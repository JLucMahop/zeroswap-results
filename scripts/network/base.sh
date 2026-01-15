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
sleep 220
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

# ============ ENHANCED METRICS COLLECTION SECTION (HOST-BASED) ============
# Create HOST monitoring script
cat > /tmp/monitor_host_metrics.sh << 'EOF'
#!/bin/bash
# Host-based metrics collection script - monitors NFS traffic to remote server

OUTPUT_CSV="/mnt/sdb/logs/host_network_metrics.csv"
SAMPLE_INTERVAL=1
NFS_SERVER="amd011.utah.cloudlab.us"
NFS_MOUNT_POINT="/mnt/sdb/shared"

# Resolve NFS server IP
NFS_SERVER_IP=$(getent hosts "$NFS_SERVER" | awk '{print $1}' | head -1)
echo "Monitoring traffic to NFS server: $NFS_SERVER ($NFS_SERVER_IP)"

# Detect primary network interface
NET_IFACE=$(ip route get 8.8.8.8 | grep -oP 'dev \K\S+' | head -1)
if [ -z "$NET_IFACE" ]; then
    NET_IFACE=$(ip route | grep default | awk '{print $5}' | head -1)
fi

echo "Monitoring network interface: $NET_IFACE"

# Initialize CSV with headers
echo "timestamp,total_tx_bytes,total_rx_bytes,total_tx_packets,total_rx_packets,nfs_tx_bytes,nfs_rx_bytes,nfs_tx_packets,nfs_rx_packets,swap_in_kb,swap_out_kb,io_wait_pct,nfs_mount_point" > "$OUTPUT_CSV"

# Get initial iptables counters for NFS traffic
setup_iptables_monitoring() {
    # Create chains for monitoring
    sudo iptables -N NFS_TX_MONITOR 2>/dev/null || sudo iptables -F NFS_TX_MONITOR
    sudo iptables -N NFS_RX_MONITOR 2>/dev/null || sudo iptables -F NFS_RX_MONITOR
    
    # Monitor outgoing traffic to NFS server
    sudo iptables -I OUTPUT 1 -d "$NFS_SERVER_IP" -j NFS_TX_MONITOR
    
    # Monitor incoming traffic from NFS server
    sudo iptables -I INPUT 1 -s "$NFS_SERVER_IP" -j NFS_RX_MONITOR
    
    echo "iptables monitoring rules installed"
}

get_iptables_stats() {
    # Get TX stats (packets and bytes sent to NFS server)
    local tx_stats=$(sudo iptables -L NFS_TX_MONITOR -v -n -x 2>/dev/null | tail -1)
    local tx_packets=$(echo "$tx_stats" | awk '{print $1}')
    local tx_bytes=$(echo "$tx_stats" | awk '{print $2}')
    
    # Get RX stats (packets and bytes received from NFS server)
    local rx_stats=$(sudo iptables -L NFS_RX_MONITOR -v -n -x 2>/dev/null | tail -1)
    local rx_packets=$(echo "$rx_stats" | awk '{print $1}')
    local rx_bytes=$(echo "$rx_stats" | awk '{print $2}')
    
    echo "${tx_bytes:-0},${rx_bytes:-0},${tx_packets:-0},${rx_packets:-0}"
}

# Function to get total network stats (all traffic)
get_net_stats() {
    local iface=$1
    local stat_file="/sys/class/net/${iface}/statistics"
    
    if [ -d "$stat_file" ]; then
        local tx_bytes=$(cat "${stat_file}/tx_bytes" 2>/dev/null || echo "0")
        local rx_bytes=$(cat "${stat_file}/rx_bytes" 2>/dev/null || echo "0")
        local tx_packets=$(cat "${stat_file}/tx_packets" 2>/dev/null || echo "0")
        local rx_packets=$(cat "${stat_file}/rx_packets" 2>/dev/null || echo "0")
        echo "${tx_bytes},${rx_bytes},${tx_packets},${rx_packets}"
    else
        echo "0,0,0,0"
    fi
}

# Function to get swap stats
get_swap_stats() {
    local swap_in=$(grep pswpin /proc/vmstat 2>/dev/null | awk '{print $2}' || echo "0")
    local swap_out=$(grep pswpout /proc/vmstat 2>/dev/null | awk '{print $2}' || echo "0")
    
    echo "${swap_in},${swap_out}"
}

# Function to get IO wait
get_io_wait() {
    # Parse from /proc/stat
    local cpu_line=$(grep "^cpu " /proc/stat)
    local io_wait=$(echo $cpu_line | awk '{print $6}')
    echo "${io_wait:-0}"
}

# Setup monitoring
setup_iptables_monitoring

# Cleanup function
cleanup() {
    echo "Cleaning up iptables rules..."
    sudo iptables -D OUTPUT -d "$NFS_SERVER_IP" -j NFS_TX_MONITOR 2>/dev/null
    sudo iptables -D INPUT -s "$NFS_SERVER_IP" -j NFS_RX_MONITOR 2>/dev/null
    sudo iptables -F NFS_TX_MONITOR 2>/dev/null
    sudo iptables -F NFS_RX_MONITOR 2>/dev/null
    sudo iptables -X NFS_TX_MONITOR 2>/dev/null
    sudo iptables -X NFS_RX_MONITOR 2>/dev/null
}

trap cleanup EXIT INT TERM

# Main monitoring loop
while true; do
    TIMESTAMP=$(date +%s.%N)
    TOTAL_NET_STATS=$(get_net_stats "$NET_IFACE")
    NFS_STATS=$(get_iptables_stats)
    SWAP_STATS=$(get_swap_stats)
    IO_WAIT=$(get_io_wait)
    
    echo "${TIMESTAMP},${TOTAL_NET_STATS},${NFS_STATS},${SWAP_STATS},${IO_WAIT},${NFS_MOUNT_POINT}" >> "$OUTPUT_CSV"
    
    sleep "$SAMPLE_INTERVAL"
done
EOF

chmod +x /tmp/monitor_host_metrics.sh

# Create monitoring script for VM swap metrics
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'cat > /root/monitor_vm_swap.sh << '\''EOF'\''
#!/bin/bash
# VM swap monitoring script

OUTPUT_CSV="/root/vm_swap_metrics.csv"
SAMPLE_INTERVAL=1

# Initialize CSV with headers
echo "timestamp,swap_in_kb,swap_out_kb,swap_used_kb,mem_available_kb,mem_free_kb" > "$OUTPUT_CSV"

# Function to get swap stats
get_swap_stats() {
    local swap_in=$(grep pswpin /proc/vmstat 2>/dev/null | awk '\''{print $2}'\'' || echo "0")
    local swap_out=$(grep pswpout /proc/vmstat 2>/dev/null | awk '\''{print $2}'\'' || echo "0")
    local swap_used=$(free | grep Swap | awk '\''{print $3}'\'' || echo "0")
    local mem_available=$(free | grep Mem | awk '\''{print $7}'\'' || echo "0")
    local mem_free=$(free | grep Mem | awk '\''{print $4}'\'' || echo "0")
    
    echo "${swap_in},${swap_out},${swap_used},${mem_available},${mem_free}"
}

# Main monitoring loop
while true; do
    TIMESTAMP=$(date +%s.%N)
    SWAP_STATS=$(get_swap_stats)
    
    echo "${TIMESTAMP},${SWAP_STATS}" >> "$OUTPUT_CSV"
    
    sleep "$SAMPLE_INTERVAL"
done
EOF
'

# Make VM monitoring script executable
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'chmod +x /root/monitor_vm_swap.sh'

# Starting metrics collection
echo "Starting metrics collection..."

# Start bpftrace for swap latencies in VM
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup bpftrace /root/swaplat.bt > /root/swap_write_latencies.csv 2>&1 &'

# Start VM swap monitoring
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM 'nohup /root/monitor_vm_swap.sh > /root/monitor_vm_swap.log 2>&1 &'

# Start HOST network monitoring (this monitors NFS traffic)
nohup /tmp/monitor_host_metrics.sh > /mnt/sdb/logs/monitor_host_metrics.log 2>&1 &
HOST_MONITOR_PID=$!

# Start packet capture on HOST for NFS traffic
NFS_SERVER_IP=$(getent hosts amd011.utah.cloudlab.us | awk '{print $1}' | head -1)
nohup sudo tcpdump -i any -w /mnt/sdb/logs/nfs_traffic_capture.pcap host "$NFS_SERVER_IP" > /mnt/sdb/logs/tcpdump.log 2>&1 &
TCPDUMP_PID=$!

echo "Metrics collection started:"
echo "  - VM swap latencies (bpftrace)"
echo "  - VM swap metrics"
echo "  - HOST network metrics (NFS traffic to $NFS_SERVER_IP)"
echo "  - HOST packet capture"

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

echo "Stopping Guest Apps"
# Kill bench
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $BENCH_NAME | xargs -r kill -9"
# Kill Proc 1
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $PROC1_NAME | xargs -r kill -9"
# Kill metric collection app
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pidof $METRIC_APP_NAME | xargs -r kill -9"

# ============ STOP MONITORING AND COLLECT RESULTS ============
echo "Stopping metrics collection..."

# Stop VM monitoring processes
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pkill -f monitor_vm_swap.sh"
sudo -u $FC_VM_USER ssh $FIRECRACKER_VM "pkill -f bpftrace"

# Stop HOST monitoring processes
kill $HOST_MONITOR_PID 2>/dev/null || true
pkill -f monitor_host_metrics.sh
sudo kill $TCPDUMP_PID 2>/dev/null || true
sudo pkill -f "tcpdump.*$NFS_SERVER_IP"

# Give processes time to flush buffers
sleep 3

echo "Apps stopped In Guest"
#Parse csv file
# Full path of the bench
BENCH_TIMESTAMP=$(date +"%Y%m%d_%H%M")
FULL_BENCH_NAME="${BENCH_NAME}_${HOST_CGROUP_SIZE}-${HOST_DISTURBER_SIZE}_${GUEST_CGROUP_SIZE}-${PROC1_MEM}_${BENCH_TIMESTAMP}_${duration_ms}"

# Create results directory structure
sudo -u $FC_VM_USER mkdir -p /mnt/sdb/results/$BENCH_DOC/latency
sudo -u $FC_VM_USER mkdir -p /mnt/sdb/results/$BENCH_DOC/network
sudo -u $FC_VM_USER mkdir -p /mnt/sdb/results/$BENCH_DOC/pcap
sudo -u $FC_VM_USER mkdir -p /mnt/sdb/results/$BENCH_DOC/vm_swap

#Copy all metrics results
echo "Copying metrics to results directory..."

# Copy swap latency results from VM
sudo -u $FC_VM_USER scp $FIRECRACKER_VM:/root/swap_write_latencies.csv \
    /mnt/sdb/results/$BENCH_DOC/latency/${FULL_BENCH_NAME}_swaplat.csv

# Copy VM swap metrics
sudo -u $FC_VM_USER scp $FIRECRACKER_VM:/root/vm_swap_metrics.csv \
    /mnt/sdb/results/$BENCH_DOC/vm_swap/${FULL_BENCH_NAME}_vm_swap.csv

# Copy HOST network metrics (already on host, just move)
sudo -u $FC_VM_USER cp /mnt/sdb/logs/host_network_metrics.csv \
    /mnt/sdb/results/$BENCH_DOC/network/${FULL_BENCH_NAME}_host_network.csv

# Copy packet capture (already on host)
sudo -u $FC_VM_USER cp /mnt/sdb/logs/nfs_traffic_capture.pcap \
    /mnt/sdb/results/$BENCH_DOC/pcap/${FULL_BENCH_NAME}_nfs_traffic.pcap

echo "Creating summary statistics..."

# Generate summary CSV from the HOST network metrics - FIXED VERSION
sudo -u $FC_VM_USER bash -c "cat > /tmp/generate_summary.py << 'PYEOF'
#!/usr/bin/env python3
import pandas as pd
import sys

if len(sys.argv) < 3:
    print('Usage: generate_summary.py <input_csv> <output_csv>')
    sys.exit(1)

input_file = sys.argv[1]
output_file = sys.argv[2]

try:
    # Read CSV and convert numeric columns
    df = pd.read_csv(input_file)
    
    # Convert all numeric columns from string to numeric types
    numeric_columns = [
        'timestamp', 'total_tx_bytes', 'total_rx_bytes', 'total_tx_packets', 'total_rx_packets',
        'nfs_tx_bytes', 'nfs_rx_bytes', 'nfs_tx_packets', 'nfs_rx_packets',
        'swap_in_kb', 'swap_out_kb', 'io_wait_pct'
    ]
    
    for col in numeric_columns:
        if col in df.columns:
            df[col] = pd.to_numeric(df[col], errors='coerce')
    
    # Fill any NaN values with 0
    df = df.fillna(0)
    
    # Calculate summary statistics
    summary = {
        'duration_seconds': df['timestamp'].max() - df['timestamp'].min(),
        'total_tx_bytes': df['total_tx_bytes'].max() - df['total_tx_bytes'].min(),
        'total_rx_bytes': df['total_rx_bytes'].max() - df['total_rx_bytes'].min(),
        'total_tx_packets': df['total_tx_packets'].max() - df['total_tx_packets'].min(),
        'total_rx_packets': df['total_rx_packets'].max() - df['total_rx_packets'].min(),
        'nfs_tx_bytes': df['nfs_tx_bytes'].max() - df['nfs_tx_bytes'].min(),
        'nfs_rx_bytes': df['nfs_rx_bytes'].max() - df['nfs_rx_bytes'].min(),
        'nfs_tx_packets': df['nfs_tx_packets'].max() - df['nfs_tx_packets'].min(),
        'nfs_rx_packets': df['nfs_rx_packets'].max() - df['nfs_rx_packets'].min(),
        'total_swap_in_kb': df['swap_in_kb'].max() - df['swap_in_kb'].min(),
        'total_swap_out_kb': df['swap_out_kb'].max() - df['swap_out_kb'].min(),
        'avg_io_wait': df['io_wait_pct'].mean(),
        'max_io_wait': df['io_wait_pct'].max(),
    }
    
    # Calculate rates and percentages
    if summary['duration_seconds'] > 0:
        summary['avg_total_tx_rate_mbps'] = (summary['total_tx_bytes'] * 8) / (summary['duration_seconds'] * 1_000_000)
        summary['avg_total_rx_rate_mbps'] = (summary['total_rx_bytes'] * 8) / (summary['duration_seconds'] * 1_000_000)
        summary['avg_nfs_tx_rate_mbps'] = (summary['nfs_tx_bytes'] * 8) / (summary['duration_seconds'] * 1_000_000)
        summary['avg_nfs_rx_rate_mbps'] = (summary['nfs_rx_bytes'] * 8) / (summary['duration_seconds'] * 1_000_000)
        summary['avg_swap_out_rate_mb_per_sec'] = (summary['total_swap_out_kb'] / 1024) / summary['duration_seconds']
    
    # Calculate NFS traffic as percentage of total
    if summary['total_tx_bytes'] > 0:
        summary['nfs_tx_percentage'] = (summary['nfs_tx_bytes'] / summary['total_tx_bytes']) * 100
    else:
        summary['nfs_tx_percentage'] = 0
        
    if summary['total_rx_bytes'] > 0:
        summary['nfs_rx_percentage'] = (summary['nfs_rx_bytes'] / summary['total_rx_bytes']) * 100
    else:
        summary['nfs_rx_percentage'] = 0
    
    # Write summary
    with open(output_file, 'w') as f:
        f.write('metric,value,unit\n')
        for key, value in summary.items():
            # Determine unit
            if 'bytes' in key and 'rate' not in key:
                unit = 'bytes'
            elif 'kb' in key:
                unit = 'KB'
            elif 'mbps' in key:
                unit = 'Mbps'
            elif 'mb_per_sec' in key:
                unit = 'MB/s'
            elif 'seconds' in key:
                unit = 'seconds'
            elif 'packets' in key:
                unit = 'packets'
            elif 'percentage' in key or 'pct' in key or 'wait' in key:
                unit = 'percent'
            else:
                unit = ''
            
            f.write(f'{key},{value},{unit}\n')
    
    print(f'Summary written to {output_file}')
    print(f'\nKey Metrics:')
    print(f'  Duration: {summary[\"duration_seconds\"]:.2f} seconds')
    print(f'  NFS TX: {summary[\"nfs_tx_bytes\"] / (1024**3):.3f} GB ({summary[\"nfs_tx_percentage\"]:.1f}% of total)')
    print(f'  NFS RX: {summary[\"nfs_rx_bytes\"] / (1024**3):.3f} GB ({summary[\"nfs_rx_percentage\"]:.1f}% of total)')
    print(f'  Total Swap Out: {summary[\"total_swap_out_kb\"] / (1024**2):.3f} GB')
    
except Exception as e:
    print(f'Error generating summary: {e}')
    import traceback
    traceback.print_exc()
    sys.exit(1)
PYEOF
"

# Make it executable and run it
sudo -u $FC_VM_USER chmod +x /tmp/generate_summary.py
sudo -u $FC_VM_USER python3 /tmp/generate_summary.py \
    /mnt/sdb/results/$BENCH_DOC/network/${FULL_BENCH_NAME}_host_network.csv \
    /mnt/sdb/results/$BENCH_DOC/network/${FULL_BENCH_NAME}_summary.csv

echo "Metrics collection complete!"
echo "Results saved to:"
echo "  - Swap latencies: /mnt/sdb/results/$BENCH_DOC/latency/${FULL_BENCH_NAME}_swaplat.csv"
echo "  - VM swap metrics: /mnt/sdb/results/$BENCH_DOC/vm_swap/${FULL_BENCH_NAME}_vm_swap.csv"
echo "  - HOST network metrics: /mnt/sdb/results/$BENCH_DOC/network/${FULL_BENCH_NAME}_host_network.csv"
echo "  - Summary: /mnt/sdb/results/$BENCH_DOC/network/${FULL_BENCH_NAME}_summary.csv"
echo "  - NFS packet capture: /mnt/sdb/results/$BENCH_DOC/pcap/${FULL_BENCH_NAME}_nfs_traffic.pcap"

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
