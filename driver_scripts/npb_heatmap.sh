#!/bin/bash
BENCH_OWNER="mahopmaj"
REMOTE_HOST="mahopmaj@c220g2-011325.wisc.cloudlab.us"
REMOTE_VARS="/mnt/sdb/logs/bench_vars.sh"
EXEC_SCRIPT="exec_base1.sh"
BENCH_DOC="ssd/base"

# Base constants (all sizes in bytes)
HOST_CGROUP_SIZE=21474836480  # 20 GB
GUEST_CGROUP_SIZE=9437184000  # ~8.79 GB
GUEST_BASE_SIZE=10737418240   # 10 GB for calculations

# Fixed parameters
FIRECRACKER_VM="root@192.168.0.2"
REMOTE_DISK_HOST="c220g2-011325.wisc.cloudlab.us"
PROC1_MEM=9900
PROC1_CLI="/root/app 10000"
PROC1_NAME="app"
METRIC_APP_NAME="bpftrace"
CHECKOUT_MSG="NPB Development Team"
FC_VM_USER="mahopmaj"
MOSQUITTO_MAX=2147483648

# Total VM memory in MB
TOTAL_VM_MEM=9950

# CREATE REMOTE DIRECTORIES FIRST
echo "=== Setting up remote directories ==="
sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo chmod -R 777 /mnt/sdb/results/assessment_run/*"

# Read config file
CONFIG_FILE="is_config.txt"
if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "ERROR: config.txt not found!"
  exit 1
fi

# Parse config file into arrays
declare -a BENCH_NAMES
declare -a MAX_BENCH_MEMS

while read -r line; do
  BENCH_NAME=$(echo "$line" | awk '{print $1}')
  MAX_BENCH_MEM=$(echo "$line" | awk '{print $2}')
  BENCH_NAMES+=("$BENCH_NAME")
  MAX_BENCH_MEMS+=("$MAX_BENCH_MEM")
done < "$CONFIG_FILE"

echo "=== Loaded ${#BENCH_NAMES[@]} benchmarks from config.txt ==="

# Host overcommitment loop
for hOv in 12 14 16 18; do #12 14 16 18
  # Create remote directory for this hOv value
  sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo mkdir -p /mnt/sdb/results/assessment_run/npb"
  sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo chmod -R 777 /mnt/sdb/results/assessment_run/npb"
  
  # Build host disturber size (hOv_percent)
  hOv_percent=$(echo "scale=1; ($hOv - 10) * 5" | bc)
  
  # Loop through each benchmark from config.txt
  for idx in "${!BENCH_NAMES[@]}"; do
    BENCH_TO_RUN="${BENCH_NAMES[$idx]}"
    MAX_BENCH_MEM="${MAX_BENCH_MEMS[$idx]}"
    sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo mkdir -p /mnt/sdb/results/assessment_run/npb/$BENCH_TO_RUN"
    sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo chmod -R 777 /mnt/sdb/results/assessment_run/npb/$BENCH_TO_RUN"
    echo "=== Processing benchmark: $BENCH_TO_RUN with MAX_BENCH_MEM=${MAX_BENCH_MEM}MB ==="
    
    # Loop through percentages: 10%, 20%, 30%, 40% of MAX_BENCH_MEM
    for percent in 90 ; do #90 80 70 60 50 40
      # Calculate DISPO_MEM (available memory for benchmark)
      DISPO_MEM=$(echo "scale=0; ($MAX_BENCH_MEM * $percent) / 100" | bc)
      
      # Calculate gOv_bytes = 10000 MB - DISPO_MEM (convert to MB integer)
      gOv_mb=$(echo "scale=0; $TOTAL_VM_MEM - $DISPO_MEM" | bc)
      
      # Convert to actual value for CLI (keep in MB for the benchmark CLI)
      gOv_bytes=$gOv_mb
      
      # For naming: use percentage of MAX_BENCH_MEM
      gOv_percent=$(echo "scale=0; 100 - $percent" | bc)
      
      echo "=== Running config: hOv=$hOv (${hOv_percent}%), bench=$BENCH_TO_RUN, ${percent}% of ${MAX_BENCH_MEM}MB (DISPO=${DISPO_MEM}MB, gOv=${gOv_mb}MB) ==="
      
      # Write config directly via SSH
      sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo tee $REMOTE_VARS > /dev/null" << EOF
export HOST_CGROUP_SIZE=$HOST_CGROUP_SIZE
export GUEST_CGROUP_SIZE=$GUEST_CGROUP_SIZE
export FIRECRACKER_VM="$FIRECRACKER_VM"
export REMOTE_DISK_HOST="$REMOTE_DISK_HOST"
export PROC1_MEM=$PROC1_MEM
export PROC1_CLI="/root/app $gOv_bytes"
export PROC1_NAME="$PROC1_NAME"
export METRIC_APP_NAME="$METRIC_APP_NAME"
export CHECKOUT_MSG="$CHECKOUT_MSG"
export HOST_DISTURBER_CLI="/mnt/sdb/vm/app_host $hOv"
export HOST_DISTURBER_NAME="app_host"
export HOST_DISTURBER_SIZE="${hOv_percent}"
export BENCH_NAME="${BENCH_TO_RUN}_${gOv_percent}_${hOv_percent}"
export BENCH_CLI="/root/NPB3.4.2/NPB3.4-OMP/bin/$BENCH_TO_RUN"
export FC_VM_USER="$FC_VM_USER"
export BENCH_DOC="/mnt/sdb/results/assessment_run/npb/$BENCH_TO_RUN"
export MOSQUITTO_MAX=$MOSQUITTO_MAX
EOF
      
      # Execute benchmark
      sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "
        source $REMOTE_VARS && \
sudo --preserve-env=HOST_CGROUP_SIZE,GUEST_CGROUP_SIZE,FIRECRACKER_VM,REMOTE_DISK_HOST,PROC1_MEM,PROC1_CLI,PROC1_NAME,METRIC_APP_NAME,HOST_DISTURBER_CLI,HOST_DISTURBER_NAME,HOST_DISTURBER_SIZE,BENCH_NAME,BENCH_CLI,FC_VM_USER,BENCH_DOC,MOSQUITTO_MAX,CHECKOUT_MSG \
        bash /mnt/sdb/scripts/assessment/$EXEC_SCRIPT
      "
      
      echo "=== Sleeping for 10 seconds ==="
      sleep 10
      
      echo "=== Rebooting remote ==="
      # sudo -u $BENCH_OWNER ssh "$REMOTE_HOST" "sudo reboot"
      
      echo "=== Waiting for remote to come back ==="
      while ! sudo -u $BENCH_OWNER ssh -o ConnectTimeout=5 "$REMOTE_HOST" "echo up" 2>/dev/null; do
        sleep 10
      done
      
      echo "=== Remote is back ==="
    done
  done
done

echo "=== All configs done ==="
