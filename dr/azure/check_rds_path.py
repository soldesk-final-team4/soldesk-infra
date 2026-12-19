#!/usr/bin/env python3
"""Read-only SOL RDS path check. No DB credentials or third-party Python packages."""
import argparse
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.request

NETWORKS = ("10.10.21.0/24", "10.10.22.0/24")
REGION = "ap-northeast-2"
SUB = "06163644-fc25-4087-9e04-29dcb55e1d92"

# The script executes on the two named machines. Only a compact allowlist of
# fields leaves each host, never debug prefs, raw peer lists or login URLs.
PROBE = r'''
import json, ipaddress, socket, subprocess, sys
ip=ipaddress.IPv4Address(sys.argv[1])
role=sys.argv[2]
expected=sys.argv[3]
def read(*args):
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              universal_newlines=True, timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""
def obj(*args):
    try:
        return json.loads(read(*args)) or {}
    except ValueError:
        return {}
s=obj("tailscale", "status", "--json")
p=obj("tailscale","debug","prefs")
me=s.get("Self") or {}
r=read("ip","-4","route","get",str(ip)).split()
def field(key):
    return r[r.index(key)+1] if key in r and r.index(key)+1<len(r) else "-"
def routes(peer, key):
    return [x for x in (peer.get(key) or []) if x in ("10.10.21.0/24","10.10.22.0/24")]
def covering(peer, key):
    for x in peer.get(key) or []:
        n=ipaddress.ip_network(x,strict=False)
        if n.version==4 and ip in n:
            yield n.prefixlen
out=dict(state=s.get("BackendState","Unavailable"), online=me.get("Online"), node=me.get("ID",""),
         dev=field("dev"), table=field("table"), forwarding=read("sysctl","-n","net.ipv4.ip_forward").strip()=="1")
if role=="aws":
    out.update(tag="tag:sol-aws-router" in (me.get("Tags") or []),
               adv=routes(p,"AdvertiseRoutes"), allowed=routes(me,"AllowedIPs"),
               snat=p.get("NoSNAT")==False if "NoSNAT" in p else None,
               service=read("systemctl","is-active","sol-aws-tailscale.timer").strip())
else:
    peers=list((s.get("Peer") or {}).values())
    matches=[v for v in peers if (v.get("ID")==expected if expected!="-" else
             "tag:sol-aws-router" in (v.get("Tags") or []) and v.get("Online"))]
    peer=matches[0] if len(matches)==1 else {}
    candidates=[(width,v.get("ID"),v.get("Online")) for v in peers
                for width in covering(v,"PrimaryRoutes")]
    # On older clients AllowedIPs may be the only available evidence.
    if not candidates:
        candidates=[(width,v.get("ID"),v.get("Online")) for v in peers
                    for width in covering(v,"AllowedIPs")]
    best=max((x[0] for x in candidates), default=-1)
    winners=[x for x in candidates if x[0]==best]
    out.update(accept=p.get("RouteAll"), matches=len(matches), peer_online=peer.get("Online"),
               received=sorted(set(routes(peer,"AllowedIPs")+routes(peer,"PrimaryRoutes"))),
               winner=("none" if not winners else "ambiguous" if len(winners)>1 else
                       "offline" if not winners[0][2] else "expected" if winners[0][1]==peer.get("ID")
                       else "other"), width=best)
out["tcp"]="SKIPPED"
if out["dev"]!="-" and (out["dev"]=="tailscale0")== (role=="azure"):
    try:
        with socket.create_connection((str(ip),3306),timeout=6):
            out["tcp"]="PASS"
    except socket.timeout:
        out["tcp"]="TIMEOUT"
    except OSError as e:
        out["tcp"]="ERR_"+str(e.errno)
print("SOL_PATH="+json.dumps(out,separators=(",",":")))
'''


def validate_ip(address):
    ip = ipaddress.IPv4Address(address)
    if not any(ip in ipaddress.ip_network(c) for c in NETWORKS):
        raise ValueError("Unexpected RDS address")
    return str(ip)


def payload(role, ip, node):
    if role not in ("aws", "azure") or not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", node):
        raise ValueError("Invalid machine identifier")
    return ("#!/bin/bash\nset -eu\npython3 - " + validate_ip(ip) + " " + role + " " + node
            + " <<'PY'\n" + PROBE + "\nPY\n")


def cli(*args):
    result = subprocess.run([*args, "--output", "json"], capture_output=True, text=True, timeout=210)
    if result.returncode:
        # Avoid printing command arguments and provider output.
        if "InvocationDoesNotExist" in result.stderr:
            raise LookupError()
        raise RuntimeError(" ".join(args[:3]) + " failed. Check CLI login and permissions.")
    return json.loads(result.stdout)


