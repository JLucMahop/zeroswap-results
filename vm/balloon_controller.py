#!/usr/bin/env python3
import time
import requests_unixsocket

# Path to Firecracker socket
FC_SOCKET = "/tmp/firecracker.socket"

# Memory margin the VM should always keep free (in MiB)
FREE_MEMORY_TARGET = 512
MAX_BALLOON_MEM = 3400 
# Polling interval
INTERVAL = 1

# Create session using requests_unixsocket
session = requests_unixsocket.Session()
session.headers.update({"Accept": "application/json", "Content-Type": "application/json"})

# Helper functions
def fc_get(path):
    # Encode / as %2F in the UNIX socket path
    url = f"http+unix://{FC_SOCKET.replace('/', '%2F')}{path}"
    return session.get(url).json()

def fc_patch(path, data):
    url = f"http+unix://{FC_SOCKET.replace('/', '%2F')}{path}"
    session.patch(url, json=data)

# Main loop
def main():
    while True:
        try:
            stats = fc_get("/balloon/statistics")
            current_target = fc_get("/balloon/statistics")["target_mib"]

            free_memory = stats["available_memory"]
            free_memory = free_memory/(1024*1024)
            balloon_size = stats["actual_mib"]

            print(f"[VM free={free_memory} MiB | balloon={balloon_size} MiB | target={current_target} MiB]")

            if free_memory > FREE_MEMORY_TARGET and current_target < MAX_BALLOON_MEM:
                new_target = 3400 #current_target + (free_memory - FREE_MEMORY_TARGET)
                print(f"Inflating balloon → {new_target} MiB")
                fc_patch("/balloon", {"amount_mib": int(new_target)})

            elif free_memory < FREE_MEMORY_TARGET :
                new_target = 0 #max(0, current_target - (FREE_MEMORY_TARGET - free_memory))
                print(f"Deflating balloon → {new_target} MiB")
                fc_patch("/balloon", {"amount_mib": int(new_target)})

        except Exception as e:
            print(f"Error: {e}")

        time.sleep(INTERVAL)

if __name__ == "__main__":
    main()
