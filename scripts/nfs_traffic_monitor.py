#!/usr/bin/env python3
"""
Script de monitoring avancé du trafic NFS avec visualisation
Utilise bpftrace/eBPF ou nfstrace pour un tracking précis
"""

import subprocess
import time
import sys
import os
import argparse
from datetime import datetime
from collections import deque

class NFSTrafficMonitor:
    def __init__(self, nfs_server, mount_point="/mnt/sdb/shared", interval=5, log_file=None):
        self.nfs_server = nfs_server
        self.mount_point = mount_point
        self.interval = interval
        self.log_file = log_file or f"/tmp/nfs_traffic_{datetime.now().strftime('%Y%m%d_%H%M%S')}.csv"
        
        self.nfs_ip = self._resolve_ip()
        self.interface = self._get_interface()
        
        # Historique pour le calcul des taux
        self.history = deque(maxlen=60)  # Garder 1 minute d'historique
        
        # Compteurs cumulatifs
        self.total_tx_bytes = 0
        self.total_rx_bytes = 0
        
        print(f"=== NFS Traffic Monitor ===")
        print(f"Server: {self.nfs_server} ({self.nfs_ip})")
        print(f"Mount point: {self.mount_point}")
        print(f"Interface: {self.interface}")
        print(f"Interval: {self.interval}s")
        print(f"Log file: {self.log_file}")
        print()
    
    def _resolve_ip(self):
        """Résoudre l'IP du serveur NFS"""
        try:
            result = subprocess.run(
                ['getent', 'hosts', self.nfs_server],
                capture_output=True, text=True, check=True
            )
            ip = result.stdout.split()[0]
            return ip
        except subprocess.CalledProcessError:
            print(f"Error: Cannot resolve IP for {self.nfs_server}")
            sys.exit(1)
    
    def _get_interface(self):
        """Déterminer l'interface réseau utilisée"""
        try:
            result = subprocess.run(
                ['ip', 'route', 'get', self.nfs_ip],
                capture_output=True, text=True, check=True
            )
            for part in result.stdout.split():
                if part == 'dev':
                    idx = result.stdout.split().index('dev')
                    return result.stdout.split()[idx + 1]
        except (subprocess.CalledProcessError, IndexError):
            print("Error: Cannot determine network interface")
            sys.exit(1)
    
    def _setup_iptables_counters(self):
        """Configurer les compteurs iptables pour un tracking précis"""
        print("Setting up iptables counters...")
        try:
            # Supprimer les règles existantes si présentes
            subprocess.run(['sudo', 'iptables', '-D', 'OUTPUT', '-d', self.nfs_ip, '-j', 'ACCEPT'],
                         stderr=subprocess.DEVNULL)
            subprocess.run(['sudo', 'iptables', '-D', 'INPUT', '-s', self.nfs_ip, '-j', 'ACCEPT'],
                         stderr=subprocess.DEVNULL)
            
            # Ajouter les règles de comptage
            subprocess.run(['sudo', 'iptables', '-I', 'OUTPUT', '-d', self.nfs_ip, '-j', 'ACCEPT'],
                         check=True, stderr=subprocess.DEVNULL)
            subprocess.run(['sudo', 'iptables', '-I', 'INPUT', '-s', self.nfs_ip, '-j', 'ACCEPT'],
                         check=True, stderr=subprocess.DEVNULL)
            print("✓ iptables counters configured")
            return True
        except subprocess.CalledProcessError as e:
            print(f"Warning: Could not setup iptables counters: {e}")
            print("Falling back to interface statistics")
            return False
    
    def _get_iptables_stats(self):
        """Obtenir les statistiques depuis iptables"""
        try:
            # Trafic sortant (TX)
            result = subprocess.run(
                ['sudo', 'iptables', '-L', 'OUTPUT', '-v', '-n', '-x'],
                capture_output=True, text=True, check=True
            )
            for line in result.stdout.split('\n'):
                if self.nfs_ip in line:
                    parts = line.split()
                    tx_packets = int(parts[0])
                    tx_bytes = int(parts[1])
                    break
            else:
                return None, None, None, None
            
            # Trafic entrant (RX)
            result = subprocess.run(
                ['sudo', 'iptables', '-L', 'INPUT', '-v', '-n', '-x'],
                capture_output=True, text=True, check=True
            )
            for line in result.stdout.split('\n'):
                if self.nfs_ip in line:
                    parts = line.split()
                    rx_packets = int(parts[0])
                    rx_bytes = int(parts[1])
                    return tx_bytes, rx_bytes, tx_packets, rx_packets
            
            return None, None, None, None
        except (subprocess.CalledProcessError, ValueError, IndexError):
            return None, None, None, None
    
    def _get_interface_stats(self):
        """Obtenir les statistiques depuis /proc/net/dev"""
        try:
            with open('/proc/net/dev', 'r') as f:
                for line in f:
                    if self.interface + ':' in line:
                        parts = line.split()
                        rx_bytes = int(parts[1])
                        rx_packets = int(parts[2])
                        tx_bytes = int(parts[9])
                        tx_packets = int(parts[10])
                        return tx_bytes, rx_bytes, tx_packets, rx_packets
        except (FileNotFoundError, ValueError, IndexError):
            pass
        return 0, 0, 0, 0
    
    def _format_bytes(self, bytes_val):
        """Formater les octets en unités lisibles"""
        for unit in ['B', 'KB', 'MB', 'GB', 'TB']:
            if bytes_val < 1024.0:
                return f"{bytes_val:.2f} {unit}"
            bytes_val /= 1024.0
        return f"{bytes_val:.2f} PB"
    
    def _init_log_file(self):
        """Initialiser le fichier de log"""
        with open(self.log_file, 'w') as f:
            f.write("timestamp,tx_bytes,rx_bytes,tx_packets,rx_packets,tx_rate_mbps,rx_rate_mbps\n")
    
    def monitor(self):
        """Boucle principale de monitoring"""
        use_iptables = self._setup_iptables_counters()
        self._init_log_file()
        
        print("\n{:<20} {:>15} {:>15} {:>15} {:>15}".format(
            "Timestamp", "TX Total", "RX Total", "TX Rate", "RX Rate"
        ))
        print("-" * 85)
        
        prev_stats = None
        prev_time = time.time()
        
        try:
            while True:
                current_time = time.time()
                timestamp = datetime.now().strftime('%Y-%m-%d %H:%M:%S')
                
                # Obtenir les statistiques
                if use_iptables:
                    stats = self._get_iptables_stats()
                    if stats[0] is None:
                        stats = self._get_interface_stats()
                else:
                    stats = self._get_interface_stats()
                
                tx_bytes, rx_bytes, tx_packets, rx_packets = stats
                
                # Calculer les taux
                if prev_stats is not None:
                    time_delta = current_time - prev_time
                    tx_delta = tx_bytes - prev_stats[0]
                    rx_delta = rx_bytes - prev_stats[1]
                    
                    tx_rate_mbps = (tx_delta * 8) / (time_delta * 1_000_000)  # Mbps
                    rx_rate_mbps = (rx_delta * 8) / (time_delta * 1_000_000)  # Mbps
                else:
                    tx_rate_mbps = 0
                    rx_rate_mbps = 0
                
                # Affichage
                print("{:<20} {:>15} {:>15} {:>12.2f} Mbps {:>12.2f} Mbps".format(
                    timestamp,
                    self._format_bytes(tx_bytes),
                    self._format_bytes(rx_bytes),
                    tx_rate_mbps,
                    rx_rate_mbps
                ))
                
                # Log
                with open(self.log_file, 'a') as f:
                    f.write(f"{timestamp},{tx_bytes},{rx_bytes},{tx_packets},{rx_packets},"
                           f"{tx_rate_mbps:.2f},{rx_rate_mbps:.2f}\n")
                
                # Sauvegarder pour le prochain cycle
                prev_stats = stats
                prev_time = current_time
                
                # Historique
                self.history.append({
                    'time': current_time,
                    'tx_bytes': tx_bytes,
                    'rx_bytes': rx_bytes,
                    'tx_rate': tx_rate_mbps,
                    'rx_rate': rx_rate_mbps
                })
                
                time.sleep(self.interval)
                
        except KeyboardInterrupt:
            print("\n\nMonitoring stopped by user")
            self._print_summary()
    
    def _print_summary(self):
        """Afficher un résumé des statistiques"""
        if not self.history:
            return
        
        print("\n=== Summary ===")
        
        # Statistiques finales
        last = self.history[-1]
        print(f"Total TX: {self._format_bytes(last['tx_bytes'])}")
        print(f"Total RX: {self._format_bytes(last['rx_bytes'])}")
        print(f"Total: {self._format_bytes(last['tx_bytes'] + last['rx_bytes'])}")
        
        # Moyennes
        avg_tx_rate = sum(h['tx_rate'] for h in self.history) / len(self.history)
        avg_rx_rate = sum(h['rx_rate'] for h in self.history) / len(self.history)
        print(f"\nAverage TX rate: {avg_tx_rate:.2f} Mbps")
        print(f"Average RX rate: {avg_rx_rate:.2f} Mbps")
        
        # Max
        max_tx = max(self.history, key=lambda h: h['tx_rate'])
        max_rx = max(self.history, key=lambda h: h['rx_rate'])
        print(f"\nMax TX rate: {max_tx['tx_rate']:.2f} Mbps")
        print(f"Max RX rate: {max_rx['rx_rate']:.2f} Mbps")
        
        print(f"\nLog file saved to: {self.log_file}")

def main():
    parser = argparse.ArgumentParser(description='Monitor NFS traffic to a remote server')
    parser.add_argument('--server', default='amd011.utah.cloudlab.us',
                       help='NFS server hostname or IP')
    parser.add_argument('--mount', default='/mnt/sdb/shared',
                       help='NFS mount point')
    parser.add_argument('--interval', type=float, default=5.0,
                       help='Sampling interval in seconds')
    parser.add_argument('--log', help='Log file path')
    
    args = parser.parse_args()
    
    monitor = NFSTrafficMonitor(
        nfs_server=args.server,
        mount_point=args.mount,
        interval=args.interval,
        log_file=args.log
    )
    
    monitor.monitor()

if __name__ == '__main__':
    main()
