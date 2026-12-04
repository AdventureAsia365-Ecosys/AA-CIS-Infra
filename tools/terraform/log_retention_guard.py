#!/usr/bin/env python3
"""Log group retention guard (S301): no CloudWatch log group of the ecosystem is ever "Never expire".

Why: a log group with no retention keeps every byte forever and is billed for it. Two ways it happens:
  1. an `aws_cloudwatch_log_group` written without `retention_in_days` (or with 0, which the provider reads as
     "never expire");
  2. an `aws_lambda_function` with no Terraform-managed log group: on its first run Lambda creates
     `/aws/lambda/<function_name>` by itself, with no retention. The same goes for services that create their own
     group (API Gateway execution logs, /aws/apigateway/welcome, S263): those are adopted with an import block and
     caught by the live mode below.

This guard only reads. It changes no live resource and no retention value.

Modes:

  static (default)  Scans every folder of .tf files under accounts/ and modules/ (one folder = one module) and fails on
                    - missing   an aws_cloudwatch_log_group without retention_in_days;
                    - value     a retention that is 0 or not one of the values CloudWatch accepts;
                    - unresolved a retention the guard cannot read statically. Supported forms: a number literal,
                      `var.<name>` (the variable's default in the same folder must be a valid number, and every
                      `module` call of that folder that passes the variable must pass a valid number, a var with a
                      valid default or a local holding a number) and `local.<name>` holding a number;
                    - lambda    an aws_lambda_function whose folder has no aws_cloudwatch_log_group named
                      `/aws/lambda/<function_name>` (same expression, simple string locals resolved) and whose
                      logging_config.log_group does not point at one of that folder's log groups;
                    - allowlist a stale, unneeded or malformed entry of the allowlist (below).
                    No AWS, no Terraform, stdlib only. CI: the required "Terraform Plan (dev)" check
                    (.github/workflows/terraform-plan.yml), before any credential, plus scripts/pre-push.sh.
                      python3 tools/terraform/log_retention_guard.py [--summary $GITHUB_STEP_SUMMARY]

  --live            Read-only: `aws logs describe-log-groups` in every region the Terraform roots name (or each
                    --region given) and fails on any group without retentionInDays, Terraform-managed or not. Not run
                    in CI (no credentials there for it, like iam_trust_inventory.py live); run it in an audit:
                      python3 tools/terraform/log_retention_guard.py --live --profile aa365-admin

Allowlist (tools/terraform/log_retention_allow.json): a Lambda whose log group lives in ANOTHER folder (for example a
function of modules/environment whose group a root creates from the module's output). Each entry names the Lambda
(`<folder>:aws_lambda_function.<name>`), the covering group (`<folder>:aws_cloudwatch_log_group.<name>`, which must
exist; its retention is checked like any other) and a reason of at least 20 characters. A log group itself is never
allowlisted: "Never expire" has no exception.

Output: folders, resource addresses and expressions only (no account IDs, no ARNs). Exit 0 = clean, 1 = violations,
2 = bad input or AWS error (fail closed).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from typing import Callable, Iterable, Optional

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
# The HCL helpers of the IAM trust inventory (S271 G13): bracket matching that skips strings, comments and heredocs.
from iam_trust_inventory import _block_end, _blocks, _strip_comments, _sub_blocks, _value_after  # noqa: E402

REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
DEFAULT_ROOTS = ("accounts", "modules")
DEFAULT_ALLOWLIST = os.path.join(HERE, "log_retention_allow.json")
# CloudWatch Logs PutRetentionPolicy accepts exactly these values (days).
ALLOWED_DAYS = frozenset({1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922,
                          3288, 3653})
REGION_RE = re.compile(r'^\s*region\s*=\s*"([a-z]{2}(?:-gov)?-[a-z]+-\d)"', re.M)
REGION_VAR_RE = re.compile(r'variable\s+"(?:aws_)?region"\s*\{[^}]*?default\s*=\s*"([a-z]{2}(?:-gov)?-[a-z]+-\d)"', re.S)
MIN_REASON = 20

AwsRunner = Callable[[list], object]


class InputError(Exception):
    """A .tf folder or the allowlist cannot be read."""


@dataclass(frozen=True)
class Violation:
    where: str  # <folder>/<file>:<address>
    kind: str  # missing | value | unresolved | lambda | allowlist | live
    detail: str


@dataclass
class Module:
    """One folder of .tf files."""
    rel: str
    texts: dict  # file -> comment-stripped text
    locals: dict  # name -> raw expression
    variables: dict  # name -> raw default expression or None
    log_groups: dict  # resource name -> (file, body)
    lambdas: dict  # resource name -> (file, body)
    module_calls: list  # (file, call name, body)


# --- HCL reading -----------------------------------------------------------------------------------------------------

def _expr(raw: Optional[str]) -> Optional[str]:
    """An attribute expression without its trailing comment."""
    if raw is None:
        return None
    raw = raw.strip()
    if raw.startswith('"'):
        return raw
    return re.split(r"\s(?:#|//)", " " + raw, 1)[0].strip() or None


def _attr(body: str, key: str) -> Optional[str]:
    """Top-level `key = expr` of a block body (nested blocks and maps skipped)."""
    return _expr(_value_after(_top_level(body), key))


def _top_level(body: str) -> str:
    """The body of a block (outer braces included) with every nested {...} / [...] replaced by `{}` / `[]`."""
    if not body.startswith("{"):
        return body
    out, i, n = ["{"], 1, len(body) - 1
    while i < n:
        c = body[i]
        if c == '"':
            j = i + 1
            while j < n and body[j] != '"':
                if body.startswith("${", j):  # interpolation may hold quotes
                    j = _block_end(body, j + 1) - 1
                j += 2 if body[j] == "\\" else 1
            out.append(body[i:j + 1])
            i = j + 1
            continue
        if c in "{[":
            close = "}" if c == "{" else "]"
            j = _block_end(body, i, c, close)
            out.append(c + close)
            i = j
            continue
        out.append(c)
        i += 1
    out.append("}")
    return "".join(out)


def _named_blocks(text: str, keyword: str):
    """(name, body) of every `keyword "name" {` block (variable, module)."""
    for m in re.finditer(r"^\s*" + keyword + r'\s+"([^"]+)"\s*\{', text, re.M):
        brace = m.end() - 1
        yield m.group(1), text[brace:_block_end(text, brace)]


def _locals(text: str) -> dict:
    out = {}
    for m in re.finditer(r"^\s*locals\s*\{", text, re.M):
        brace = m.end() - 1
        top = _top_level(text[brace:_block_end(text, brace)])
        for lm in re.finditer(r"(?m)^\s*([A-Za-z_][\w-]*)\s*=\s*", top):
            raw = _value_after(top[lm.start():], lm.group(1))
            out[lm.group(1)] = _expr(raw)
    return out


def load_module(path: str, rel: str) -> Optional[Module]:
    files = sorted(f for f in os.listdir(path) if f.endswith(".tf"))
    if not files:
        return None
    texts = {}
    for f in files:
        try:
            with open(os.path.join(path, f), encoding="utf-8") as fh:
                texts[f] = _strip_comments(fh.read())
        except (OSError, UnicodeDecodeError) as exc:
            raise InputError(f"{rel}/{f}: {exc}") from exc
    mod = Module(rel, texts, {}, {}, {}, {}, [])
    for f, text in texts.items():
        mod.locals.update(_locals(text))
        for name, body in _named_blocks(text, "variable"):
            mod.variables[name] = _attr(body, "default")
        for name, body in _blocks(text, 'resource "aws_cloudwatch_log_group"'):
            mod.log_groups[name] = (f, body)
        for name, body in _blocks(text, 'resource "aws_lambda_function"'):
            mod.lambdas[name] = (f, body)
        for name, body in _named_blocks(text, "module"):
            mod.module_calls.append((f, name, body))
    return mod


def load_modules(repo_root: str = REPO_ROOT, roots: Iterable[str] = DEFAULT_ROOTS) -> dict:
    mods = {}
    for top in roots:
        for base, dirs, _files in os.walk(os.path.join(repo_root, top)):
            dirs[:] = sorted(d for d in dirs if not d.startswith("."))
            rel = os.path.relpath(base, repo_root).replace(os.sep, "/")
            mod = load_module(base, rel)
            if mod is not None:
                mods[rel] = mod
    return mods


# --- retention ---------------------------------------------------------------------------------------------------------

def _days(expr: Optional[str]) -> Optional[int]:
    if expr is not None and re.fullmatch(r"\d+", expr.strip()):
        return int(expr.strip())
    return None


def _check_days(days: int, what: str) -> Optional[str]:
    if days == 0:
        return f"{what} is 0, which CloudWatch reads as Never expire"
    if days not in ALLOWED_DAYS:
        return f"{what} is {days}, not a value CloudWatch accepts ({', '.join(map(str, sorted(ALLOWED_DAYS)))})"
    return None


def _resolve_in(mod: Module, expr: str, what: str) -> tuple[Optional[int], Optional[str]]:
    """(days, problem) of a literal, var.<x> (its default) or local.<x> in one folder."""
    expr = expr.strip()
    if _days(expr) is not None:
        return _days(expr), None
    m = re.fullmatch(r"(var|local)\.([A-Za-z_][\w-]*)", expr)
    if not m:
        return None, f"{what} `{expr}` is not a literal, var.<name> or local.<name>"
    kind, name = m.groups()
    table = mod.variables if kind == "var" else mod.locals
    if name not in table:
        return None, f"{what} `{expr}`: no {'variable' if kind == 'var' else 'local'} {name!r} in {mod.rel}"
    value = table[name]
    if value is None or value.strip() == "null":
        return None, f"{what} `{expr}` has no default (needs a non-zero number)"
    days = _days(value)
    if days is None:
        return None, f"{what} `{expr}` = `{value}` is not a number literal"
    return days, None


def _calls_of(mods: dict, target: Module):
    """(caller module, file, call name, body) of every module block whose source is the target folder."""
    for mod in mods.values():
        for f, name, body in mod.module_calls:
            src = (_attr(body, "source") or "").strip('"')
            if not src.startswith("."):
                continue
            resolved = os.path.normpath(os.path.join(mod.rel, src)).replace(os.sep, "/")
            if resolved == target.rel:
                yield mod, f, name, body


def retention_violations(mods: dict) -> list[Violation]:
    out = []
    for mod in mods.values():
        for name, (f, body) in sorted(mod.log_groups.items()):
            where = f"{mod.rel}/{f}:aws_cloudwatch_log_group.{name}"
            expr = _attr(body, "retention_in_days")
            if expr is None:
                out.append(Violation(where, "missing", "no retention_in_days: the group would be Never expire"))
                continue
            days, problem = _resolve_in(mod, expr, "retention_in_days")
            if problem:
                out.append(Violation(where, "unresolved", problem + "; use a literal or a var with a non-zero default"))
                continue
            bad = _check_days(days, f"retention_in_days `{expr}`")
            if bad:
                out.append(Violation(where, "value", bad))
            var = re.fullmatch(r"var\.([A-Za-z_][\w-]*)", expr.strip())
            if not var:
                continue
            for caller, cf, call, cbody in _calls_of(mods, mod):
                passed = _attr(cbody, var.group(1))
                if passed is None:
                    continue  # the default applies, checked above
                cwhere = f"{caller.rel}/{cf}:module.{call}"
                cdays, cproblem = _resolve_in(caller, passed, f"{var.group(1)}")
                if cproblem:
                    out.append(Violation(cwhere, "unresolved",
                                         f"{cproblem} (feeds {where}); pass a literal or a var with a non-zero default"))
                    continue
                cbad = _check_days(cdays, f"{var.group(1)} `{passed}` (feeds {where})")
                if cbad:
                    out.append(Violation(cwhere, "value", cbad))
    return out


# --- Lambda log groups -------------------------------------------------------------------------------------------------

def _template(expr: Optional[str]) -> Optional[str]:
    """A string expression as a template: "a-${x}" -> a-${x}; a bare reference x -> ${x}."""
    if expr is None:
        return None
    expr = expr.strip()
    if expr.startswith('"') and expr.endswith('"') and len(expr) >= 2:
        return expr[1:-1]
    if re.fullmatch(r"[A-Za-z_][\w.\[\]\"-]*", expr):
        return "${" + expr + "}"
    return None


def _resolve_locals(template: str, mod: Module) -> str:
    """Inline `${local.x}` where local x is a plain string (a few rounds, so chained locals resolve too)."""
    for _ in range(5):
        def sub(m):
            value = mod.locals.get(m.group(1))
            inner = _template(value) if value and value.startswith('"') else None
            return inner if inner is not None else m.group(0)
        new = re.sub(r"\$\{local\.([A-Za-z_][\w-]*)\}", sub, template)
        if new == template:
            break
        template = new
    return template


def _group_names(mod: Module) -> dict:
    """Normalised name template -> log group resource name, for one folder."""
    out = {}
    for name, (_f, body) in mod.log_groups.items():
        t = _template(_attr(body, "name"))
        if t is not None:
            out[_resolve_locals(t, mod)] = name
    return out


def lambda_coverage(mods: dict) -> tuple[list[Violation], dict]:
    """Violations for uncovered Lambdas, and every Lambda key -> covered (bool), for the allowlist checks."""
    found, covered = [], {}
    for mod in mods.values():
        names = _group_names(mod)
        for name, (f, body) in sorted(mod.lambdas.items()):
            key = f"{mod.rel}:aws_lambda_function.{name}"
            where = f"{mod.rel}/{f}:aws_lambda_function.{name}"
            fn = _template(_attr(body, "function_name"))
            ok = False
            if fn is not None and _resolve_locals("/aws/lambda/" + fn, mod) in names:
                ok = True
            for blk in _sub_blocks(body, "logging_config"):
                target = _attr(blk, "log_group")
                ref = re.fullmatch(r"aws_cloudwatch_log_group\.([A-Za-z_][\w-]*)(?:\[[^\]]*\])?\.(name|id)",
                                   (target or "").strip())
                if ref and ref.group(1) in mod.log_groups:
                    ok = True
                elif target and _template(target) is not None and \
                        _resolve_locals(_template(target), mod) in names:
                    ok = True
            covered[key] = ok
            if not ok:
                shown = fn if fn is not None else "(function_name not readable)"
                found.append(Violation(where, "lambda",
                                       f"no aws_cloudwatch_log_group named /aws/lambda/{shown} in {mod.rel} and no "
                                       "logging_config.log_group pointing at one: Lambda would create a Never-expire "
                                       "group. Add the group (retention like its siblings) or, if a group in another "
                                       "folder covers it, an entry in tools/terraform/log_retention_allow.json"))
    return found, covered


def load_allowlist(path: str) -> list:
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return []
    except json.JSONDecodeError as exc:
        raise InputError(f"allowlist is not valid JSON ({exc.msg} at line {exc.lineno})") from exc
    entries = data.get("lambdas", []) if isinstance(data, dict) else None
    if not isinstance(entries, list):
        raise InputError("allowlist: `lambdas` must be a list")
    return entries


def allowlist_violations(entries: list, mods: dict, covered: dict) -> tuple[list[Violation], set]:
    """Problems with the allowlist, and the Lambda keys it accepts."""
    out, accepted = [], set()
    where = "tools/terraform/log_retention_allow.json"
    for e in entries:
        if not isinstance(e, dict):
            out.append(Violation(where, "allowlist", f"entry is not an object: {e!r}"))
            continue
        lam, cov, reason = e.get("lambda", ""), e.get("covered_by", ""), str(e.get("reason", "")).strip()
        if len(reason) < MIN_REASON:
            out.append(Violation(where, "allowlist", f"{lam or '?'}: reason must be at least {MIN_REASON} characters"))
            continue
        if lam not in covered:
            out.append(Violation(where, "allowlist", f"{lam or '?'}: no such Lambda (stale entry, remove it)"))
            continue
        if covered[lam]:
            out.append(Violation(where, "allowlist", f"{lam}: already has a log group in its folder (remove the entry)"))
            continue
        m = re.fullmatch(r"(.+):aws_cloudwatch_log_group\.([A-Za-z_][\w-]*)", cov or "")
        if not m or m.group(1) not in mods or m.group(2) not in mods[m.group(1)].log_groups:
            out.append(Violation(where, "allowlist",
                                 f"{lam}: covered_by {cov!r} is not an aws_cloudwatch_log_group of this repo"))
            continue
        accepted.add(lam)
    return out, accepted


def static_violations(repo_root: str = REPO_ROOT, roots: Iterable[str] = DEFAULT_ROOTS,
                      allowlist: str = DEFAULT_ALLOWLIST) -> tuple[list[Violation], dict]:
    mods = load_modules(repo_root, roots)
    out = retention_violations(mods)
    lam, covered = lambda_coverage(mods)
    allow_v, accepted = allowlist_violations(load_allowlist(allowlist), mods, covered)
    out.extend(v for v in lam if _lambda_key(v.where) not in accepted)
    out.extend(allow_v)
    counts = {"folders": len(mods), "log_groups": sum(len(m.log_groups) for m in mods.values()),
              "lambdas": sum(len(m.lambdas) for m in mods.values()), "allowlisted": len(accepted)}
    return out, counts


def _lambda_key(where: str) -> str:
    """<folder>/<file>:aws_lambda_function.x -> <folder>:aws_lambda_function.x"""
    path, addr = where.split(":", 1)
    return f"{path.rsplit('/', 1)[0]}:{addr}"


# --- live (read-only) --------------------------------------------------------------------------------------------------

def repo_regions(repo_root: str = REPO_ROOT, roots: Iterable[str] = DEFAULT_ROOTS) -> list[str]:
    """Every region a provider block or a region variable default of the Terraform roots names."""
    found = set()
    for mod in load_modules(repo_root, roots).values():
        for text in mod.texts.values():
            for m in re.finditer(r'^\s*provider\s+"aws"\s*\{', text, re.M):
                brace = m.end() - 1
                found.update(REGION_RE.findall(text[brace:_block_end(text, brace)]))
            found.update(REGION_VAR_RE.findall(text))
    return sorted(found)


def cli_runner(profile: Optional[str]) -> AwsRunner:
    def run(args: list):
        cmd = ["aws", *args, "--output", "json"] + (["--profile", profile] if profile else [])
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=180, stdin=subprocess.DEVNULL)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise InputError(f"aws {' '.join(args[:2])} could not run: {exc}") from exc
        if res.returncode != 0:
            raise InputError(f"aws {' '.join(args[:2])} failed: {res.stderr.strip()[:300]}")
        try:
            return json.loads(res.stdout or "[]")
        except json.JSONDecodeError as exc:
            raise InputError(f"aws {' '.join(args[:2])} returned no JSON ({exc.msg})") from exc
    return run


def live_violations(run: AwsRunner, regions: Iterable[str]) -> tuple[list[Violation], dict]:
    out, counts = [], {}
    for region in regions:
        groups = run(["logs", "describe-log-groups", "--region", region,
                      "--query", "logGroups[].{name:logGroupName,days:retentionInDays}"]) or []
        counts[region] = len(groups)
        for g in groups:
            if not g.get("days"):
                out.append(Violation(f"{region}:{g.get('name')}", "live", "no retention (Never expire)"))
    return out, counts


# --- report ------------------------------------------------------------------------------------------------------------

def render(violations: list[Violation], head: str, live: bool = False) -> tuple[str, int]:
    lines = [head]
    if violations and live:
        lines.append(f"FAILED: {len(violations)} log group(s) with no retention. Adopt each into Terraform with an "
                     "import block and retention_in_days (30 for app logs, 365 for security/audit logs, data standard "
                     "DM-7), or set it by hand if Terraform must not own the group.")
    elif violations:
        lines.append(f"FAILED: {len(violations)} problem(s). Every log group needs retention_in_days (30 for app logs, "
                     "365 for security/audit logs, data standard DM-7) and every Lambda an explicit log group.")
    elif live:
        lines.append("OK: every live log group has a retention.")
    else:
        lines.append("OK: every log group has a retention and every Lambda an explicit log group.")
    lines.extend(f"- `{v.where}` ({v.kind}): {v.detail}" for v in violations)
    return "\n".join(lines), (1 if violations else 0)


def main(argv: Optional[list] = None, runner: Optional[AwsRunner] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo-root", default=REPO_ROOT, help="repository root (default: this checkout)")
    ap.add_argument("--allowlist", help="allowlist JSON (default: tools/terraform/log_retention_allow.json of --repo-root)")
    ap.add_argument("--live", action="store_true", help="read the live log groups instead (aws logs, read-only)")
    ap.add_argument("--profile", help="--live: AWS CLI profile")
    ap.add_argument("--region", action="append", help="--live: region (repeatable; default: every region the roots name)")
    ap.add_argument("--summary", help="append the report to this file (e.g. $GITHUB_STEP_SUMMARY)")
    args = ap.parse_args(argv)
    try:
        if args.live:
            regions = args.region or repo_regions(args.repo_root)
            violations, counts = live_violations(runner or cli_runner(args.profile), regions)
            head = "Log group retention (live): " + ", ".join(f"{r} {n} group(s)" for r, n in counts.items()) + "."
            text, code = render(violations, head, live=True)
        else:
            allowlist = args.allowlist or os.path.join(args.repo_root, "tools", "terraform", "log_retention_allow.json")
            violations, counts = static_violations(args.repo_root, allowlist=allowlist)
            head = (f"Log group retention (static): {counts['log_groups']} log group(s), {counts['lambdas']} Lambda "
                    f"function(s) in {counts['folders']} folder(s); {counts['allowlisted']} Lambda(s) covered by "
                    "tools/terraform/log_retention_allow.json.")
            text, code = render(violations, head)
    except InputError as exc:
        text, code = f"Log group retention: ERROR, {exc} (fail closed).", 2
    print(text, file=sys.stderr if code else sys.stdout)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write("### Log group retention guard\n\n" + text + "\n\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
