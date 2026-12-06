"""AA-1280 (S306): offline guards for TripPlanner's Bedrock hop on acc1 (modules/environment/tripplanner_llm_acc1.tf,
the assembly Lambda env in tripplanner.tf and the trust statement of accounts/acc1-bedrock/main.tf).

1. The TripPlanner Lambda role's grant is least privilege: one statement, sts:AssumeRole only, on exactly acc1's
   AA1-Bedrock-Invoker built from var.bedrock_acct_payer (no literal account ID in the module file).
2. The switch is off by default, needs the acc1 ID, and terraform.tfvars turns it on; the root passes it on.
3. The assembly Lambda (never the browse Lambda: acc1 has no embedding deployment) gets BEDROCK_ACCT_PAYER (empty when
   off), BEDROCK_ROLE_NAME_PAYER and BEDROCK_EXTERNAL_ID_PAYER.
4. The acc1 trust names the TripPlanner Lambda role (its name as tripplanner.tf builds it for dev) with TripPlanner's
   own ExternalId, equal to the module's and different from the CIS and CRM ones; the trust inventory acknowledges it.
5. Review S306 (root ADR 0009 decision 10: no global. profile for a TripPlanner stage): the invoker role grants the us.
   profiles of TripPlanner's Claude models (local.tp_us_models), each a known chat model.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1280_tripplanner_acc1.py
"""
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ENV_MODULE = ROOT / "modules" / "environment"
ACC1 = (ROOT / "accounts" / "acc1-bedrock" / "main.tf").read_text(encoding="utf-8")
GRANT = (ENV_MODULE / "tripplanner_llm_acc1.tf").read_text(encoding="utf-8")
TP = (ENV_MODULE / "tripplanner.tf").read_text(encoding="utf-8")
TFVARS = (ROOT / "accounts" / "aa365" / "terraform.tfvars").read_text(encoding="utf-8")
ROOT_ENV = (ROOT / "accounts" / "aa365" / "environment.tf").read_text(encoding="utf-8")
ROOT_VARS = (ROOT / "accounts" / "aa365" / "tripplanner_variables.tf").read_text(encoding="utf-8")
ALLOW = json.loads((ROOT / "tools" / "terraform" / "iam_trust_allowlist.json").read_text(encoding="utf-8"))


def _block(text: str, opener: str) -> str:
    start = text.index(opener)
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start : i + 1]
    raise AssertionError(f"unclosed block: {opener}")


def _local(text: str, name: str) -> str:
    m = re.search(rf'^\s*{name}\s*=\s*"([^"]*)"', text, re.M)
    assert m, f"local {name} not found"
    return m.group(1)


class TripPlannerAcc1Grant(unittest.TestCase):
    def test_one_assume_role_statement_on_the_acc1_invoker_only(self) -> None:
        body = _block(GRANT, 'resource "aws_iam_role_policy" "tripplanner_lambda_llm_acc1" {')
        self.assertIn("count = local.tp_llm_acc1_on ? 1 : 0", body)
        self.assertIn("role = aws_iam_role.tripplanner_lambda_exec.id", body)
        self.assertEqual(body.count("Sid "), 1)
        self.assertRegex(body, r'Action\s*=\s*"sts:AssumeRole"\n')
        self.assertIn("Resource = local.tp_llm_acc1_role_arn", body)
        self.assertNotIn("*", re.sub(r"#.*", "", body))
        self.assertEqual(
            _local(GRANT, "tp_llm_acc1_role_arn"),
            "arn:aws:iam::${var.bedrock_acct_payer}:role/${local.tp_llm_acc1_role_name}",
        )
        self.assertEqual(_local(GRANT, "tp_llm_acc1_role_name"), "AA1-Bedrock-Invoker")
        self.assertIsNone(re.search(r"(?<![0-9])\d{12}(?![0-9])", GRANT), "no literal account id")

    def test_the_switch_needs_the_acc1_id_and_is_on_for_dev(self) -> None:
        var = _block(GRANT, 'variable "tripplanner_llm_acc1_enabled" {')
        self.assertIn("default     = false", var)
        self.assertIn('tp_llm_acc1_on = var.tripplanner_llm_acc1_enabled && var.bedrock_acct_payer != ""', GRANT)
        self.assertRegex(TFVARS, r"(?m)^tripplanner_llm_acc1_enabled = true$")
        self.assertIn('variable "tripplanner_llm_acc1_enabled" {', ROOT_VARS)
        self.assertRegex(ROOT_ENV, r"tripplanner_llm_acc1_enabled\s*=\s*var\.tripplanner_llm_acc1_enabled")


