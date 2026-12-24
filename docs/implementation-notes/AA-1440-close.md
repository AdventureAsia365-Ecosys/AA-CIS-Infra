# AA-1440 — Turn ECS exec off on the CRM services (Infra part 2 of 2)

Part 1 (`AA-1440-path.md`, its own PR) added the one-off read task that replaces exec for the agent's read-only checks.
This part is applied only **after** a tour-sync CRM check has passed through that task on Dev.

## Decisions

- **One switch per service**, `crm_api_execute_command_enabled` and `crm_web_execute_command_enabled`, both default
  `false`, declared identically in the module and the root (the AA-1004 slice-2 test pins that) and never set in
  `terraform.tfvars`. Other services are unchanged: the CIS api / worker and the Booking api keep exec on.
- **Off removes both layers.** It turns off the service flag, and it removes the task role's SSM channel and exec
  session-log grants (`local.crm_exec_statements`). The CRM web task role had only those grants, so its policy becomes
  `count = 0`, with a `moved` block to `[0]` so that turning it back on updates in place rather than recreating.
- **Agent and CI fence.** The agent session role and the CIS app deploy role (the eval runs ECS exec in the CIS api)
  get an explicit Deny of `ecs:ExecuteCommand` on tasks tagged `App = crm`. Both CRM services propagate their tags to
  their tasks. The break-glass window uses the admin profile, which these Denies do not touch.
- **The read-only root keeps the exec flavour** (SSM agent paths) on the CRM task definitions. With exec off the paths
  are unused, and a break-glass window needs them, so no task definition revision changes here.

## Changed

- `modules/environment/crm_app.tf`, `crm_web.tf`: the variables, the service flags, the conditional exec grants.
- `accounts/aa365/crm_variables.tf`, `environment.tf`: the root variables, passed through.
- `accounts/aa365/agent_session.tf`, `cicd_split.tf`: `DenyEcsExecIntoCrmTasks`.
- `tools/terraform/tests/test_aa1440_crm_exec_switch.py` (new); `test_aa1173_readonly_rootfs.py` (CRM flags are
  switches); `test_aa1004_environment_moves.py` (two new slice-2 settings).

## Tradeoffs

- The service flag reaches running tasks only through a new deployment. After the apply, the orchestrator forces one
  on both CRM services before proving that exec is refused.
- The Deny keys on a tag. A CRM task started without propagated tags (a hand-run `run-task` without `--tags`) is not
  covered by the Deny, but it has no exec either: the flag and the grants are off.
- Cost: none; this part removes permissions.

## Should know

- Apply order: CI Terraform Apply covers the module changes. `aws_iam_role_policy.agent_session` and
  `aws_iam_role_policy.cis_app_deploy` belong to protected roles (`local.tf_apply_protected_role_arns`), so the tech
  lead applies them locally from Infra `main` with `-target` (aa365-sso), followed by a CI apply no-op.
- Plan to expect: `aws_ecs_service.crm_api` / `crm_web` with `enable_execute_command` going from true to false,
  `aws_iam_role_policy.crm_ecs_task` losing three statements, and `aws_iam_role_policy.crm_web_ecs_task` moved to `[0]`
  and then destroyed.
- Break-glass: root `docs/ops/runbooks/crm-exec-break-glass.md` (`-var ...=true` on one targeted apply, force a new
  deployment, then the same apply without the variable).
