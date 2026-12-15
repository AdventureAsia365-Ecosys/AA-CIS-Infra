#!/usr/bin/env python3
"""Terraform plan guard for the CI apply (AA-846).

Reads the JSON of a saved plan (`terraform show -json tfplan`) and refuses the apply when the plan
touches a guarded resource type with any action other than no-op or read. Guarded by default:

  aws_secretsmanager_secret_version   a secret value (rotation, overwrite, forget, delete)
  random_password                     a generated credential (a replace changes the password)
  aws_db_instance                     the shared RDS instance (all three apps)

Object Lock (AA-932, the CRM audit buckets), guarded by rule rather than by type:

  aws_s3_bucket_object_lock_configuration   refused on any update, delete, replace, forget or import, and on a
                                            create whose default retention mode is COMPLIANCE (irreversible for
                                            every locked version; Dev is governance only, design v3 §3.6). A
                                            GOVERNANCE create passes.
  aws_s3_bucket                             refused when the plan deletes or replaces a bucket that has
                                            object_lock_enabled = true.

Organization, account, SCP, trail and Identity Center resources (AA-1004, the accounts/management root; the nonprod
account's own trail in accounts/aa365 too), guarded against removal only:

  aws_organizations_* (organization, OU, account, policy, policy attachment, delegated admin, resource policy),
  aws_iam_organizations_features, aws_cloudtrail, aws_ssoadmin_* (permission sets, their policies, assignments),
  aws_identitystore_* (users, groups, memberships)
                                            refused on delete, replace (delete+create either order) and forget.
                                            Create, update and import pass: adding a user, an SCP edit or importing
                                            an invited account is ordinary work; removing one is not.
  aws_organizations_organization            also refused on an update that removes an entry from
                                            enabled_policy_types (e.g. SCPs switched off) or aws_service_access_principals
                                            (a service's trusted access switched off), or leaves either unknown.
  aws_s3_bucket_policy on a trail bucket    refused on delete, replace and forget (a bucket whose name contains
                                            "cloudtrail": the organization trail bucket and the nonprod account's own).

Plan rules from lessons that a plan JSON can show (AA-1425 slice C), refused like the rest (--allow-reason lets
them through; each refusal prints what to do instead):

  aws_kms_key                               refused on create (a replace too): the workload boundary forbids CI
                                            PutKeyPolicy, so CreateKey fails its lockout check. Key create = local MFA
                                            apply -target=<key, alias, role policy, task def>.
  aws_organizations_account                 refused on an update whose parent_id changes (the account moves OU); a
                                            move done by CLI must update terraform.tfvars and the CI tfvars secret too.
  aws_api_gateway_method_settings           refused when the planned method_path ends in /ANY or /* (UpdateStage
                                            rejects both); only "*/*" may name every method.
  aws_lb_listener_rule + aws_lb_target_group
                                            refused when a rule update stops forwarding to a target group that the
                                            same plan deletes (no dependency edge: both run at once, ResourceInUse).
  aws_cloudfront_distribution + aws_wafv2_web_acl
                                            refused when a distribution update detaches a web ACL that the same plan
                                            deletes (WAFAssociatedItemException).

Identity-store addresses are printed with their index key redacted (aws_identitystore_user.this[{key}]): the keys
of sso_users are handles, but a public summary should not carry even those.

Matching is on the resource type, so module addresses (module.rds.aws_db_instance.main) count too.
`forget` (a `removed` block) and imports of a guarded type are refused as well: they change what
Terraform owns, which deserves the same explicit opt-in.

The guard prints only addresses, types and actions, never attribute values: the plan JSON holds
sensitive values in clear text. The one exception is the Object Lock mode word (COMPLIANCE), which is not secret.

Exit codes:
  0  nothing guarded is touched, or it is but --allow-reason was given (each change is listed as a
     warning together with the reason)
  1  refused: a guarded resource would change
  2  bad input (missing file, not JSON, not a Terraform plan JSON); fail closed

Stdlib only. Usage:
  terraform show -json tfplan > plan.json
  python3 tools/terraform/plan_guard.py plan.json [--allow-reason "why"] [--summary $GITHUB_STEP_SUMMARY]
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from typing import Iterable, Optional

GUARDED_TYPES = frozenset(
    {
        "aws_secretsmanager_secret_version",
        "random_password",
        "aws_db_instance",
    }
)

# AA-1004: refused only when the plan removes them (delete, replace, forget); see the module docstring.
DESTROY_GUARDED_TYPES = frozenset(
    {
        "aws_organizations_organization",
        "aws_organizations_organizational_unit",
        "aws_organizations_account",
        "aws_organizations_policy",
        "aws_organizations_policy_attachment",
        "aws_organizations_delegated_administrator",
        "aws_organizations_resource_policy",
        "aws_iam_organizations_features",
        "aws_cloudtrail",
        "aws_ssoadmin_permission_set",
        "aws_ssoadmin_account_assignment",
        "aws_ssoadmin_managed_policy_attachment",
        "aws_ssoadmin_customer_managed_policy_attachment",
        "aws_ssoadmin_permission_set_inline_policy",
        "aws_ssoadmin_permissions_boundary_attachment",
        "aws_identitystore_user",
        "aws_identitystore_group",
        "aws_identitystore_group_membership",
    }
)
_REMOVING_ACTIONS = frozenset({"delete", "forget"})

ORGANIZATION_TYPE = "aws_organizations_organization"
_ORG_SHRINK_ATTRS = ("enabled_policy_types", "aws_service_access_principals")
BUCKET_POLICY_TYPE = "aws_s3_bucket_policy"
_TRAIL_BUCKET_MARK = "cloudtrail"
_IDENTITYSTORE_KEY_RE = re.compile(r'(aws_identitystore_[a-z_]+\.[A-Za-z0-9_-]+)\[[^\]]*\]')


def redact_address(address: str) -> str:
    """aws_identitystore_*.<name>[<key>] -> aws_identitystore_*.<name>[{key}] (AA-1004); other addresses unchanged."""
    return _IDENTITYSTORE_KEY_RE.sub(r"\1[{key}]", address)

OBJECT_LOCK_CONFIG_TYPE = "aws_s3_bucket_object_lock_configuration"
BUCKET_TYPE = "aws_s3_bucket"

# Actions that leave the real resource and its state untouched.
_SAFE_ACTIONS = (["no-op"], ["read"])


class InputError(Exception):
    """The plan JSON cannot be read or is not a Terraform plan."""


@dataclass(frozen=True)
class GuardedChange:
    address: str
    type: str
    action: str  # e.g. "update", "delete,create", "forget", "import"
    hint: str = ""  # what to do instead (plan rules, AA-1425); never an attribute value


KMS_KEY_TYPE = "aws_kms_key"
ACCOUNT_TYPE = "aws_organizations_account"
METHOD_SETTINGS_TYPE = "aws_api_gateway_method_settings"
LISTENER_RULE_TYPE = "aws_lb_listener_rule"
TARGET_GROUP_TYPE = "aws_lb_target_group"
DISTRIBUTION_TYPE = "aws_cloudfront_distribution"
WEB_ACL_TYPE = "aws_wafv2_web_acl"

HINT_KMS = "key create = local MFA apply -target=<key, alias, role policy, task def>; CI cannot PutKeyPolicy"
HINT_ACCOUNT_MOVE = ("the account moves OU: if it was moved by CLI, update terraform.tfvars and the CI tfvars secret "
                     "so the plan is a no-op; otherwise confirm the move")
HINT_METHOD_PATH = ('method_path must name one HTTP method ("<resource>/GET"); ANY and * are rejected by UpdateStage, '
                    'only "*/*" covers the whole stage')
HINT_RULE_TG = ("apply -target=<the listener rule> first, then apply the rest (the target group delete has no "
                "dependency edge on the rule update)")
HINT_WEB_ACL = ("apply -target=<the distribution>, wait until it is Deployed, then apply the web ACL delete "
                "(WAFAssociatedItemException otherwise)")


def _action_label(actions: list[str], importing: bool) -> Optional[str]:
    """The action text for a guarded resource, or None when it is safe."""
    if actions in _SAFE_ACTIONS and not importing:
        return None
    label = ",".join(actions)
    if importing:
        label = "import" if actions == ["no-op"] else f"import+{label}"
    return label


def find_guarded_changes(
    plan: dict,
    guarded_types: Iterable[str] = GUARDED_TYPES,
    destroy_guarded_types: Iterable[str] = DESTROY_GUARDED_TYPES,
) -> list[GuardedChange]:
    """Every change on a guarded type whose action is not no-op/read, and every removal of a destroy-guarded type."""
    if not isinstance(plan, dict) or "format_version" not in plan:
        raise InputError("not a Terraform plan JSON (no format_version); use `terraform show -json <planfile>`")
    if "planned_values" not in plan and "resource_changes" not in plan:
        # `terraform show -json` on a state (not a plan) has values but no planned_values.
        raise InputError("JSON has no planned_values/resource_changes: is this a state, not a plan?")
    changes = plan.get("resource_changes")
    if changes is None:  # a plan with no changes may omit the key
        changes = []
    if not isinstance(changes, list):
        raise InputError("resource_changes is not a list")

    guarded = frozenset(guarded_types)
    destroy_guarded = frozenset(destroy_guarded_types)
    found: list[GuardedChange] = []
    for rc in changes:
        if not isinstance(rc, dict):
            raise InputError("resource_changes entry is not an object")
        rtype = rc.get("type")
        if rtype in (OBJECT_LOCK_CONFIG_TYPE, BUCKET_TYPE):
            lock = _object_lock_change(rc)
            if lock is not None:
                found.append(lock)
            continue
        if rtype == BUCKET_POLICY_TYPE:
            if _is_trail_bucket_policy(rc):
                removal = _removal_change(rc)
                if removal is not None:
                    found.append(removal)
            continue
        if rtype in destroy_guarded and rtype not in guarded:
            removal = _removal_change(rc)
            if removal is None and rtype == ORGANIZATION_TYPE:
                removal = _organization_shrink(rc)
            if removal is not None:
                found.append(removal)
            continue
        if rtype not in guarded:
            continue
        change = rc.get("change")
        if not isinstance(change, dict) or not isinstance(change.get("actions"), list):
            raise InputError(f"{rc.get('address', '?')}: change.actions missing")
        label = _action_label(change["actions"], bool(change.get("importing")))
        if label is not None:
            found.append(GuardedChange(address=str(rc.get("address", "?")), type=rtype, action=label))
    found.extend(find_rule_changes(changes))
    return found


# --- plan rules (AA-1425 slice C) ------------------------------------------------------------------------------


def _sides(rc: dict) -> tuple[list[str], dict, dict]:
    change = rc.get("change")
    if not isinstance(change, dict) or not isinstance(change.get("actions"), list):
        raise InputError(f"{rc.get('address', '?')}: change.actions missing")
    before = change.get("before") if isinstance(change.get("before"), dict) else {}
    after = change.get("after") if isinstance(change.get("after"), dict) else {}
    return change["actions"], before, after


def _rule_forward_arns(rule: dict) -> set[str]:
    """Every target group ARN a listener rule (before or after side) forwards to."""
    arns: set[str] = set()
    for action in rule.get("action") or []:
        if not isinstance(action, dict):
            continue
        if isinstance(action.get("target_group_arn"), str) and action["target_group_arn"]:
            arns.add(action["target_group_arn"])
        for fwd in action.get("forward") or []:
            for tg in (fwd or {}).get("target_group") or []:
                if isinstance((tg or {}).get("arn"), str) and tg["arn"]:
                    arns.add(tg["arn"])
    return arns


def find_rule_changes(changes: list) -> list[GuardedChange]:
    """The plan rules of the module docstring (AA-1425): each refusal carries its hint."""
    found: list[GuardedChange] = []
    deleted_tgs: set[str] = set()
    deleted_acls: set[str] = set()
    rules: list[tuple[str, dict, dict]] = []
    distributions: list[tuple[str, dict, dict]] = []
    for rc in changes:
        rtype = rc.get("type")
        if rtype not in (KMS_KEY_TYPE, ACCOUNT_TYPE, METHOD_SETTINGS_TYPE, LISTENER_RULE_TYPE, TARGET_GROUP_TYPE,
                         DISTRIBUTION_TYPE, WEB_ACL_TYPE):
            continue
        address = str(rc.get("address", "?"))
        actions, before, after = _sides(rc)
        if rtype == KMS_KEY_TYPE and "create" in actions:
            found.append(GuardedChange(address, rtype, ",".join(actions), HINT_KMS))
        elif rtype == ACCOUNT_TYPE and actions == ["update"] and before.get("parent_id") != after.get("parent_id"):
            found.append(GuardedChange(address, rtype, "update (parent_id changes)", HINT_ACCOUNT_MOVE))
        elif rtype == METHOD_SETTINGS_TYPE and ("create" in actions or "update" in actions):
            path = after.get("method_path")
            if isinstance(path, str) and path != "*/*" and (path.endswith("/ANY") or path.endswith("/*")):
                found.append(GuardedChange(address, rtype, f"{','.join(actions)} (method {path.rsplit('/', 1)[1]})",
                                           HINT_METHOD_PATH))
        elif rtype == TARGET_GROUP_TYPE and actions[:1] == ["delete"] and isinstance(before.get("arn"), str):
            # ["delete"] or a destroy-first replace; a create_before_destroy replace (["create","delete"]) deletes last.
            deleted_tgs.add(before["arn"])
        elif rtype == WEB_ACL_TYPE and actions[:1] == ["delete"] and isinstance(before.get("arn"), str):
            deleted_acls.add(before["arn"])
        elif rtype == LISTENER_RULE_TYPE and actions == ["update"]:
            rules.append((address, before, after))
        elif rtype == DISTRIBUTION_TYPE and actions == ["update"]:
            distributions.append((address, before, after))
    for address, before, after in rules:
        dropped = (_rule_forward_arns(before) - _rule_forward_arns(after)) & deleted_tgs
        if dropped:
            found.append(GuardedChange(address, LISTENER_RULE_TYPE,
                                       f"update (stops forwarding to {len(dropped)} target group(s) deleted in this plan)",
                                       HINT_RULE_TG))
    for address, before, after in distributions:
        old = before.get("web_acl_id")
        if isinstance(old, str) and old in deleted_acls and after.get("web_acl_id") != old:
            found.append(GuardedChange(address, DISTRIBUTION_TYPE,
                                       "update (detaches a web ACL deleted in this plan)", HINT_WEB_ACL))
    return found


def _removal_change(rc: dict) -> Optional[GuardedChange]:
    """A destroy-guarded type (AA-1004): a GuardedChange when the plan deletes, replaces or forgets it, else None."""
    change = rc.get("change")
    if not isinstance(change, dict) or not isinstance(change.get("actions"), list):
        raise InputError(f"{rc.get('address', '?')}: change.actions missing")
    actions = change["actions"]
    if not _REMOVING_ACTIONS.intersection(actions):
        return None
    label = ",".join(actions)
    if "delete" in actions and "create" in actions:
        label += " (replace)"
    return GuardedChange(address=str(rc.get("address", "?")), type=str(rc["type"]), action=label)


def _as_set(value: object) -> Optional[frozenset]:
    """A list/set attribute as a frozenset of strings, or None when it is not a list (unknown, missing)."""
    if isinstance(value, (list, tuple)):
        return frozenset(str(v) for v in value)
    return None


def _organization_shrink(rc: dict) -> Optional[GuardedChange]:
    """An update of the organization that removes a policy type or a trusted-access principal (or makes one unknown)."""
    change = rc["change"]
    if "update" not in change["actions"]:
        return None
    before = change.get("before") if isinstance(change.get("before"), dict) else {}
    after = change.get("after") if isinstance(change.get("after"), dict) else {}
    unknown = change.get("after_unknown") if isinstance(change.get("after_unknown"), dict) else {}
    shrunk = []
    for attr in _ORG_SHRINK_ATTRS:
        old = _as_set(before.get(attr)) or frozenset()
        new = _as_set(after.get(attr))
        if unknown.get(attr) or new is None:
            if old:
                shrunk.append(f"{attr} unknown")
        elif old - new:
            shrunk.append(f"{attr} -{len(old - new)}")
    if not shrunk:
        return None
    return GuardedChange(address=str(rc.get("address", "?")), type=ORGANIZATION_TYPE,
                         action="update (" + ", ".join(shrunk) + ")")


def _is_trail_bucket_policy(rc: dict) -> bool:
    change = rc.get("change")
    if not isinstance(change, dict):
        raise InputError(f"{rc.get('address', '?')}: change missing")
    for side in ("before", "after"):
        val = change.get(side)
        if isinstance(val, dict) and _TRAIL_BUCKET_MARK in str(val.get("bucket") or ""):
            return True
    return False


def _compliance_mode(after: object) -> bool:
    """True when an object lock configuration's planned default retention is COMPLIANCE."""
    if not isinstance(after, dict):
        return False
    for rule in after.get("rule") or []:
        for ret in (rule or {}).get("default_retention") or []:
            if (ret or {}).get("mode") == "COMPLIANCE":
                return True
    return False


