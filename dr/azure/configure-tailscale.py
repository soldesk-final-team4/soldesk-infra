#!/usr/bin/env python3
"""Enroll the Azure DR router using its managed identity, never a CI plaintext key."""
import ipaddress
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request


def validate_routes(value):
    networks = [ipaddress.IPv4Network(item.strip(), strict=True) for item in value.split(",")]
    azure = ipaddress.IPv4Network("10.20.0.0/16")
    db = ipaddress.IPv4Network("10.20.21.0/24")
    if (not networks or len(set(networks)) != len(networks)
            or not all(n.subnet_of(azure) for n in networks)
            or not any(db.subnet_of(n) for n in networks)):
        raise ValueError("Routes must be project Azure subnets and include the Azure DB subnet")
    return ",".join(str(network) for network in networks)


def get_key(vault, client_id):
    query = urllib.parse.urlencode({
        "api-version": "2018-02-01",
        "resource": "https://vault.azure.net",
        "client_id": client_id,
    })
    # Never send IMDS requests through a proxy.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    request = urllib.request.Request(
        "http://169.254.169.254/metadata/identity/oauth2/token?" + query,
        headers={"Metadata": "true"},
    )
    with opener.open(request, timeout=15) as response:
        token = json.load(response)["access_token"]
    request = urllib.request.Request(
        f"https://{vault}.vault.azure.net/secrets/sol-dr-tailscale-auth-key?api-version=7.4",
        headers={"Authorization": "Bearer " + token},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        key = json.load(response)["value"].strip()
    if not re.fullmatch(r"tskey-auth-[A-Za-z0-9_-]+", key):
        raise ValueError("Invalid Tailscale auth key format")
    return key


def status():
    # NeedsLogin may return nonzero yet still provide a valid JSON status.
    result = subprocess.run(["tailscale", "status", "--json"], capture_output=True,
                            text=True, timeout=15)
    return json.loads(result.stdout)


def quiet_command(args):
    # Avoid printing an auth URL, key, or raw command output in Run Command.
    result = subprocess.run(args, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, timeout=120)
    if result.returncode:
        raise RuntimeError("Tailscale CLI command failed")


def main():
    vault, client_id, route_value, expected_tag = sys.argv[1:5]
    if not re.fullmatch(r"[A-Za-z0-9-]{3,24}", vault):
        raise ValueError("Invalid vault name")
    if not re.fullmatch(r"[0-9a-fA-F-]{36}", client_id):
        raise ValueError("Invalid identity client ID")
    if not re.fullmatch(r"tag:[a-zA-Z0-9_-]+", expected_tag):
        raise ValueError("Invalid expected tailnet tag")
    routes = validate_routes(route_value)
    current = None
    for _ in range(10):
        try:
            current = status()
            if current.get("BackendState") not in (None, "NoState", "Starting"):
                break
        except (ValueError, subprocess.TimeoutExpired):
            pass
        time.sleep(2)
    if current is None:
        raise RuntimeError("tailscaled status unavailable")
    state = current.get("BackendState")
    flags = ["--accept-routes=true", "--accept-dns=false", "--snat-subnet-routes=true", f"--advertise-routes={routes}"]
    if state in ("Running", "Stopped"):
        # A previously enrolled router is reused; don't force reauth or overwrite
        # unrelated settings. Azure MySQL accepts the APP subnet source.
        if expected_tag not in ((current.get("Self") or {}).get("Tags") or []):
            raise RuntimeError("Existing node does not have the expected tailnet tag")
        if state == "Stopped":
            quiet_command(["tailscale", "up", "--timeout=90s", *flags])
        else:
            quiet_command(["tailscale", "set", *flags])
    elif state in ("NeedsLogin", "NoState"):
        # Key lives only in a root-only temporary file; CLI takes a file reference.
        # No auth key in Terraform state, GitHub/Run Command arguments, or log output.
        key = get_key(vault, client_id)
        with tempfile.TemporaryDirectory(prefix="sol-ts-", dir="/run") as directory:
            path = os.path.join(directory, "auth-key")
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as stream:
                stream.write(key)
            quiet_command(["tailscale", "up", f"--auth-key=file:{path}",
                           "--hostname=sol-dr-app-vm", "--timeout=90s", *flags])
    else:
        raise RuntimeError("Tailscale not ready, or device approval/authorization is pending")
    current = status()
    if (current.get("BackendState") != "Running" or
            expected_tag not in ((current.get("Self") or {}).get("Tags") or []) or
            not current.get("TailscaleIPs")):
        raise RuntimeError("Tailnet enrollment/tag verification failed")
    print("SOL_DR_TAILSCALE_AUTH_SUCCESS")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # No raw exception text, URLs, credentials, stdout or stderr in managed logs.
        print(f"SOL_DR_TAILSCALE_AUTH_FAILED: {type(exc).__name__}; "
              "verify the Key Vault secret, Managed Identity, expected tag and tailnet approval.",
              file=sys.stderr)
        sys.exit(1)
