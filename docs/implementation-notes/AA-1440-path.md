# AA-1440 — CRM one-off read task (Infra part 1 of 2: the new path)

Part 1 adds the path that replaces ECS exec into the CRM API for the agent's read-only checks. Part 2
(`AA-1440-close.md`, its own PR) turns ECS exec off on `aa-crm-dev-api` / `aa-crm-dev-web`. Part 2 is applied only after
this path has passed the tour-sync CRM check on Dev.

## Decisions

- **One-off ECS task, not staff endpoints.** The agent's CRM reads are ad hoc SQL (tour-sync checks, data checks,
  cost collection), which a fixed set of read endpoints cannot cover without a new endpoint per question. A one-off
  task of the CRM image keeps `tools/db/q.sh crm` and the tour-sync plan working as they are; only the transport
  changes (root `tools/ecs`, task mode).
- **No task role at all.** The container gets no AWS credentials: no CRM data key (the agencies' envelope keys), no
  mail OAuth secret, no buckets, no SES, no Bedrock. An encrypted column stays ciphertext and no mailbox can be
  reached, which was the finding of the 17/12 mail audit. Only `DATABASE_URL` (crm_app) is injected.
- **The API's execution role is reused.** It may read more CRM secrets, but the task definition alone decides what
  is injected and the container never holds the execution role's credentials. A second execution role would add a
  role, a secret grant and a PassRole for no gain.
- **Output in the CRM log group** (`/ecs/aa-crm-dev`, 30 days, stream prefix `ops-read`): no new log group, no S3
  write grant. The root tool copies it to `.tmp-session/ecsx/`.
- **Image follows the API deploy.** AA-Partner `deploy-dev.yml` registers a revision of `aa-crm-dev-ops-read` with
  the image it just deployed, which is the same copy-the-latest-revision rule as the API family. The CRM deploy role gets
  RegisterTaskDefinition / TagResource on this family only. It can already pass the execution role.
- **Read-only root from the start**, with no AA-1173 switch: there is no ECS Exec, so no SSM agent paths are needed.
  The rootfs test lists it under `ALWAYS_READONLY`.
- **Agent session role unchanged here.** `aa365-agent` cannot start the task: its DenyDangerous statement denies every
  `iam:PassRole`, and RunTask needs PassRole on the execution role. A carve-out changes the agent's fence, so it is
  left to the tech lead. The root tool uses `aa365-sso` by default.

## Changed

- `modules/environment/crm_ops_read.tf` (new): task definition `aa-crm-dev-ops-read`, output `crm_ops_read_family`.
- `modules/environment/crm_app.tf`: the CRM deploy role may register and tag revisions of the new family.
- `tools/terraform/tests/test_aa1173_readonly_rootfs.py`: `ALWAYS_READONLY` for task definitions born read-only.

## Tradeoffs

- The DB login is still `crm_app`, and RLS still applies (tenant tables need `app.tenancy` context). The root runner
  opens sessions with `default_transaction_read_only=on` through the DSN. That is defence in depth: a script could still
  `SET` it off. A real read-only login (`crm_ops_read` role plus its own secret) is a follow-up (CRM migration plus
  Infra secret).
- Presigned GET URLs travel in the RunTask environment overrides, so anyone who can call DescribeTasks sees them for
  their 10-minute life. They fetch a script and the runner, not data.
- Cost: no standing resource; a run is a 256 CPU / 512 MiB ARM64 Fargate task for about a minute (well under 0.01 USD
  each).

## Should know

- Until the first CRM deploy after this apply, the family names the never-pushed `bootstrap` tag, so a run fails with
  CannotPullContainerError. Deploy the CRM API once (AA-Partner PR of this issue) before the first run.
- Apply: CI Terraform Apply is enough. This part touches no protected role: the CRM deploy role is CI-managed, not in
  `tf_apply_protected_role_arns`.