def decode(text):
    values = re.findall(r"(?m)^SOL_PATH=(\{[^\n]+\})\r?$", text)
    if len(values) != 1:
        raise RuntimeError("Probe did not return a report. Check agent and python3.")
    return json.loads(values[0])


def aws_probe(instance, ip):
    cmd = cli("aws", "ssm", "send-command", "--instance-ids", instance, "--document-name",
              "AWS-RunShellScript", "--parameters", json.dumps({"commands": [payload("aws", ip, "-")]}))
    for _ in range(45):
        time.sleep(2)
        try:
            res = cli("aws", "ssm", "get-command-invocation", "--command-id",
                      cmd["Command"]["CommandId"], "--instance-id", instance)
        except LookupError:
            continue
        if res["Status"] == "Success":
            return decode(res["StandardOutputContent"])
        if res["Status"] not in ("Delayed", "Pending", "InProgress"):
            break
    raise RuntimeError("AWS SSM probe failed or timed out")


def azure_probe(ip, node):
    if cli("az", "account", "show")["id"] != SUB:
        raise RuntimeError("Unexpected Azure subscription")
    response = cli("az", "vm", "run-command", "invoke", "-g", "soldesk-rg", "-n", "SOL-DR-app-vm",
                   "--command-id", "RunShellScript", "--scripts", payload("azure", ip, node))
    return decode("\n".join(x["message"] for x in response["value"]))


def sg_match(groups, bastion):
    sources = {g["GroupId"] for g in bastion["SecurityGroups"]}
    ip = ipaddress.ip_address(bastion["PrivateIpAddress"])
    matches = set()
    for group in groups:
        for rule in group.get("IpPermissions", []):
            proto = rule.get("IpProtocol")
            if proto != "-1" and not (proto in ("tcp", "6") and rule["FromPort"] <= 3306 <= rule["ToPort"]):
                continue
            if any(pair.get("GroupId") in sources for pair in rule.get("UserIdGroupPairs", [])):
                matches.add("BASTION_SG")
            for entry in rule.get("IpRanges", []):
                if ip in ipaddress.ip_network(entry["CidrIp"]):
                    matches.add("PUBLIC_WARNING" if entry["CidrIp"] == "0.0.0.0/0" else "CIDR")
            if rule.get("PrefixListIds"):
                matches.add("PREFIX_LIST_UNVERIFIED")
    return sorted(matches)


def approvals(node):
    token = os.environ.get("TS_ROUTES_READ_TOKEN")
    if not token or not node or not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", node):
        return None
    request = urllib.request.Request("https://api.tailscale.com/api/v2/device/" + node + "/routes",
                                     headers={"Authorization": "Bearer " + token})
    try:
        with urllib.request.urlopen(request, timeout=12) as response:
            return set(json.load(response)["enabledRoutes"] or [])
    except (OSError, KeyError, ValueError):
        print("TS_API=UNAVAILABLE (check device route read permission)")
        return None


def present_aws(a, approved):
    print("AWS_NODE={} state={} online={} expected_tag={} timer={}".format(
        a["node"] or "-", a["state"], a["online"], a["tag"], a["service"]))
    for cidr in NETWORKS:
        status = ("ENABLED" if cidr in approved else "NOT_ENABLED") if approved is not None else (
            "ALLOWED_IP_OBSERVED" if cidr in a["allowed"] else "UNVERIFIED")
        print(f"AWS_ROUTE={cidr} advertised={cidr in a['adv']} approval={status}")
    print("AWS_FORWARD={} SNAT={} RDS_DEV={} BASTION_TCP_3306={}".format(
        a["forwarding"], a["snat"], a["dev"], a["tcp"]))
    if a["state"] != "Running" or not a["online"] or not a["node"] or not a["tag"] or not a["forwarding"] or (
            a["snat"] is not True or not set(NETWORKS).issubset(a["adv"])):
        print("ACTION=REPAIR_AWS_ROUTER (check AWS router key, IAM, tag and service)")
        return False
    if approved is not None and not set(NETWORKS).issubset(approved):
        print("ACTION=APPROVE_SUBNET_ROUTES_ON_CURRENT_AWS_NODE")
        return False
    return a["tcp"] == "PASS"


