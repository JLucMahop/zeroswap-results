#!/bin/bash
# boot_time_measure.sh

# Configuration
ITERATIONS=${1:-10}  # Number of boot measurements (default: 10)
OUTPUT_FILE="/mnt/sdb/results/boot_times.csv"
LOG_DIR="/mnt/sdb/logs"
VM_IP="192.168.0.2"
SSH_USER="mahopmaj"

# Create log directory
sudo mkdir -p "$LOG_DIR"

echo "iteration,boot_time_ms" > "$OUTPUT_FILE"

for i in $(seq 1 $ITERATIONS); do
    echo "=== Boot measurement $i/$ITERATIONS ==="
    
    # Cleanup from any previous run
    sudo pkill -9 firecracker 2>/dev/null || true
    sudo rm -f /tmp/firecracker*.socket
    sleep 2
    
    # Setup network
    sudo /mnt/sdb/vm/tap_config.sh
    
    # Start timing
    start_time=$(date +%s%N)
    
    # Launch Firecracker
    sudo bash -c "/mnt/sdb/bench/fc-tess/build/cargo_target/x86_64-unknown-linux-gnu/debug/firecracker \
      --api-sock /tmp/firecracker0.socket \
      --config-file /mnt/sdb/vm/vmconfig.json > $LOG_DIR/firecracker_boot_$i.log 2>&1 &"
    
    # Give it a moment to start
    sleep 1
    
    # Check if Firecracker is running
    FC_PID=$(pgrep -f "firecracker.*firecracker0.socket")
    if [ -z "$FC_PID" ]; then
        echo "ERROR: Firecracker failed to start"
        echo "$i,FAILED_TO_START" | tee -a "$OUTPUT_FILE"
        echo "Check $LOG_DIR/firecracker_boot_$i.log for details"
        continue
    fi
    
    echo "Firecracker PID: $FC_PID"
    
    # Wait for SSH to be available
    echo "Waiting for VM to boot..."
    while true; do
        if sudo -u $SSH_USER ssh -o ConnectTimeout=1 \
                                  -o StrictHostKeyChecking=no \
                                  -o BatchMode=yes \
                                  -o UserKnownHostsFile=/dev/null \
                                  root@$VM_IP "true" 2>/dev/null; then
            break
        fi
        sleep 0.1
    done
    
    # End timing
    end_time=$(date +%s%N)
    
    # Calculate boot time in milliseconds
    boot_time_ms=$(( (end_time - start_time) / 1000000 ))
    
    echo "$i,$boot_time_ms" | tee -a "$OUTPUT_FILE"
    echo "Boot time: ${boot_time_ms}ms"
    
    # Cleanup
    echo "Shutting down VM..."
    sudo -u $SSH_USER ssh -o ConnectTimeout=5 \
                          -o StrictHostKeyChecking=no \
                          -o UserKnownHostsFile=/dev/null \
                          root@$VM_IP "poweroff" 2>/dev/null || true
    sleep 3
    sudo pkill -9 firecracker 2>/dev/null || true
    sudo rm -f /tmp/firecracker*.socket
    
    sleep 2  # Cool-down period between measurements
done

# Calculate statistics
echo ""
echo "=== Boot Time Statistics ==="
awk -F',' 'NR>1 && $2 != "FAILED_TO_START" {
    sum += $2
    sumsq += $2 * $2
    if (NR==2 || $2 < min) min = $2
    if (NR==2 || $2 > max) max = $2
    count++
}
END {
    if (count > 0) {
        mean = sum / count
        stddev = sqrt(sumsq/count - mean*mean)
        printf "Samples: %d\n", count
        printf "Mean: %.2f ms\n", mean
        printf "Std Dev: %.2f ms\n", stddev
        printf "Min: %.2f ms\n", min
        printf "Max: %.2f ms\n", max
    } else {
        print "No successful boots"
    }
}' "$OUTPUT_FILE"

echo ""
echo "Results saved to: $OUTPUT_FILE"
echo "Logs saved to: $LOG_DIR/firecracker_boot_*.log"
