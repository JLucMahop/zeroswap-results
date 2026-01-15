#!/usr/bin/env python3
import time
import requests

# Path to Firecracker socket
FC_SOCKET = "/tmp/firecracker.socket"
FC_API = "http://localhost"

# Memory margin the VM should always keep free (in MiB)
FREE_MEMORY_TARGET = 512

# Polling interval
INTERVAL = 5

session = requests.Session()
session.headers.update({"Accept": "application/json", "Content-Type": "application/json"})
adapter = requests.adapters.HTTPAdapter()
session.mount("http+unix://", adapter)

def fc_get(path):
    return session.get(f"http+unix://{FC_SOCKET}{path}").json()

def fc_patch(path, data):
    session.patch(f"http+unix://{FC_SOCKET}{path}", json=data)

def main():
    while True:
        try:
            stats = fc_get("/balloon/statistics")
            current_target = fc_get("/balloon")["amount_mib"]

            free_memory = stats["free_memory"]
            balloon_size = stats["actual_mib"]

            print(f"[VM free={free_memory} MiB | balloon={balloon_size} MiB | target={current_target} MiB]")

            if free_memory > FREE_MEMORY_TARGET + 64:
                # Guest has plenty → inflate to reclaim memory
                new_target = current_target + (free_memory - FREE_MEMORY_TARGET)
                print(f"Inflating balloon → {new_target} MiB")
                fc_patch("/balloon", {"amount_mib": int(new_target)})

            elif free_memory < FREE_MEMORY_TARGET - 64:
                # Guest is starved → deflate balloon and return memory
                new_target = max(0, current_target - (FREE_MEMORY_TARGET - free_memory))
                print(f"Deflating balloon → {new_target} MiB")
                fc_patch("/balloon", {"amount_mib": int(new_target)})

        except Exception as e:
            print(f"Error: {e}")

        time.sleep(INTERVAL)

if __name__ == "__main__":
    main()