def present_azure(a):
    print("AZURE_ACCEPT={} AWS_PEER_MATCHES={} AWS_PEER_ONLINE={} RECEIVED={}".format(
        a["accept"], a["matches"], a["peer_online"], ",".join(a["received"]) or "-"))
    print("AZURE_DEV={} TABLE={} ROUTER={} PREFIX_LENGTH={} AZURE_TCP_3306={}".format(
        a["dev"], a["table"], a["winner"], a["width"], a["tcp"]))
    if a["state"] != "Running" or not a["online"] or a["accept"] is not True:
        print("ACTION=CHECK_AZURE_LOGIN_AND_ACCEPT_ROUTES")
    elif a["matches"] != 1 or not a["peer_online"]:
        print("ACTION=CHECK_CURRENT_AWS_PEER_AND_TAILNET_ACCESS")
    elif a["winner"] in ("offline", "other", "ambiguous"):
        print("ACTION=CHECK_COMPETING_ROUTES_INCLUDING_OLD_HOST_ROUTES")
    elif not set(NETWORKS).issubset(a["received"]):
        print("ACTION=CHECK_SUBNET_APPROVAL_AND_TAILNET_GRANTS")
    elif a["dev"] != "tailscale0" or a["winner"] != "expected":
        print("ACTION=CHECK_AZURE_ROUTE_SELECTION")
    elif a["tcp"] != "PASS":
        print("ACTION=CHECK_TCP_3306_GRANT_FORWARDING_SNAT_AND_AWS_FILTERS")
    else:
        return True
    return False


def discover():
    if cli("aws", "sts", "get-caller-identity")["Account"] != "350353785437":
        raise RuntimeError("Unexpected AWS account")
    db, = cli("aws", "rds", "describe-db-instances",
              "--db-instance-identifier", "sol-rds-mysql")["DBInstances"]
    if db["DBInstanceStatus"] != "available" or db["Endpoint"]["Port"] != 3306:
        raise RuntimeError("RDS not available on port 3306")
    ip, = {x[4][0] for x in socket.getaddrinfo(db["Endpoint"]["Address"], 3306, socket.AF_INET)}
    bastion, = cli("aws", "ec2", "describe-instances", "--filters",
                   "Name=tag:Name,Values=SOL-bastion-EC2", "Name=instance-state-name,Values=running",
                   "Name=vpc-id,Values=" + db["DBSubnetGroup"]["VpcId"],
                   "--query", "Reservations[].Instances[]")
    groups = [g["VpcSecurityGroupId"] for g in db["VpcSecurityGroups"] if g["Status"] == "active"]
    if not groups:
        raise RuntimeError("No active RDS security groups")
    return validate_ip(ip), bastion, groups


def main():
    parser = argparse.ArgumentParser()
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--aws-only", action="store_true")
    scope.add_argument("--azure-only", metavar="RDS_IP")
    parser.add_argument("--router-id", default="-")
    args = parser.parse_args()
    os.environ.update(AWS_REGION=REGION, AWS_DEFAULT_REGION=REGION, AWS_PAGER="")
    node = args.router_id
    approved = None
    ok = True
    if not args.azure_only:
        ip, bastion, groups = discover()
        print("RDS_IP={} BASTION={} PRIVATE_IP={} BASTION_SGS={}".format(
            ip, bastion["InstanceId"], bastion["PrivateIpAddress"],
            ",".join(g["GroupId"] for g in bastion["SecurityGroups"])), flush=True)
        try:
            a = aws_probe(bastion["InstanceId"], ip)
            node = a["node"] or "-"
            approved = approvals(node)
            ok = present_aws(a, approved)
            if args.aws_only and approved is None and not set(NETWORKS).issubset(a["allowed"]):
                print("ACTION=CONFIRM_APPROVAL_IN_TAILSCALE_MACHINES")
                ok = False
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            print("AWS_PROBE=UNAVAILABLE (check SSM permissions, agent and python3)")
            ok = False
    else:
        ip = validate_ip(args.azure_only)
    if not args.aws_only:
        try:
            ok = present_azure(azure_probe(ip, node)) and ok
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            print("AZURE_PROBE=UNAVAILABLE (check subscription, login and VM Run Command)")
            ok = False
    if not args.azure_only:
        rules = cli("aws", "ec2", "describe-security-groups", "--group-ids", *groups)["SecurityGroups"]
        matches = sg_match(rules, bastion)
        print("RDS_SGS={} INBOUND_3306_FROM_SNAT={}".format(
            ",".join(groups), ",".join(matches) or "NO_MATCH"))
        if "BASTION_SG" not in matches:
            print("ACTION=REVIEW_TERRAFORM_rds_from_bastion_AND_APPLIED_SGS")
            ok = False
        if "PUBLIC_WARNING" in matches:
            print("ACTION=REVIEW_PUBLIC_MYSQL_INGRESS")
            ok = False
    print("SOL_PATH_CHECK=" + ("PASS" if ok else "REVIEW"))
    return 0 if ok else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except RuntimeError as exc:
        sys.exit(str(exc))
    except (OSError, LookupError, TypeError, ValueError, subprocess.TimeoutExpired) as exc:
        sys.exit("Check CLI access, RDS DNS, unique bastion and provider response: " + type(exc).__name__)
