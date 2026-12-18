# SOL cross-cloud DR network automation

**Azure DR and native replication** — Follow [the deployment order](DR-RECOVERY.md) first. The app uses the existing soldeskadmin login and checks replication before deployment. The older notes below are for background only.

## Scope

- Azure DR application deployment installs and enables Tailscale, enrolls the VM via its existing user-assigned managed identity, persists IPv4 forwarding, accepts AWS subnet routes, advertises the Azure DB subnet, and verifies the current RDS IP via tailscale0/TCP 3306.
- The Azure app deployment installs `sol-azure-local-routing.service`. Rule 2490 sends only `10.20.21.0/24` to table main, before Tailscale table 52; the service reapplies it after reboot and verifies the primary NIC. Existing identical rules are reused; conflicting rules are rejected. AWS route acceptance stays enabled.
- Azure infrastructure Plan/Apply resolves the live RDS endpoint (sol-rds-mysql, NORMAL state). During a first build with no RDS, the four RDS-specific UDR/NSG resources are deferred. Existing routes will not be removed on normal Apply just because RDS is absent.
- After successful AWS Infrastructure Apply and subsequent CD steps, the Azure workflow is invoked as sync-rds. It plans and applies only the existing RDS UDR/NSG resources, with saved-plan protection against unrelated changes, replacement or deletion. Manual sync-rds-plan and sync-rds are also available.
- AWS service DNS Plan/Apply resolves SOL-DR-gw-pip and the current CloudFront Terraform outputs. No static IP fallback; DNS destroy does not require Azure to exist. Manual dns-plan/dns-apply do not initialize databases or apply other infrastructure stages.
- The previous persistent Key Vault network patch is already present: Azure infrastructure Apply registers the APP subnet; Destroy removes only that rule; the VM deployment now verifies the rule and service endpoint.
- No database re-seeding, promotion, failback, DNS failover test, or automatic ongoing RDS Multi-AZ IP-change polling is included. These operations require separate verification and authorization.

## One-time prerequisites

1. Configure the existing Tailscale tailnet's dedicated Azure router tag (default `tag:sol-azure-dr`). Create a tagged, reusable, pre-approved, non-ephemeral auth key; save its **raw value** in the persistent Key Vault `sol-dr-kv` as `sol-dr-tailscale-auth-key`. Do not commit the key or put it in Terraform variables. The VM's existing user-assigned identity must be allowed to get that secret. Use an already allowed admin workstation to provision it (the vault firewall remains Deny).
2. Approve the Azure subnet route `10.20.21.0/24` in Tailscale or configure the existing tailnet policy's autoApprovers.routes to approve it for `tag:sol-azure-dr`. Merge the rule into, not replace, existing access policy. Existing tagged routers must have the configured tag; deployment deliberately refuses to force re-authenticate a different node. Optional GitHub repository variables: `AZURE_DR_TAILSCALE_TAG` and `AZURE_DR_TAILSCALE_ROUTES` for approved project routes including the DB subnet.
3. An online AWS-side subnet router must advertise the RDS subnets `10.10.21.0/24` and `10.10.22.0/24` (or appropriate covering routes); Tailscale route approvals, grants/ACLs, forwarding, AWS SG/NACL and return routing must already allow the connection. The AWS Bastion module now provisions its Tailscale router using a separate reusable tagged auth key in AWS Secrets Manager (`soldesk/tailscale/aws-router-auth-key`). Verify the service and route approvals before deploying the Azure app. Ensure the Tailscale key has not expired/revoked; rotate it in Key Vault as needed.
4. Keep existing GitHub AWS/Azure OIDC configuration, remote states and variables. The AWS role must read RDS, SSM failover state, CloudFront state and manage DNS. Azure identity must read public IP, Key Vault network config, subnet, and manage existing Terraform network resources/state; verify both workflow trust configurations. Old IP variables AWS_RDS_PRIVATE_IP and AZURE_GATEWAY_PUBLIC_IP are no longer used by these workflows.
5. Ensure AWS database state is NORMAL and backups/replication are checked before production changes. Do not run these operations concurrently with destroy, failover or failback.

