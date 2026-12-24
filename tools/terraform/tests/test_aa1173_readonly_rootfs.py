"""AA-1173 follow-up (S307): offline guards for the read-only root filesystem switches of the ECS task definitions.

What must hold:
1. One switch map at the account root (ecs_readonly_root_filesystem, keys validated) and every key consumed exactly
   where its task definition lives; tfvars uses only known keys.
2. Every aws_ecs_task_definition of accounts/ and modules/ goes through a switch (a new task definition cannot skip
   the hardening by accident), and the switch merges an empty list while off (the rendered JSON stays identical, no
   new revision for a workload that is not switched on).
3. Workloads with ECS Exec get writable /var/lib/amazon and /var/log/amazon (the SSM agent), as task volumes that
   exist only while the switch is on.
4. Images that run as uid 10001 (Booking, CRM, the Next.js servers) get tmpfs scratch mounts (a root-owned Fargate
   bind volume is not writable for them); tmpfs carries no mode / uid / gid option (default 1777), a positive size
   within a small cap, and only allowed options. The root-run CIS image and DB Migrate use bind volumes at /tmp.
5. The WordPress test sidecar of the Booking admin task is never merged with the switch.
6. DB Migrate (S309, the last switch) runs without ECS Exec, so its fragment needs no SSM agent paths.

Offline: reads the .tf files; no Terraform, no AWS. Run from the repo root:
    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1173_readonly_rootfs.py
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
ENV = ROOT / "modules" / "environment"
ECS = ROOT / "modules" / "ecs"

ROOT_FILE = (AA365 / "ecs_readonly_rootfs.tf").read_text(encoding="utf-8")
ENV_FILE = (ENV / "ecs_readonly_rootfs.tf").read_text(encoding="utf-8")
ECS_MAIN = (ECS / "main.tf").read_text(encoding="utf-8")
ECS_VARS = (ECS / "variables.tf").read_text(encoding="utf-8")
MAIN = (AA365 / "main.tf").read_text(encoding="utf-8")
ENVIRONMENT = (AA365 / "environment.tf").read_text(encoding="utf-8")
MIGRATOR = (AA365 / "db_migrator.tf").read_text(encoding="utf-8")
TFVARS = (AA365 / "terraform.tfvars").read_text(encoding="utf-8")

KEYS = ["cis_api", "cis_worker", "booking_api", "cis_admin", "booking_admin", "crm_api", "crm_web", "tripplanner_web",
        "db_migrate"]
ENV_KEYS = ["booking_api", "cis_admin", "booking_admin", "crm_api", "crm_web", "tripplanner_web"]
ALLOWED_TMPFS_OPTIONS = {"nosuid", "nodev", "noexec", "rw", "noatime", "nodiratime", "relatime"}
TMPFS_MAX_MIB = 128


def _block_after(text: str, start: int) -> str:
    """Text of the brace-balanced block whose opening brace is the first one at or after ``start``."""
    i = text.index("{", start)
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i : j + 1]
    raise AssertionError("unbalanced braces")


def _code(block: str) -> str:
    """The block without # comments, so a name in a comment does not count."""
    return "\n".join(line.split("#", 1)[0] for line in block.splitlines())


def _resource(text: str, kind: str, name: str) -> str:
    return _code(_block_after(text, text.index(f'resource "{kind}" "{name}"')))


def _local(text: str, name: str) -> str:
    """The expression of a local (up to the next local at the same indent)."""
    m = re.search(rf"^  {re.escape(name)}\s*=", text, re.M)
    assert m, name
    rest = text[m.end():]
    nxt = re.search(r"^  [a-z_]+\s*=", rest, re.M)
    end = re.search(r"^}", rest, re.M)
    stop = min(x.start() for x in (nxt, end) if x)
    return _code(rest[:stop])


