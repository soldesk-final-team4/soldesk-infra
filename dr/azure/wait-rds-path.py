#!/usr/bin/env python3
"""Wait for the Azure VM's Tailscale route and RDS TCP path to converge."""
import argparse
import ipaddress
import socket
import subprocess
import sys
import time

NETWORKS = ("10.10.21.0/24", "10.10.22.0/24")
WAIT_SECONDS = 300
INTERVAL_SECONDS = 15


def validate_ip(value):
    ip = ipaddress.IPv4Address(value)
    if not any(ip in ipaddress.IPv4Network(cidr) for cidr in NETWORKS):
        raise ValueError("Invalid SOL RDS private IPv4")
    return str(ip)


def probe(ip, deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return "ROUTE_PENDING"
    try:
        result = subprocess.run(
            ["ip", "-4", "route", "get", ip],
            capture_output=True, text=True, timeout=min(3, remaining),
        )
    except (OSError, subprocess.TimeoutExpired):
        return "ROUTE_PENDING"
    fields = result.stdout.split()
    if (result.returncode != 0 or "dev" not in fields
            or fields.index("dev") + 1 >= len(fields)
            or fields[fields.index("dev") + 1] != "tailscale0"):
        return "ROUTE_PENDING"
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return "TCP_PENDING"
    try:
        with socket.create_connection((ip, 3306), timeout=min(5, remaining)):
            return "PASS"
    except OSError:
        return "TCP_PENDING"


def wait(ip):
    ip = validate_ip(ip)
    deadline = time.monotonic() + WAIT_SECONDS
    attempt = 0
    while time.monotonic() < deadline:
        attempt += 1
        status = probe(ip, deadline)
        print(f"SOL_DR_RDS_WAIT attempt={attempt} status={status}", flush=True)
        if status == "PASS":
            print("SOL_DR_TAILSCALE_RDS_TCP_SUCCESS", flush=True)
            return True
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(INTERVAL_SECONDS, remaining))
    print("SOL_DR_TAILSCALE_RDS_TCP_FAILED", flush=True)
    print("RDS path did not become ready within 300s. "
          "Check current peer, route approvals, stale /32 routes, ACL, RDS SG and MySQL port.",
          file=sys.stderr)
    return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("rds_ip")
    args = parser.parse_args()
    try:
        return 0 if wait(args.rds_ip) else 1
    except ValueError:
        print("Invalid SOL RDS private IPv4", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
