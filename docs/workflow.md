# OCI Terraform Workflow

This runbook covers the normal OCI Terraform workflow and the teardown path to
use when state is stale or partially corrupted.

## 1. Refresh OCI Session

The provider and OCI backend use the `tlbb` profile with security-token
authentication.

```bash
oci session authenticate --region ap-chuncheon-1 --profile-name tlbb
oci session validate --profile tlbb
```

OCI CLI calls with this profile also need `--auth security_token`:

```bash
oci os ns get --profile tlbb --auth security_token
```

## 2. Check `terraform.tfvars`

Before planning, confirm that `terraform.tfvars` contains the required root
variables:

- `tenancy_ocid`
- `compartment_ocid`
- `region`
- `oci_config_profile`
- `oci_auth = "SecurityToken"`
- `allowed_source_cidrs`
- `nginx_reverse_proxies`
- `ssh_public_key`

Each `nginx_reverse_proxies` entry must include:

- `listen_port`
- `upstream_host`
- `upstream_ip`
- `upstream_port`

The stack supports both the legacy 4-node proxy layout and the consolidated 1-node Always Free bot host + Tailscale exit node layout (strictly `<= 4 OCPU / 24 GB RAM / 200 GB boot volume`):

- Consolidated 1-node layout (`mud-proxy-04` / `oci-kr-exit-04`):
  - `instance_numbers = [4]`
  - `exit_node_instance_numbers = [4]`
  - `ocpu_per_instance = 4`
  - `memory_gb_per_instance = 24`
  - `boot_volume_gb = 200`
  - `nginx_reverse_proxies = []` (removes legacy `:8888/:8868/:8828` proxy NSG rules while keeping `exit_node` NSG `EGRESS all` + `UDP 41641` and `ssh_ingress`)
- Note: `metadata["user_data"]` and `source_details[0].boot_volume_size_in_gbs` are in `lifecycle.ignore_changes` on `oci_core_instance.mud_proxy` so toggling `nginx_reverse_proxies` or resizing boot volume via `oci bv boot-volume update` + `growpart`/`resize2fs` does not ForceNew-replace the instance.

If the workstation public IP changed, get the current IP:

```bash
curl -fsS https://ifconfig.me/ip
```

Then update `allowed_source_cidrs` in `terraform.tfvars`:

```hcl
allowed_source_cidrs = ["<ip>/32"]
```

## 3. Bootstrap Remote State

Run this only when the OCI Object Storage state bucket and IAM policy do not
exist yet.

```bash
terraform -chdir=bootstrap init
terraform -chdir=bootstrap fmt -check -diff
terraform -chdir=bootstrap validate
terraform -chdir=bootstrap plan
terraform -chdir=bootstrap apply
```

After bootstrap, print the backend snippet:

```bash
terraform -chdir=bootstrap output backend_snippet
```

## 4. Confirm Backend Configuration

Confirm `backend.tf` contains the bootstrap output values.

Current expected backend values:

- `auth = "SecurityToken"`
- `config_file_profile = "tlbb"`
- `region = "ap-chuncheon-1"`
- `namespace = "axg4yq5nfjj2"`
- `bucket = "tlbb-terraform-state"`
- `key = "terraform.tfstate"`

## 5. Initialize Root Stack

Initialize the root stack or migrate local state to the OCI backend:

```bash
terraform init -migrate-state
```

If backend config did not change, this is enough:

```bash
terraform init
```

## 6. Guarded Validate, Plan & Apply (`tf-op`)

Prefer the repo-local `tf-op` wrapper over raw `terraform apply`/`destroy`:

```bash
terraform fmt -check -diff -recursive
terraform validate -no-color
bash -n .codex/skills/tf-op/scripts/tf_runner.sh
bash .codex/skills/tf-op/tests/tf_runner_test.sh

bash .codex/skills/tf-op/scripts/tf_runner.sh init --repo . --workspace default
bash .codex/skills/tf-op/scripts/tf_runner.sh plan --repo . --workspace default
# Review the returned plan_id and redacted review.txt, then apply the exact plan:
bash .codex/skills/tf-op/scripts/tf_runner.sh apply \
  --repo . --workspace default \
  --plan-id "$PLAN_ID" --approve "$PLAN_ID" [--allow-destructive "$PLAN_ID"]
```

Before applying, confirm these guardrails:

- NSG ingress does not include unrestricted SSH or proxy access.
- Total A1 OCPUs are `<= 4`.
- Total A1 memory is `<= 24 GB`.
- Total boot volume storage is `<= 200 GB`.
- `oci_core_instance.mud_proxy["4"]` has `replace = 0` so Tailscale exit-node state (`/var/lib/tailscale`) and SSH host keys remain intact.

## 8. Graceful Destroy

Use a saved destroy plan so the apply matches the reviewed plan exactly.

```bash
mkdir -p state-backups
terraform state pull > "state-backups/root-$(date +%Y%m%d-%H%M%S).tfstate.json"

terraform init
terraform fmt -check -diff
terraform validate
terraform plan -destroy -var-file=terraform.tfvars -out=destroy.tfplan
terraform apply -input=false destroy.tfplan
rm -f destroy.tfplan
```

Verify the root stack is empty:

```bash
terraform state list
terraform plan -destroy -var-file=terraform.tfvars -detailed-exitcode
```

Expected result:

- `terraform state list` prints no managed resources.
- The destroy plan exits `0` and reports `No changes. No objects need to be destroyed.`

This only destroys the root stack resources. It does not destroy the bootstrap
state bucket or IAM policy.

## 9. State Repair During Destroy

If `terraform plan -destroy` shows the same OCI ID under more than one Terraform
address, repair state before applying. Do not delete the real OCI object twice.

Inspect the suspicious addresses:

```bash
terraform state show '<address-1>'
terraform state show '<address-2>'
```

If both addresses point to the same `id`, keep the address that matches the
current configuration and remove only the stale duplicate address from state:

```bash
terraform state rm '<stale-duplicate-address>'
```

Then save another backup and re-run the destroy plan:

```bash
terraform state pull > "state-backups/root-$(date +%Y%m%d-%H%M%S)-after-state-rm.tfstate.json"
terraform plan -destroy -var-file=terraform.tfvars -out=destroy.tfplan
terraform apply -input=false destroy.tfplan
```

For the duplicate NSG rule corruption seen in this stack, the stale addresses
were old `mud_ingress` port `22` entries. The real SSH rules remained managed by
`ssh_ingress`.