def _all_task_definitions() -> list[tuple[Path, str, str]]:
    out = []
    for d in (ROOT / "accounts", ROOT / "modules"):
        for p in sorted(d.rglob("*.tf")):
            if ".terraform" in p.parts:
                continue
            text = p.read_text(encoding="utf-8")
            for m in re.finditer(r'resource "aws_ecs_task_definition" "([a-z0-9_]+)"', text):
                out.append((p, m.group(1), _code(_block_after(text, m.start()))))
    return out


# --- 1. switch map --------------------------------------------------------------------------------------------------

def test_root_variable_validates_exactly_the_known_keys():
    var = _block_after(ROOT_FILE, ROOT_FILE.index('variable "ecs_readonly_root_filesystem"'))
    assert "type        = map(bool)" in var
    assert "default     = {}" in var
    listed = re.findall(r'"([a-z_]+)"', _code(var.split("validation", 1)[1].split("error_message", 1)[0]))
    assert sorted(listed) == sorted(KEYS)


def test_every_key_is_consumed_where_its_task_definition_lives():
    module_ecs = _code(_block_after(MAIN, MAIN.index('module "ecs"')))
    assert 'readonly_root_filesystem_api    = lookup(var.ecs_readonly_root_filesystem, "cis_api", false)' in module_ecs
    assert 'readonly_root_filesystem_worker = lookup(var.ecs_readonly_root_filesystem, "cis_worker", false)' in module_ecs
    module_env = _code(_block_after(ENVIRONMENT, ENVIRONMENT.index('module "environment"')))
    assert "ecs_readonly_root_filesystem = var.ecs_readonly_root_filesystem" in module_env
    assert 'lookup(var.ecs_readonly_root_filesystem, "db_migrate", false)' in ROOT_FILE
    env_keys = _local(ENV_FILE, "readonly_root")
    assert sorted(re.findall(r'"([a-z_]+)"', env_keys)) == sorted(ENV_KEYS)
    for name in ("readonly_root_filesystem_api", "readonly_root_filesystem_worker"):
        var = _block_after(ECS_VARS, ECS_VARS.index(f'variable "{name}"'))
        assert "type        = bool" in var and "default     = false" in var, name


def test_tfvars_uses_only_known_keys():
    m = re.search(r"^ecs_readonly_root_filesystem\s*=\s*\{(.*?)^\}", TFVARS, re.M | re.S)
    assert m, "terraform.tfvars sets ecs_readonly_root_filesystem"
    pairs = re.findall(r"^\s*([a-z_]+)\s*=\s*(true|false)\s*$", _code(m.group(1)), re.M)
    assert pairs, "at least one switch"
    for key, _ in pairs:
        assert key in KEYS, key
    # The canary stays on once the rollout started.
    assert ("booking_api", "true") in pairs


# --- 2. every task definition goes through a switch, empty while off ------------------------------------------------

SWITCH_OF = {
    "api": "local.api_readonly_root...",
    "worker": "local.worker_readonly_root...",
    "booking": "local.readonly_root_booking_api...",
    "crm_api": "local.readonly_root_crm_api...",
    "crm_web": "local.readonly_root_crm_web...",
    "tripplanner_web": "local.readonly_root_tp_web...",
    "staff_web": "local.readonly_root_staff_web[each.key]...",
    "db_migrate": "local.db_migrate_readonly_root_container...",
}


# AA-1440: born read-only, no switch (a one-off task without ECS Exec, so no SSM agent paths to stage).
ALWAYS_READONLY = {"crm_ops_read": "local.readonly_root_tmpfs_tmp_python"}


def test_every_task_definition_merges_its_switch():
    found = {name: block for _, name, block in _all_task_definitions()}
    for name in ALWAYS_READONLY:
        block = found.pop(name, "")
        assert "readonlyRootFilesystem = true" in block, name
        assert ALWAYS_READONLY[name] in block, name
        assert "/var/lib/amazon" not in block and "readonly_root_exec" not in block, name
    assert sorted(found) == sorted(SWITCH_OF), "a new task definition needs a read-only root switch (AA-1173)"
    for name, block in found.items():
        assert SWITCH_OF[name] in block, name
        assert "merge({" in block, name