def _object_lock_change(rc: dict) -> Optional[GuardedChange]:
    """The Object Lock rule (module docstring): a GuardedChange, or None when the change is allowed."""
    change = rc.get("change")
    if not isinstance(change, dict) or not isinstance(change.get("actions"), list):
        raise InputError(f"{rc.get('address', '?')}: change.actions missing")
    actions = change["actions"]
    importing = bool(change.get("importing"))
    address, rtype = str(rc.get("address", "?")), rc["type"]
    if rtype == BUCKET_TYPE:
        before = change.get("before") if isinstance(change.get("before"), dict) else {}
        if "delete" in actions and before.get("object_lock_enabled") is True:
            return GuardedChange(address=address, type=rtype, action=",".join(actions) + " (Object Lock bucket)")
        return None
    if actions == ["create"] and not importing:
        if _compliance_mode(change.get("after")):
            return GuardedChange(address=address, type=rtype, action="create (COMPLIANCE)")
        return None
    label = _action_label(actions, importing)
    if label is None:
        return None
    if "create" in actions and _compliance_mode(change.get("after")):
        label += " (COMPLIANCE)"
    return GuardedChange(address=address, type=rtype, action=label)


def render(changes: list[GuardedChange], allow_reason: Optional[str]) -> tuple[str, int]:
    """Report text (Markdown-friendly) and the exit code."""
    types = ", ".join(sorted(GUARDED_TYPES) + ["Object Lock rule", "removal of organization/trail/Identity Center types",
                                               "organization policy-type/trusted-access shrink", "trail bucket policy",
                                               "plan rules (KMS key create, account OU move, method_path ANY, "
                                               "rule/target group and distribution/web ACL ordering)"])
    if not changes:
        return f"Plan guard: OK, no change on a guarded type ({types}).", 0
    lines = [f"- `{redact_address(c.address)}` ({c.type}): {c.action}" + (f" -> {c.hint}" if c.hint else "")
             for c in changes]
    if allow_reason:
        head = (
            f"Plan guard: ALLOWED by dispatch input (allow_guarded) with reason: {allow_reason}\n"
            f"{len(changes)} guarded change(s) will be applied:"
        )
        return head + "\n" + "\n".join(lines), 0
    head = (
        f"Plan guard: REFUSED. The plan changes {len(changes)} guarded resource(s) ({types}):"
    )
    tail = (
        "Nothing was applied. If the change is intended, re-run Terraform Apply Dev with "
        "allow_guarded=true and allow_reason set (it is echoed to the job summary)."
    )
    return head + "\n" + "\n".join(lines) + "\n" + tail, 1


def _load(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError as exc:
        raise InputError(f"plan JSON not found: {path}") from exc
    except json.JSONDecodeError as exc:
        raise InputError(f"plan JSON is not valid JSON ({exc.msg} at line {exc.lineno})") from exc


def main(argv: Optional[list[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("plan_json", help="output of `terraform show -json <planfile>`")
    ap.add_argument(
        "--allow-reason",
        default="",
        help="let guarded changes through (exit 0) and record this reason; empty = refuse",
    )
    ap.add_argument("--summary", help="append the report to this file (e.g. $GITHUB_STEP_SUMMARY)")
    args = ap.parse_args(argv)

    allow_reason = args.allow_reason.strip() or None
    try:
        changes = find_guarded_changes(_load(args.plan_json))
    except InputError as exc:
        text, code = f"Plan guard: ERROR, {exc}. Refusing to apply (fail closed).", 2
    else:
        text, code = render(changes, allow_reason)

    print(text, file=sys.stderr if code else sys.stdout)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write("### Terraform plan guard\n\n" + text + "\n\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