## Apply on already deployed infrastructure

Temporarily pause automatic deployment flags (AWS_AUTO_DEPLOY and AZURE_AUTO_DEPLOY) before merging. Apply the patch to the exact ZIP's source revision, run Terraform fmt/validate and review CI output. From Actions on main:

1. Azure Infrastructure CI/CD: sync-rds-plan. Verify only the 4 allowed RDS-specific address changes (or no changes), pointing to the live RDS /32. Then sync-rds.
2. AWS Infrastructure CI/CD: dns-plan. Review Route 53 health records and secondary A record. Then dns-apply. If record state ownership is missing, use existing DNS Import workflow check/import-dns only for valid existing unmanaged records; do not import anew automatically.
3. Azure DR Application Deployment: choose the ECR tag available for both WEB and WAS. Confirm authentication, local routing and RDS TCP proof. For the local routing change alone, only this application workflow needs to run; no Terraform Apply or VM replacement is required. If Key Vault ACL verification fails, review an Azure Infrastructure CI/CD Plan, then Apply to register the subnet before retrying.
4. DR Readiness Check and verify the actual DB-dependent API and replication separately. A green gateway or TCP probe is not proof of replication.
5. Restore previous auto-deployment settings once verified.

## Full daily rebuild (both clouds destroyed)

1. Azure Infrastructure CI/CD: apply (RDS absence is expected; the four RDS-specific resources may be deferred).
2. AWS Infrastructure CI/CD: apply (enable existing Argo CD bootstrap for normal full deployment). Live Azure public IP used during service DNS stage. After successful CD, sync-azure-rds calls Azure's targeted sync automatically. If AWS CD fails AFTER Terraform Apply, fix it and use manual sync-rds-plan/sync-rds as needed. If bootstrap is disabled or DNS stage is incomplete, use dns-plan/dns-apply once CloudFront and managed DNS prerequisites exist.
3. After sync-rds, prepare-dr reconciles the current routers and checks subnet delivery, SG and TCP. Merge the documented Tailscale policy once, outside Terraform.
4. Confirm replication before deploying the Azure app. Use bootstrap-empty manually unless AZURE_DR_BOOTSTRAP_EMPTY is enabled. Then run DR Readiness Check.
5. Destroy with existing approved workflows; service DNS destroy does not query Azure. Persistent vault and auth secret remain, while the APP subnet rule is removed as before.

## Azure local routing verification / rollback

On the Azure VM after deployment (or after a planned reboot):
```bash
systemctl is-enabled sol-azure-local-routing.service
systemctl status sol-azure-local-routing.service --no-pager
/usr/local/sbin/sol-azure-local-routing verify
ip -4 rule show
ip -4 route get 10.20.21.4
ip -4 route show table 52
```
`10.20.21.4` is a representative address for a route lookup, not a fixed MySQL IP requirement. Check the actual Azure MySQL FQDN and application DB connectivity separately. If priority 2490 contains a different rule, inspect it rather than removing it automatically. Do not disable accepted routes: AWS DB routing depends on them.

To roll back this local routing feature only, revert the source change, disable the unit on the existing VM, and remove only its exact rule (if present):
```bash
systemctl disable --now sol-azure-local-routing.service
ip -4 rule del priority 2490 to 10.20.21.0/24 lookup main
rm -f /etc/systemd/system/sol-azure-local-routing.service /usr/local/sbin/sol-azure-local-routing
systemctl daemon-reload
```
Removing the rule can reintroduce the original Azure DB outage. Roll back only in a maintenance window after checking for competing routes.

## Local validation

From repository root:
```bash
terraform -chdir=infra/azure fmt -check -recursive
terraform -chdir=infra/azure init -backend=false -input=false
terraform -chdir=infra/azure validate
python3 -m unittest discover -s tests -p 'test_*.py'
```

New unit checks mock cloud APIs and verify live IP discovery, absent and error cases, NORMAL state, incorrect data, plan guard, DNS deletion protection and route validation. Real provider behavior, OIDC, actual Tailscale policy, DNS propagation and MySQL connectivity need the Actions plans and live checks.
