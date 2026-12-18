"""Validate a targeted Terraform plan before applying it; never print plan contents."""
import ipaddress
import json
import sys

TARGETS = {
    "azurerm_route.aws_rds_live[0]": "address_prefix",
    "azurerm_network_security_rule.db_rds_egress[0]": "destination_address_prefix",
    "azurerm_network_security_rule.db_to_aws_rds[0]": "destination_address_prefix",
    "azurerm_network_security_rule.app_rds_transit[0]": "destination_address_prefix",
}


def check(plan, ip):
    expected = f"{ipaddress.IPv4Address(ip)}/32"
    # Targeted plans intentionally may be incomplete. Validate the actual target
    # values and allowed changes rather than rejecting an incomplete-plan flag.
    if plan.get("errored") or not isinstance(plan.get("resource_changes"), list):
        raise ValueError("Terraform plan is invalid or errored")
    for change in plan.get("resource_changes", []):
        actions = change["change"]["actions"]
        if actions in (["no-op"], ["read"]):
            continue
        if change["address"] not in TARGETS or actions not in (["create"], ["update"]):
            raise ValueError(f"Unexpected resource change: {change['address']} ({','.join(actions)})")
    resources = {
        r["address"]: r["values"] for r in plan.get("planned_values", {})
        .get("root_module", {}).get("resources", [])
        if r["address"] in TARGETS
    }
    for address, field in TARGETS.items():
        if resources.get(address, {}).get(field) != expected:
            raise ValueError(f"Missing or incorrect planned RDS prefix: {address}")


if __name__ == "__main__":
    try:
        check(json.load(sys.stdin), sys.argv[1])
    except (ValueError, KeyError, IndexError, TypeError) as exc:
        print(f"ERROR: RDS sync plan rejected: {exc}", file=sys.stderr)
        sys.exit(1)
    print("RDS sync plan allowlist: PASS")