def test_switch_locals_are_empty_lists_while_off():
    pattern = re.compile(r"^\[for c in \[[^\]]+\] : c if [a-z_.\[\]\"]+\]$")
    pairs = [
        (ECS_MAIN, "api_readonly_root"), (ECS_MAIN, "worker_readonly_root"),
        (ENV_FILE, "readonly_root_booking_api"), (ENV_FILE, "readonly_root_crm_api"),
        (ENV_FILE, "readonly_root_crm_web"), (ENV_FILE, "readonly_root_tp_web"),
    ]
    for text, name in pairs:
        expr = " ".join(_local(text, name).split())
        assert pattern.match(expr), (name, expr)
    staff = " ".join(_local(ENV_FILE, "readonly_root_staff_web").split())
    assert "cis = [for c in [local.readonly_root_web_container] : c if local.readonly_root.cis_admin]" in staff
    assert "booking = [for c in [local.readonly_root_web_container] : c if local.readonly_root.booking_admin]" in staff
    mig = " ".join(_local(ROOT_FILE, "db_migrate_readonly_root_container").split())
    assert mig.endswith(": c if local.db_migrate_readonly_root]"), mig


def test_volumes_exist_only_while_the_switch_is_on():
    expected = {
        "api": "var.readonly_root_filesystem_api ? toset(local.readonly_root_volumes) : toset([])",
        "worker": "var.readonly_root_filesystem_worker ? toset(local.readonly_root_volumes) : toset([])",
        "booking": "local.readonly_root.booking_api ? toset(local.readonly_root_exec_volumes) : toset([])",
        "crm_api": "local.readonly_root.crm_api ? toset(local.readonly_root_exec_volumes) : toset([])",
        "crm_web": "local.readonly_root.crm_web ? toset(local.readonly_root_exec_volumes) : toset([])",
        "db_migrate": 'local.db_migrate_readonly_root ? toset(["tmp"]) : toset([])',
    }
    for _, name, block in _all_task_definitions():
        if name in expected:
            assert 'dynamic "volume"' in block, name
            assert f"for_each = {expected[name]}" in block, name
        else:
            # Next.js without ECS Exec: tmpfs only, no task volume.
            assert 'dynamic "volume"' not in block and "volume {" not in block, name


# --- 3. ECS Exec agent paths ------------------------------------------------------------------------------------------

def test_exec_services_get_the_agent_paths():
    for path in ("/var/lib/amazon", "/var/log/amazon"):
        assert f'containerPath = "{path}"' in _local(ECS_MAIN, "readonly_root_container"), path
        assert f'containerPath = "{path}"' in _local(ENV_FILE, "readonly_root_exec_mounts"), path
    assert "mountPoints            = local.readonly_root_exec_mounts" in _local(ENV_FILE, "readonly_root_python_exec_container")
    assert "mountPoints = local.readonly_root_exec_mounts" in _local(ENV_FILE, "readonly_root_web_exec_container")
    # The services with ECS Exec on must use an exec flavour.
    exec_on = {
        "booking": ("booking.tf", "readonly_root_booking_api", "readonly_root_python_exec_container"),
        "crm_api": ("crm_app.tf", "readonly_root_crm_api", "readonly_root_python_exec_container"),
        "crm_web": ("crm_web.tf", "readonly_root_crm_web", "readonly_root_web_exec_container"),
    }
    # AA-1440: the CRM services keep the exec flavour (the break-glass window needs the agent paths) but their flag is
    # a switch that is off by default.
    flag = {"booking": "true", "crm_api": "var.crm_api_execute_command_enabled",
            "crm_web": "var.crm_web_execute_command_enabled"}
    for svc, (fname, local_name, flavour) in exec_on.items():
        text = (ENV / fname).read_text(encoding="utf-8")
        assert f"enable_execute_command = {flag[svc]}" in _resource(text, "aws_ecs_service", svc), svc
        assert f"local.{flavour}" in _local(ENV_FILE, local_name), svc
    for fname, svc in (("staff_web.tf", "staff_web"), ("tripplanner_web.tf", "tripplanner_web")):
        text = (ENV / fname).read_text(encoding="utf-8")
        assert "enable_execute_command = false" in _resource(text, "aws_ecs_service", svc), svc
    for svc in ("api", "worker"):
        assert "enable_execute_command = true" in _resource(ECS_MAIN, "aws_ecs_service", svc), svc