class TripPlannerAcc1Env(unittest.TestCase):
    def test_the_account_is_empty_when_off(self) -> None:
        self.assertIn('tp_llm_acc1_account = local.tp_llm_acc1_on ? var.bedrock_acct_payer : ""', GRANT)

    def test_only_the_assembly_lambda_gets_the_env(self) -> None:
        assembly = _block(TP, 'resource "aws_lambda_function" "tripplanner_assembly" {')
        browse = _block(TP, 'resource "aws_lambda_function" "tripplanner_browse" {')
        self.assertRegex(assembly, r"BEDROCK_ACCT_PAYER\s*=\s*local\.tp_llm_acc1_account\n")
        self.assertRegex(assembly, r"BEDROCK_ROLE_NAME_PAYER\s*=\s*local\.tp_llm_acc1_role_name\n")
        self.assertRegex(assembly, r"BEDROCK_EXTERNAL_ID_PAYER\s*=\s*local\.tp_llm_acc1_external_id\n")
        self.assertNotIn("PAYER", browse)


class Acc1Trust(unittest.TestCase):
    def _statement(self, sid: str) -> str:
        m = re.search(rf'\{{\s*Sid\s*=\s*"{sid}"(.*?)\n      \}}', ACC1, re.S)
        assert m, sid
        return m.group(1)

    def test_the_tripplanner_statement_names_the_lambda_role_with_its_own_external_id(self) -> None:
        tp = self._statement("AllowAcc2TripPlannerLambdaAssume")
        self.assertIn('Action    = "sts:AssumeRole"', tp)
        self.assertIn('"sts:ExternalId" = local.tp_external_id', tp)
        role = re.search(r'Principal = \{ AWS = "arn:aws:iam::\d{12}:role/([^"]+)" \}', tp)
        assert role
        # tripplanner.tf: "${local.tp_name_prefix}-lambda-exec", tp_name_prefix = "aa-tripplanner-${var.environment}"
        self.assertIn('tp_name_prefix = "aa-tripplanner-${var.environment}"', TP)
        self.assertIn('name                 = "${local.tp_name_prefix}-lambda-exec"', TP)
        self.assertEqual(role.group(1), "aa-tripplanner-dev-lambda-exec")

    def test_the_external_ids_match_and_differ_from_the_others(self) -> None:
        self.assertEqual(_local(ACC1, "tp_external_id"), _local(GRANT, "tp_llm_acc1_external_id"))
        others = {_local(ACC1, "external_id"), _local(ACC1, "crm_external_id")}
        self.assertNotIn(_local(ACC1, "tp_external_id"), others)

    def test_the_trust_inventory_acknowledges_the_lambda_role(self) -> None:
        [entry] = [a for a in ALLOW["acknowledged"] if a["match"] == "accounts/acc1-bedrock:aws_iam_role.bedrock_invoker"]
        self.assertIn("arn:*:iam::*:role/aa-tripplanner-dev-lambda-exec", entry["principal"])


class Acc1TripPlannerUsProfiles(unittest.TestCase):
    def _list(self, name: str) -> list[str]:
        m = re.search(rf"^\s*{name}\s*=\s*\[(.*?)\]", ACC1, re.M | re.S)
        assert m, f"local {name} not found"
        return re.findall(r'"([^"]+)"', m.group(1))

    def test_the_tripplanner_us_models_are_its_claude_route_and_known_chat_models(self) -> None:
        tp = self._list("tp_us_models")
        self.assertEqual(
            tp,
            ["anthropic.claude-sonnet-5-5", "anthropic.claude-sonnet-4-6", "anthropic.claude-haiku-4-5-20251001-v1:0"],
        )
        self.assertTrue(set(tp) <= set(self._list("chat_models")), "the foundation-model forms come from chat_models")

    def test_the_policy_grants_their_us_profile(self) -> None:
        self.assertRegex(ACC1, r"for m in distinct\(concat\(local\.crm_us_models, local\.tp_us_models\)\)")
        self.assertIn("inference-profile/us.${m}", ACC1)
        self.assertIn("decision 10", GRANT)


if __name__ == "__main__":
    unittest.main()
