"""AA-1117 (S309, root go-live gate GL-20; tech lead decision sec-Q12 of S295): the Terraform floors of the CRM
lifecycle deletes (LIFECYCLE_DRY_RUN) and of the audit partition drop (AUDIT_RETENTION_DRY_RUN) are variables like the
job-row floor (crm_job_retention_dry_run, AA-1112 S284), not literals in the task definition.

Offline, no Terraform run, no AWS: reads the .tf files (comments stripped) and terraform.tfvars. What must hold:
1. The CRM API task definition reads each floor from its variable, never a literal.
2. Each variable is declared in the root and in the module with default "true" (a new environment never deletes until a
   human turns the floor off) and a validation that accepts only "true" or "false".
3. The root passes each variable through to module.environment.
4. Dev (accounts/aa365/terraform.tfvars) sets each floor to "false": the maker-checker admin switches of AA-Partner
   (crm.retention.lifecycle_dry_run, crm.retention.audit_dry_run, seeded on) stay the second key.
"""
from __future__ import annotations

import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
MODULE = ROOT / "modules" / "environment"

FLOORS = {
    "LIFECYCLE_DRY_RUN": "crm_lifecycle_dry_run",
    "AUDIT_RETENTION_DRY_RUN": "crm_audit_retention_dry_run",
    "JOB_RETENTION_DRY_RUN": "crm_job_retention_dry_run",
}


def _code(text: str) -> str:
    """The text without # comments, so a name mentioned in a comment does not count."""
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _read(path: Path) -> str:
    return _code(path.read_text(encoding="utf-8"))


def _block(text: str, header: str) -> str:
    start = text.index(header)
    i = text.index("{", start)
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[start : j + 1]
    raise AssertionError(f"unbalanced braces after {header}")


@pytest.mark.parametrize("env_name,variable", sorted(FLOORS.items()))
def test_task_definition_reads_the_floor_from_its_variable(env_name: str, variable: str) -> None:
    text = _read(MODULE / "crm_app.tf")
    entries = re.findall(rf'\{{\s*name\s*=\s*"{env_name}"\s*,\s*value\s*=\s*([^}}]+?)\s*\}}', text)
    assert entries == [f"var.{variable}"], f"{env_name} must be set once, from var.{variable}: {entries}"


@pytest.mark.parametrize("path", ["accounts/aa365/crm_variables.tf", "modules/environment/crm_inputs.tf"])
@pytest.mark.parametrize("variable", sorted(FLOORS.values()))
def test_variable_defaults_to_dry_run_and_validates(path: str, variable: str) -> None:
    block = _block(_read(ROOT / path), f'variable "{variable}" {{')
    assert re.search(r'^\s*default\s*=\s*"true"\s*$', block, re.M), f"{variable} in {path} must default to \"true\""
    assert re.search(r'^\s*type\s*=\s*string\s*$', block, re.M)
    assert f'contains(["true", "false"], var.{variable})' in block


@pytest.mark.parametrize("variable", sorted(FLOORS.values()))
def test_root_passes_the_floor_through(variable: str) -> None:
    text = _read(AA365 / "environment.tf")
    assert re.search(rf"^\s*{variable}\s*=\s*var\.{variable}\s*$", text, re.M), f"{variable} is not passed through"


@pytest.mark.parametrize("variable", sorted(FLOORS.values()))
def test_dev_turns_the_floor_off(variable: str) -> None:
    text = _read(AA365 / "terraform.tfvars")
    values = re.findall(rf'^\s*{variable}\s*=\s*"([a-z]+)"\s*$', text, re.M)
    assert values == ["false"], f"Dev must set {variable} = \"false\" once: {values}"