def test_db_migrate_runs_without_ecs_exec():
    # AA-1173 (S309): the DB Migrate fragment carries no SSM agent volumes, which is only right while no migrator
    # run-task turns ECS Exec on (the agent cannot start on a read-only root without /var/lib/amazon and
    # /var/log/amazon). A run-task that adds the flag must add the agent paths to the fragment first.
    assert "/var/lib/amazon" not in _local(ROOT_FILE, "db_migrate_readonly_root_container")
    users = []
    for d in (ROOT / ".github" / "workflows", ROOT / ".github" / "scripts"):
        for p in sorted(d.iterdir()):
            if p.suffix not in (".yml", ".yaml", ".sh"):
                continue
            text = p.read_text(encoding="utf-8")
            if "migrator-task.sh" in text and "ecs run-task" in text:
                users.append(p.name)
                assert "enable-execute-command" not in text, p.name
    assert {"db-migrate.yml", "db-schema-dump.yml", "migration-apply.yml", "job-idle-gate.sh"} <= set(users), users


# --- 4. scratch mounts per image user --------------------------------------------------------------------------------

def test_non_root_images_use_tmpfs_without_mode_options():
    tmpfs = re.findall(r"\{ containerPath = \"([^\"]+)\", size = (\d+), mountOptions = \[([^\]]*)\] \}", ENV_FILE)
    assert {p for p, _, _ in tmpfs} == {"/tmp", "/app/.next/cache"}
    for path, size, opts in tmpfs:
        assert 0 < int(size) <= TMPFS_MAX_MIB, (path, size)
        options = set(re.findall(r'"([^"]+)"', opts))
        assert options <= ALLOWED_TMPFS_OPTIONS, (path, options)
        assert not any(o.startswith(("mode", "uid", "gid")) for o in options), (path, options)
    # No bind volume at /tmp in this module (root-owned 0755 is not writable for uid 10001).
    assert 'sourceVolume = "tmp"' not in _code(ENV_FILE)
    web = _local(ENV_FILE, "readonly_root_web_container")
    assert "local.readonly_root_tmpfs_next_cache" in web and "local.readonly_root_tmpfs_tmp_web" in web


def test_root_images_use_a_bind_volume_at_tmp():
    cis = _local(ECS_MAIN, "readonly_root_container")
    assert '{ sourceVolume = "tmp", containerPath = "/tmp", readOnly = false }' in cis
    assert '"tmp"' in _local(ECS_MAIN, "readonly_root_volumes")
    assert "linuxParameters" not in cis
    mig = _local(ROOT_FILE, "db_migrate_readonly_root_container")
    assert '{ sourceVolume = "tmp", containerPath = "/tmp", readOnly = false }' in mig
    for block in (cis, mig):
        assert "readonlyRootFilesystem = true" in block


# --- 5. the WordPress sidecar stays out ------------------------------------------------------------------------------

def test_wordpress_sidecar_is_not_switched():
    staff = (ENV / "staff_web.tf").read_text(encoding="utf-8")
    block = _resource(staff, "aws_ecs_task_definition", "staff_web")
    merged = block.split("merge({", 1)[1].split("local.readonly_root_staff_web[each.key]...)", 1)[0]
    assert "test_wp" not in merged
    assert "local.test_wp_container_definitions" in block.split("local.readonly_root_staff_web[each.key]...)", 1)[1]
    test_wp = (ENV / "test_wp.tf").read_text(encoding="utf-8")
    assert "readonlyRootFilesystem" not in _code(test_wp)
