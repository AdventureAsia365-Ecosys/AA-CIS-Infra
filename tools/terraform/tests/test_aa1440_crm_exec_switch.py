"""AA-1440: ECS Exec into the CRM services is a switch per service, off by default (break-glass only).

Static checks on the Terraform text: the module and root variables default to false and are never set in tfvars, the
service flags and the task-role exec grants follow them, and the agent session role and the CIS deploy role are denied
ECS Exec into any task tagged App = crm.
"""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ENV = ROOT / "modules" / "environment"
AA365 = ROOT / "accounts" / "aa365"

CRM_APP = (ENV / "crm_app.tf").read_text(encoding="utf-8")
CRM_WEB = (ENV / "crm_web.tf").read_text(encoding="utf-8")
ROOT_VARS = (AA365 / "crm_variables.tf").read_text(encoding="utf-8")
ENVIRONMENT = (AA365 / "environment.tf").read_text(encoding="utf-8")
TFVARS = (AA365 / "terraform.tfvars").read_text(encoding="utf-8")
AGENT = (AA365 / "agent_session.tf").read_text(encoding="utf-8")
CICD_SPLIT = (AA365 / "cicd_split.tf").read_text(encoding="utf-8")

SWITCHES = {"crm_api_execute_command_enabled": CRM_APP, "crm_web_execute_command_enabled": CRM_WEB}


def _block(text: str, header: str) -> str:
    start = text.index(header)
    end = re.search(r"^}", text[start:], re.M)
    assert end, header
    return text[start:start + end.end()]


def test_switches_default_off_in_module_and_root():
    for name, text in SWITCHES.items():
        for where in (text, ROOT_VARS):
            var = _block(where, f'variable "{name}"')
            assert "type        = bool" in var, name
            assert "default     = false" in var, name
        assert f"{name} = var.{name}" in ENVIRONMENT, name


def test_switches_are_never_set_in_tfvars():
    for name in SWITCHES:
        assert not re.search(rf"^\s*{name}\s*=", TFVARS, re.M), f"{name} opens a window only through -var"


def test_service_flags_follow_the_switches():
    assert "enable_execute_command = var.crm_api_execute_command_enabled" in _block(
        CRM_APP, 'resource "aws_ecs_service" "crm_api"')
    assert "enable_execute_command = var.crm_web_execute_command_enabled" in _block(
        CRM_WEB, 'resource "aws_ecs_service" "crm_web"')
    for text in (CRM_APP, CRM_WEB):
        assert "enable_execute_command = true" not in text


def test_exec_grants_exist_only_with_the_switch():
    api = _block(CRM_APP, 'resource "aws_iam_role_policy" "crm_ecs_task"')
    assert "concat(var.crm_api_execute_command_enabled ? local.crm_exec_statements : []" in api
    assert "ssmmessages" not in api  # the SSM channel lives only in local.crm_exec_statements
    web = _block(CRM_WEB, 'resource "aws_iam_role_policy" "crm_web_ecs_task"')
    assert "count = var.crm_web_execute_command_enabled ? 1 : 0" in web
    assert "Statement = local.crm_exec_statements" in web
    assert "to   = aws_iam_role_policy.crm_web_ecs_task[0]" in CRM_WEB  # no destroy-and-create of the live policy
    local = _block(CRM_APP, "locals {\n  crm_exec_statements")
    for sid in ("EcsExecSsmChannel", "EcsExecSessionLogDescribeGroups", "EcsExecSessionLogWrite"):
        assert sid in local, sid
    # nothing else in the CRM files grants the SSM channel
    for text in (CRM_APP, CRM_WEB):
        assert text.count("ssmmessages:OpenDataChannel") == (1 if text is CRM_APP else 0)


def test_agent_and_cis_deploy_role_are_denied_exec_into_crm_tasks():
    agent = _block(AGENT, '  statement {\n    sid       = "DenyEcsExecIntoCrmTasks"').replace("  ", " ")
    assert 'effect = "Deny"' in agent
    assert '["ecs:ExecuteCommand"]' in agent
    assert '"aws:ResourceTag/App"' in agent and '["crm"]' in agent
    i = CICD_SPLIT.index('Sid      = "DenyEcsExecIntoCrmTasks"')
    deny = CICD_SPLIT[i:i + 600]
    assert 'Effect   = "Deny"' in deny and '["ecs:ExecuteCommand"]' in deny
    assert '"aws:ResourceTag/App" = "crm"' in deny


def test_crm_tasks_carry_the_app_tag():
    # The deny keys on App = crm on the task: both services propagate their tags (App from local.crm_tags).
    for text, svc in ((CRM_APP, "crm_api"), (CRM_WEB, "crm_web")):
        assert 'propagate_tags' in _block(text, f'resource "aws_ecs_service" "{svc}"'), svc
        assert re.search(r'propagate_tags\s*=\s*"SERVICE"', _block(text, f'resource "aws_ecs_service" "{svc}"')), svc
