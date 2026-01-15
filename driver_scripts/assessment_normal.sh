#!/bin/bash
BENCH_OWNER="mahopmaj"
REMOTE_HOST="mahopmaj@c220g2-011325.wisc.cloudlab.us"
REMOTE_VARS="/mnt/sdb/logs/bench_vars.sh"
EXEC_SCRIPT="norm.sh"
BENCH_DOC="ssd/base"

# Base constants (all sizes in bytes)
HOST_CGROUP_SIZE=21474836480  # 20 GB
GUEST_CGROUP_SIZE=9437184000  # ~8.79 GB
GUEST_BASE_SIZE=10737418240   # 10 GB for calculations

# Fixed parameters
FIRECRACKER_VM="root@192.168.0.2"
REMOTE_DISK_HOST="c220g2-011325.wisc.cloudlab.us"
PROC1_MEM=10000
PROC1_CLI="/root/app 10000"
PROC1_NAME="app"
METRIC_APP_NAME="bpftrace"
CHECKOUT_MSG="Blocking now"
FC_VM_USER="mahopmaj"
MOSQUITTO_MAX=2147483648

# Ensure remote directories exist with correct permissions
sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo mkdir -p /mnt/sdb/logs /mnt/sdb/results/norm && sudo chown -R $BENCH_OWNER:$BENCH_OWNER /mnt/sdb/logs"

# Host overcommitment: vary by 5% of 20 (no unit) = 1 per step
# Range: 0 to 20 in steps of 1
for hOv in $(seq 11 1 11); do
  # Create remote directory for this hOv value
  sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo mkdir -p /mnt/sdb/results/norm/$hOv"
  
  # Guest overcommitment: vary by 5% of 10GB = 0.5GB = 536870912 bytes per step
  # Range: 0 to 10GB in steps of 0.5GB
  for gOv_gb in $(seq 0 0.5 8); do
    # Calculate gOv in bytes (for CLI parameter)
    gOv_bytes=$(echo "$gOv_gb * 1073741824" | bc | cut -d'.' -f1)
    
    # Calculate gOv percentage (for benchmark name)
    gOv_percent=$(echo "scale=1; ($gOv_gb / 10) * 100" | bc)
    
    # Build host disturber size (hOv_percent)
    hOv_percent=$(echo "scale=1; ($hOv / 20) * 100" | bc)
    
    echo "=== Running config: hOv=$hOv (${hOv_percent}%), gOv=${gOv_gb}GB (${gOv_percent}%) ==="
    
    # Create temporary config file with explicit path
    TEMP_CONFIG="/tmp/bench_vars_${hOv}_${gOv_gb}_$$.sh"
    cat > "$TEMP_CONFIG" << EOF
export HOST_CGROUP_SIZE=$HOST_CGROUP_SIZE
export GUEST_CGROUP_SIZE=$GUEST_CGROUP_SIZE
export FIRECRACKER_VM="$FIRECRACKER_VM"
export REMOTE_DISK_HOST="$REMOTE_DISK_HOST"
export PROC1_MEM=$PROC1_MEM
export PROC1_CLI="$PROC1_CLI"
export PROC1_NAME="$PROC1_NAME"
export METRIC_APP_NAME="$METRIC_APP_NAME"
export CHECKOUT_MSG="$CHECKOUT_MSG"
export HOST_DISTURBER_CLI="/mnt/sdb/vm/app_host $hOv"
export HOST_DISTURBER_NAME="app_host"
export HOST_DISTURBER_SIZE="${hOv_percent}"
export BENCH_NAME="${gOv_percent}"
export BENCH_CLI="/root/app $gOv_bytes"
export FC_VM_USER="$FC_VM_USER"
export BENCH_DOC="/mnt/sdb/results/norm/$hOv"
export MOSQUITTO_MAX=$MOSQUITTO_MAX
EOF
    
    # Ensure temp file has correct permissions
    chmod 644 "$TEMP_CONFIG"
    
    # Copy config to remote using a more reliable method
    sudo -u $BENCH_OWNER scp "$TEMP_CONFIG" "$REMOTE_HOST:/tmp/bench_vars_temp.sh"
    sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo mv /tmp/bench_vars_temp.sh $REMOTE_VARS && sudo chmod 644 $REMOTE_VARS"
    
    # Verify the file was created successfully
    if ! sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "test -f $REMOTE_VARS"; then
      echo "ERROR: Failed to create $REMOTE_VARS on remote host"
      rm "$TEMP_CONFIG"
      exit 1
    fi
    
    # Execute benchmark
    sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "
      source $REMOTE_VARS && \
      sudo --preserve-env=HOST_CGROUP_SIZE,GUEST_CGROUP_SIZE,FIRECRACKER_VM,REMOTE_DISK_HOST,PROC1_MEM,PROC1_CLI,PROC1_NAME,METRIC_APP_NAME,HOST_DISTURBER_CLI,HOST_DISTURBER_NAME,HOST_DISTURBER_SIZE,BENCH_NAME,BENCH_CLI,FC_VM_USER,BENCH_DOC,MOSQUITTO_MAX,CHECKOUT_MSG \
      bash /mnt/sdb/scripts/assessment/$EXEC_SCRIPT
    "
    
    # Cleanup temp file
    rm -f "$TEMP_CONFIG"
    
    echo "=== Sleeping for 10 seconds ==="
    sleep 10
    
    # Uncomment if you want to reboot between runs
    # echo "=== Rebooting remote ==="
    # sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo reboot"
    
    # echo "=== Waiting for remote to come back ==="
    # while ! sudo -u $BENCH_OWNER ssh -o ConnectTimeout=5 "$REMOTE_HOST" "echo up" 2>/dev/null; do
    #   sleep 10
    # done
    
    # echo "=== Remote is back ==="
  done
done

echo "=== All configs done ==="
