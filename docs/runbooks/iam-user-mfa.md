# IAM users without MFA and root user keys: check and fix (AA-1111, S295 audit SA-85)

The S295 security audit could not read IAM (the subagent hook blocks IAM CLI calls), so three things stayed unchecked
(finding SA-85, audit §6 items 1 and 2): which IAM users can sign in to the console without a second factor, which
long-lived access keys are still active, and whether a root user has MFA or access keys. The tool
`tools/identity/iam_user_mfa_check.py` answers all three for one account, read only.

Nothing here is Terraform: no Terraform root of this repo manages an IAM user with a console password, so no
deny-without-MFA policy is added. The check is the control; people sign in through Identity Center, not IAM users.

## When

- Each quarterly access review (DM-8.10), with the result in the review folder.
- After any manual IAM change (a new user, a login profile, a key).
- Once per account after an organization change (the nonprod account joined the company organization on 02/12/2026).

## Run (tech lead or orchestrator; the profile needs MFA)

```bash
PY=/home/nghiep/projects/AA-Ecosys/apps/AA-CIS-App/.venv/bin/python
cd /home/nghiep/projects/AA-Ecosys/infra/AA-CIS-Infra
$PY tools/identity/iam_user_mfa_check.py
$PY tools/identity/iam_user_mfa_check.py --profile aa-mgmt --expect-account ''
```

The first line checks the nonprod account (the default profile and expected account). The second checks the
management account (after `aws sso login --sso-session aa-mgmt-sso --no-browser`). The LLM accounts take their own
profiles with `--expect-account ''` the same way.

Output: a Markdown table with masked user names, one summary line and one root line. It holds no account ID, ARN or key
id, so it can be pasted into a session log or an audit folder as is. Never paste a `--show-names` run into a public
repo.

## Read the result

| Line | Meaning | Action |
|---|---|---|
| `FLAG` on a user | Console password and no MFA device | Same day. If the person needs the console, they assign a virtual MFA device (console: IAM, Users, the user, Security credentials, Assign MFA device). Otherwise delete the user's console password (same page, Console sign-in, Disable). Prefer Identity Center for people |
| `ok` with active access keys | A long-lived key (a machine user or the base user of the CLI profiles) | Check its age in the access review (SA-34); rotate per `docs/security/` of the root repo (secrets register); delete keys unused for 90 days |
| `Root user: FLAG root access keys present` | The root user has an access key | Delete it the same day (root sign-in, Security credentials). A root key is never needed |
| `Root user: review root MFA off ...` | No root MFA device | Expected for a member account under centralized root access (it has no root password). For a standalone account or the management account it is a finding: register two MFA devices on the root user |

Exit codes: 0 no flag, 1 at least one flag, 2 usage, account or AWS error (one line, no traceback).

## Record

Put the masked table into the access review folder or the session log with the date, the profile used and the action
taken for each flag.

Tests of the tool (offline, botocore Stubber):
`python3 -m pytest -p no:cacheprovider -q tools/identity/tests/test_iam_user_mfa_check.py`.
