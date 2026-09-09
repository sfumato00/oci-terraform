---
name: tf-op
description: Safely initialize, validate, plan, review, and apply a Terraform root with saved-plan, workspace, and destructive-change guards. Use for Terraform execution or deployment requests; do not use for destroy-only plans or Terraform state surgery.
---

# Terraform Operations

Use this skill for normal Terraform plan-and-apply work. It does not authorize an apply, create a workspace, or broaden the user's requested infrastructure scope.

Resolve `<SKILL_DIR>` to the directory containing this file. Run the bundled helper with:

```bash
bash "<SKILL_DIR>/scripts/tf_runner.sh" <action> <options>
```

The helper writes only result JSON to stdout and diagnostics to stderr. Parse stdout as JSON; do not scrape Terraform's human-readable output.

## Required context

- `REPO_PATH`: the exact Terraform root, not merely the Git repository root.
- `WORKSPACE`: the exact Terraform workspace. Inspect the current workspace if needed, but do not guess an environment for an apply.
- `VARS_FILE`: optional variable file, resolved relative to `REPO_PATH` unless absolute.
- Provider target: for cloud-backed roots, verify the account, project/subscription/tenancy, and region with read-only identity checks when available. A workspace name alone does not prove provider identity.

Keep credentials in the existing environment or credential tooling. Never print `.tfvars` contents, credentials, raw plan JSON, or sensitive outputs.
When the root is inside Git, the helper requires `.terraform/tf-op` to be ignored before it will save plan artifacts.

## Workflow

1. Inspect the root's configuration, backend, lock file, existing instructions, and worktree changes. Confirm the requested root and workspace are consistent with the user's target.
2. Initialize and select an existing workspace:

   ```bash
   bash "<SKILL_DIR>/scripts/tf_runner.sh" init --repo "$REPO_PATH" --workspace "$WORKSPACE"
   ```

   A missing workspace is an error. Create one only when the user explicitly wants a new workspace, then add `--create-workspace`.
3. Create a validated, saved normal-mode plan:

   ```bash
   bash "<SKILL_DIR>/scripts/tf_runner.sh" plan --repo "$REPO_PATH" --workspace "$WORKSPACE"
   bash "<SKILL_DIR>/scripts/tf_runner.sh" plan --repo "$REPO_PATH" --workspace "$WORKSPACE" --var-file "$VARS_FILE"
   ```

   Use the second form only when a variable file is required. The wrapper sanitizes Terraform CLI-argument environment variables so they cannot silently turn this into a destroy, refresh-only, targeted, or replacement-forced plan.
4. Review the returned JSON and the redacted human plan at `artifacts.review_path`. Do not approve from aggregate counts alone. Report:
   - the `plan_id`, root, and workspace;
   - add/change/destroy/replace/import/move/forget and provider-action counts;
   - each changed resource address and action;
   - each provider action invocation and its lifecycle trigger, without configuration values;
   - output-only changes and detected drift;
   - failed or unresolved Terraform checks;
   - replacement reasons and material IAM, policy, secret, public exposure, networking, provider/backend, or production risks.
5. If `has_changes` is false, report that no apply is needed. Do not ask for confirmation or run apply.
6. For a non-empty plan, obtain explicit user confirmation *after* presenting that plan. Earlier requests such as "deploy" or "apply" authorize planning, not the later apply. Confirmation applies only to the displayed `plan_id`.
7. Apply exactly the reviewed plan:

   ```bash
   bash "<SKILL_DIR>/scripts/tf_runner.sh" apply --repo "$REPO_PATH" --workspace "$WORKSPACE" --plan-id "$PLAN_ID" --approve "$PLAN_ID"
   ```

   If `requires_destructive_approval` is true, explicitly identify deletes, replacements, state-forget actions, or unknown resource-action forms and obtain confirmation acknowledging them. Only then add:

   ```bash
   --allow-destructive "$PLAN_ID"
   ```

   If `requires_action_approval` is true, explicitly identify every provider action invocation and trigger. Provider actions can perform arbitrary side effects. Only after acknowledgement add:

   ```bash
   --allow-actions "$PLAN_ID"
   ```

8. Report the apply result and any remaining risk. A failed apply consumes the saved plan; inspect `artifacts.apply_log_path` without echoing sensitive values, diagnose the failure, and generate a fresh plan rather than retrying the old one.

## Invariants

- Never run raw `terraform apply` or `terraform destroy`; apply only through the bundled helper.
- Never apply a plan whose ID, hash, root, workspace, status, or current workspace fails verification.
- Never translate approval for one plan into approval for a newer plan.
- Never commit helper artifacts. Saved plans can contain the full configuration and sensitive values even when terminal output is redacted.
- Do not use this workflow for `terraform state`, import/move/remove repair, destroy-mode plans, targeted plans, or forced replacements. Handle those as separately scoped, explicitly authorized operations.
- If the user declines a plan or it is superseded, remove only that helper-created artifact with `discard --repo "$REPO_PATH" --plan-id "$PLAN_ID"`.

Run `bash "<SKILL_DIR>/scripts/tf_runner.sh" --help` for the complete command interface.
