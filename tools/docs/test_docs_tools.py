"""Unit tests for the docs lint tools (AA-888). Run: python -m unittest discover -s tools/docs -p 'test_*.py'.

Each check gets one passing and one failing fixture, so a change to a regex that silently stops
catching (or starts flagging everything) fails CI. The Done-when of AA-888 asks that a PR adding an
`sg-` ID or a backslash-continued `aws` command fails; these fixtures pin that behaviour.

The same files run in AA-Ecosys, AA-Booking and AA-CIS-Infra (tools/docs/README.md). The public repos
scan every tracked file for literal resource IDs (AA-902), so the fake IDs below are assembled at run
time and never appear whole in this file.
"""

from __future__ import annotations

import contextlib
import datetime as dt
import io
import shutil
import tempfile
import textwrap
import unittest
from pathlib import Path

import check_adr_index
import check_docs_text
import docslib

HERE = Path(__file__).resolve().parent

# Fake IDs, split so that no repo-wide resource-ID scan sees a literal one in this file.
SG = "sg-" + "0123456789abcdef0"
SUBNET = "subnet-" + "0a1b2c3d"
POOL = "us-west-1_" + "AbCdEfGhI"
APIGW = "abc123defg" + ".execute-api."
SCHEMA = HERE.parents[1] / "docs" / "templates" / "frontmatter.schema.json"

GOOD_FM = """\
---
id: OPS-02
title: Roll back a deploy
type: how-to
status: active
owner: nghiep
last_reviewed: 2026-10-19
review_every_days: 30
last_tested: 2026-01-01
tested_where: dev-acc2
---

# Roll back a deploy
"""


class TempRepo(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)

    def write(self, rel: str, text: str) -> None:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(textwrap.dedent(text), encoding="utf-8")

    def run_quiet(self, fn, *args):
        with contextlib.redirect_stdout(io.StringIO()):
            return fn(*args)


class AwsMultilineTest(TempRepo):
    def test_backslash_continuation_fails(self) -> None:
        self.write("docs/ops/x.md", "```bash\naws ecs update-service --cluster c \\\n  --service s\n```\n")
        self.write("skill/s/SKILL.md", "URL=$(aws s3 presign s3://b/k \\\n  --expires-in 300)\n")
        found = check_docs_text.check_aws_multiline(self.root, ["docs/ops/x.md", "skill/s/SKILL.md"])
        self.assertEqual([(f.path, f.line) for f in found], [("docs/ops/x.md", 2), ("skill/s/SKILL.md", 1)])

    def test_single_line_and_other_tools_pass(self) -> None:
        self.write("docs/ops/x.md", textwrap.dedent("""\
            aws ecs list-tasks --cluster c --profile aa365-admin --region us-west-1
            docker run --rm \\
              image
            Use the AWS console. \\
            aws s3 ls s3://b/ \\  docs-lint: ignore
            """))
        self.assertEqual(check_docs_text.check_aws_multiline(self.root, ["docs/ops/x.md"]), [])

    def test_journals_are_out_of_scope(self) -> None:
        self.write("docs/sessions/2026-01-01-x.md", "aws ecs update-service \\\n  --x\n")
        self.write("docs/ops/y.md", "ok\n")
        files = check_docs_text._select(self.root, check_docs_text.AWS_SCOPE, [])
        self.assertEqual(files, ["docs/ops/y.md"])


class ResourceIdTest(TempRepo):
    def ids(self, line: str) -> list[str]:
        self.write("docs/ops/x.md", line + "\n")
        return [f.message.split("'")[1] for f in check_docs_text.check_resource_ids(self.root, ["docs/ops/x.md"])]

    def test_flags_literal_ids(self) -> None:
        self.assertEqual(self.ids(f"Open {SG} on 5432."), [SG])
        self.assertEqual(self.ids(SUBNET), [SUBNET])
        self.assertEqual(self.ids("Account 123456789012 owns it."), ["123456789012"])
        self.assertEqual(self.ids("arn:aws:iam::123456789012:role/x"), ["arn:aws:iam::123456789012:"])
        self.assertEqual(self.ids(f"pool {POOL}"), [POOL])
        self.assertEqual(self.ids(f"https://{APIGW}us-west-1.amazonaws.com"), [APIGW])

    def test_outside_mail_addresses_are_a_blockable_kind(self) -> None:
        # AA-1185 (S295 audit SA-40): a personal mailbox or a vendor's staff address; company and test domains pass,
        # and so does code that only looks like an address (a decorator, a version pin).
        personal = "someone.root" + "@" + "gmail.com"
        vendor = "first.last" + "@" + "reseller-example.com.sg"
        self.assertEqual(self.ids(f"Root mail {personal}."), [personal])
        self.assertEqual(self.ids(f"Ask {vendor}"), [vendor])
        for ok in ("ops@adventure.asia", "no-reply@lumiguides.it.com", "e2e@e2e-mail.lumiguides.it.com",
                   "x@example.com", "noreply@anthropic.com", "n@router.get", "aa729@1.4.0", "eslint@8.57.1"):
            self.assertEqual(self.ids(ok), [], ok)
        self.write("docs/ops/mail.md", f"{personal}\n")
        args = ["resource-ids", "docs/ops/mail.md", "--mode", "warn", "--root", str(self.root)]
        self.assertEqual(self.run_quiet(check_docs_text.main, args), 0)
        self.assertEqual(self.run_quiet(check_docs_text.main, args + ["--block", "mail"]), 1)

    def test_load_balancer_ids_are_a_blockable_kind(self) -> None:
        # AA-1118 (S282 R26): the 16-hex id after app/<name>/ or targetgroup/<name>/ is an identifier; {masked} passes.
        lb = "app/aa-test-alb/" + "0123456789abcdef"
        self.assertEqual(self.ids(f"[LoadBalancer={lb}]"), [lb])
        self.assertEqual(self.ids("[LoadBalancer=app/aa-test-alb/{masked}]"), [])
        self.write("docs/ops/lb.md", f"{lb}\n")
        args = ["resource-ids", "docs/ops/lb.md", "--mode", "warn", "--block", "elb", "--root", str(self.root)]
        self.assertEqual(self.run_quiet(check_docs_text.main, args), 1)

    def test_names_and_conventions_pass(self) -> None:
        self.assertEqual(self.ids("Bucket aa-cis-bronze-123456789012 and aa-cis-api-sg."), [])
        self.assertEqual(self.ids("Run 20261019123045 at 2026-10-19; sg-xyz is a name."), [])
        self.assertEqual(self.ids(f"{SG} <!-- docs-lint: ignore -->"), [])

    def test_exempt_and_generated_files_are_skipped(self) -> None:
        self.write("docs/onboarding.md", "| acc2 | 123456789012 |\n")
        self.write("docs/gen.md", f"<!-- GENERATED by x from y@z - do not edit -->\n{SG}\n")
        found = check_docs_text.check_resource_ids(self.root, ["docs/onboarding.md", "docs/gen.md"])
        self.assertEqual(found, [])

    def test_warn_mode_exits_zero_error_mode_exits_one(self) -> None:
        self.write("docs/ops/x.md", f"{SG}\n")
        args = ["resource-ids", "docs/ops/x.md", "--root", str(self.root)]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_docs_text.main(args + ["--mode", "warn"]), 0)
        self.assertTrue(out.getvalue().startswith("::warning file=docs/ops/x.md,line=1,"))  # GitHub's level name
        self.assertEqual(self.run_quiet(check_docs_text.main, args + ["--mode", "error"]), 1)

    def test_block_keeps_chosen_kinds_failing_in_warn_mode(self) -> None:
        # Infra (private): VPC IDs and API Gateway hosts fail, ARNs and account IDs only warn.
        self.write("docs/ops/arn.md", "arn:aws:iam::123456789012:role/x\n")
        self.write("docs/ops/sg.md", f"{SG}\n")
        block = ["--mode", "warn", "--block", "vpc,apigw", "--root", str(self.root)]
        self.assertEqual(self.run_quiet(check_docs_text.main, ["resource-ids", "docs/ops/arn.md"] + block), 0)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_docs_text.main(["resource-ids", "docs/ops/sg.md"] + block), 1)
        self.assertTrue(out.getvalue().startswith("::error file=docs/ops/sg.md,line=1,"))
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            check_docs_text.main(["resource-ids", "--block", "sgs", "--root", str(self.root)])

    def test_spec_scope_fails_in_error_mode_and_is_in_the_aws_scope(self) -> None:
        # AA-1137: specs ship in the public app repos, so the docs lint scans .kiro/specs in error mode.
        self.write(".kiro/specs/AA-1-x/requirements.md", f"Open {SG}.\n")
        self.write("docs/ops/y.md", f"{SG}\n")
        args = ["resource-ids", "--mode", "error", "--scope", ".kiro/specs", "--root", str(self.root)]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_docs_text.main(args), 1)
        self.assertIn(".kiro/specs/AA-1-x/requirements.md", out.getvalue())
        self.assertNotIn("docs/ops/y.md", out.getvalue())
        self.assertIn(".kiro/specs", check_docs_text.AWS_SCOPE)


class AllMarkdownScopeTest(TempRepo):
    def test_all_scans_root_pages_and_skips_journals(self) -> None:
        # App and Infra repos keep pages at the root (README.md, CONTEXT.md), outside the default scope.
        self.write("README.md", "aws s3 sync dist s3://b/k \\\n  --delete\n")
        self.write("backend/README.md", "ok\n")
        self.write("docs/implementation-notes/AA-1.md", "aws s3 ls \\\n")
        args = ["aws-multiline", "--root", str(self.root)]
        self.assertEqual(self.run_quiet(check_docs_text.main, args), 0)  # default scope: docs, skill, ...
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_docs_text.main(args + ["--all"]), 1)
        self.assertIn("::error file=README.md,line=1,", out.getvalue())
        self.assertNotIn("implementation-notes", out.getvalue())
        self.assertIn("aws-multiline: 2 files checked, 1 errors", out.getvalue())


class RetiredPhrasesTest(TempRepo):
    """AA-1134: phrases that describe a retired thing as live (the S283 docs audit, AA-1118 lint slice 1)."""

    def found(self, text: str, rel: str = "docs/ops/x.md") -> list[str]:
        self.write(rel, text)
        return [f.message.split("'")[1] for f in check_docs_text.check_retired_phrases(self.root, [rel])]

    def test_each_retired_phrase_is_flagged(self) -> None:
        self.assertEqual(self.found("Chat models run on acc3 only.\n"), ["acc3 only"])
        self.assertEqual(self.found("The smoke waits for the Vercel preview.\n"), ["Vercel preview"])
        self.assertEqual(self.found("Edit `portal/` for tenant pages.\n"), ["`portal/`"])
        self.assertEqual(self.found("Roll back aa-crm-dev-portal.\n"), ["aa-crm-dev-portal"])
        self.assertEqual(self.found("Exempt kinds: bk_inquiry_pull.\n"), ["bk_inquiry_pull"])
        self.assertEqual(self.found("Dev keeps 7-day PITR backups.\n"), ["7-day PITR"])
        self.assertEqual(self.found("Automated backups 7 days, encrypted.\n"), ["Automated backups 7 days"])

    def test_aa1118_phrases_are_flagged(self) -> None:
        # Bedrock on acc3 alone, acc1 "removed" without its S278 role (also when the sentence wraps), develop, :latest
        self.assertEqual(self.found("Model calls run on Amazon Bedrock in acc3; see the map.\n"),
                         ["Model calls run on Amazon Bedrock in acc3"])
        self.assertEqual(self.found("Holds the LLM account (acc3) and the management account.\n"),
                         ["the LLM account (acc3)"])
        self.assertEqual(self.found("acc1 (a personal account) was removed from the ecosystem on 2026-10-28.\n"),
                         ["acc1 (a personal account) was removed from the ecosystem"])
        self.assertEqual(self.found("Profiles differ. acc1 is no longer part of\nthe ecosystem (AA-998).\n"),
                         ["acc1 is no longer part of"])
        self.assertEqual(self.found("Open the PR against `develop`.\n"), ["`develop`"])
        self.assertEqual(self.found("Deploy the image aa-cis-dev-api:latest.\n"), ["aa-cis-dev-api:latest"])

    def test_aa1118_phrases_pass_with_todays_fact(self) -> None:
        self.assertEqual(self.found("Bedrock runs on acc1 first and in acc3 behind it.\n"), [])
        self.assertEqual(self.found("Chat models in acc3 are the fallback.\n"), [])
        self.assertEqual(self.found("acc1 was removed from the ecosystem on 2026-10-28 (AA-998);\n"
                                    "since 2026-11-12 it serves the Bedrock chat models (S278).\n"), [])
        self.assertEqual(self.found("No `develop` branch: trunk-based.\n"), [])
        self.assertEqual(self.found("Tags are immutable; never :latest.\n"), [])
        self.assertEqual(self.found("Tenant exports are kept 7 days; the backup's 7 days end first.\n"), [])
        self.assertEqual(self.found("1. ~~**Vercel Preview** secret~~ closed.\n"), [])

    def test_aa1282_phrases_are_flagged(self) -> None:
        # The S300 audit's stale sources of truth: the whole-call route claim, the unscheduled drill, d10 "Proposed".
        self.assertEqual(self.found("Chat model calls run on Amazon Bedrock in acc1 first, with acc3 behind it.\n"),
                         ["Chat model calls run on Amazon Bedrock in acc1 first"])
        self.assertEqual(self.found("| Monthly failover drill | **Not scheduled** | none |\n"),
                         ["failover drill | **Not scheduled"])
        self.assertEqual(self.found("The scope of ADR 0009 decision 10 is still Proposed.\n"),
                         ["decision 10 is still Proposed"])

    def test_aa1282_phrases_pass_with_todays_fact(self) -> None:
        # The order among the Bedrock accounts is right; a line naming the family or the vendor API is right.
        self.assertEqual(self.found("Bedrock chat runs on acc1 first and acc3 behind it.\n"), [])
        self.assertEqual(self.found("Everything runs on acc2 except the Bedrock LLM calls, which run on acc1 first.\n"),
                         [])
        self.assertEqual(self.found("Chat model calls: Claude on the Anthropic API, GPT calls on acc1 first.\n"), [])
        self.assertEqual(self.found("The failover drill ran on 29/11; the next is scheduled monthly.\n"), [])
        self.assertEqual(self.found("Decisions 11 and 12 are Proposed; decision 10 is Accepted.\n"), [])

    def test_llms_txt_names_every_workspace_repo(self) -> None:
        tree = ("├── apps/\n│   ├── AA-Harbour/   → app\n│   └── AA-Lighthouse/ → site\n├── infra/\n"
                "│   └── AA-Dock-Infra/ → Terraform\n")
        self.assertEqual(check_docs_text.workspace_repos(tree), ["AA-Harbour", "AA-Lighthouse", "AA-Dock-Infra"])
        self.write(".claude/CLAUDE.md", "## WORKSPACE STRUCTURE\n" + tree)
        self.write("docs/llms.txt", "# X\n\n> AA-Harbour and AA-Dock-Infra.\n")
        messages = [f.message for f in check_docs_text.check_llms_repos(self.root)]
        self.assertEqual(len(messages), 1)
        self.assertIn("AA-Lighthouse is in the workspace", messages[0])
        self.write("docs/llms.txt", "# X\n\n> AA-Harbour, AA-Lighthouse and AA-Dock-Infra.\n")
        self.assertEqual(self.run_quiet(check_docs_text.main, ["llms-repos", "--root", str(self.root)]), 0)
        self.write(".claude/CLAUDE.md", "no tree here\n")
        self.assertEqual(self.run_quiet(check_docs_text.main, ["llms-repos", "--root", str(self.root)]), 1)

    def test_scope_narrows_the_retired_check(self) -> None:
        self.write("docs/ops/x.md", "Runs on acc3 only.\n")
        self.write("skill/s/SKILL.md", "Runs on acc3 only.\n")
        args = ["retired-phrases", "--mode", "error", "--scope", "docs", "--root", str(self.root)]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_docs_text.main(args), 1)
        self.assertIn("docs/ops/x.md", out.getvalue())
        self.assertNotIn("skill/s/SKILL.md", out.getvalue())

    def test_history_fences_ignore_and_true_statements_pass(self) -> None:
        self.assertEqual(self.found("bk_inquiry_pull was retired by the B2B model.\n"), [])
        self.assertEqual(self.found("Vercel previews are no longer used.\n"), [])
        self.assertEqual(self.found("```text\nbk_inquiry_pull\n```\n"), [])
        self.assertEqual(self.found("acc3 only <!-- docs-lint: ignore -->\n"), [])
        self.assertEqual(self.found("The client reads acc2 and acc3 only.\n"), [])
        self.assertEqual(self.found("Backups are kept 14 days; logs 7 days.\n"), [])

    def test_records_and_generated_pages_are_skipped(self) -> None:
        self.assertEqual(self.found("Runs on acc3 only.\n", "docs/adr/0001-x.md"), [])
        self.assertEqual(self.found("Runs on acc3 only.\n", "docs/linear-export/p/AA-1.md"), [])
        self.assertEqual(self.found("<!-- GENERATED by x -->\nRuns on acc3 only.\n"), [])

    def test_warn_mode_exits_zero_error_mode_exits_one(self) -> None:
        self.write("docs/ops/x.md", "Runs on acc3 only.\n")
        args = ["retired-phrases", "docs/ops/x.md", "--root", str(self.root)]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_docs_text.main(args + ["--mode", "warn"]), 0)
        self.assertTrue(out.getvalue().startswith("::warning file=docs/ops/x.md,line=1,title=Retired phrase"))
        self.assertEqual(self.run_quiet(check_docs_text.main, args + ["--mode", "error"]), 1)


class AdrIndexTest(TempRepo):
    def test_valid_index_passes(self) -> None:
        self.write("docs/adr/0001-a.md", "# A\n\n- **Status:** Accepted (01/10/2026, S200).\n")
        self.write("docs/adr/0002-b.md", "---\nstatus: proposed\n---\n\n# B\n")
        self.write("docs/adr/0003-c.md", "# C\n\n## Status\n\n**Superseded** by 0004.\n")
        self.write("docs/adr/README.md", "[0001](0001-a.md) [0002](0002-b.md) [0003](0003-c.md)\n")
        self.assertEqual(check_adr_index.check(self.root / "docs/adr", self.root), [])

    def test_missing_status_bad_status_and_unlisted_adr_fail(self) -> None:
        self.write("docs/adr/0001-a.md", "# A\n\nNo status here.\n")
        self.write("docs/adr/0002-b.md", "# B\n\n- **Status:** Maybe later\n")
        self.write("docs/adr/README.md", "[0001](0001-a.md)\n")
        titles = sorted(f.title + ":" + f.path for f in check_adr_index.check(self.root / "docs/adr", self.root))
        self.assertEqual(titles, ["ADR index:docs/adr/README.md", "ADR status:docs/adr/0001-a.md",
                                  "ADR status:docs/adr/0002-b.md"])


try:
    import check_frontmatter
except ImportError:  # PyYAML / jsonschema missing: the CI job installs them
    check_frontmatter = None


@unittest.skipIf(check_frontmatter is None, "needs PyYAML and jsonschema (tools/docs/requirements.txt)")
class FrontMatterTest(TempRepo):
    def setUp(self) -> None:
        super().setUp()
        (self.root / "docs/templates").mkdir(parents=True)
        shutil.copy(SCHEMA, self.root / "docs/templates/frontmatter.schema.json")

    def errors(self) -> list[str]:
        pages, parse_errors = check_frontmatter.load_pages(self.root)
        return [f.message for f in parse_errors + check_frontmatter.validate(self.root, pages)]

    def test_root_context_page_is_checked(self) -> None:
        self.write("CONTEXT.md", GOOD_FM.replace("type: how-to", "type: repo-context"))
        self.write("README.md", "---\nnot: checked\n---\n")
        msgs = self.errors()
        self.assertEqual(len(msgs), 1)
        self.assertIn("'repo-context' is not one of", msgs[0])

    def test_valid_page_passes(self) -> None:
        self.write("docs/ops/rollback.md", GOOD_FM)
        self.write("docs/sessions/2026-01-01-x.md", "# No front-matter in journals\n")
        self.assertEqual(self.errors(), [])

    def test_schema_violations_fail(self) -> None:
        self.write("docs/a.md", GOOD_FM.replace("last_reviewed", "last-reviewed"))
        self.write("docs/b.md", GOOD_FM.replace("status: active", "status: superseded").replace("OPS-02", "OPS-03"))
        self.write("docs/c.md", GOOD_FM.replace("id: OPS-02", "id: ops-2"))
        self.write("docs/d.md", "---\nid: [unclosed\n---\n")
        self.write("docs/e.md", "---\nid: OPS-09\n")
        msgs = " | ".join(self.errors())
        self.assertIn("'last_reviewed' is a required property", msgs)
        self.assertIn("'superseded_by' is a required property", msgs)
        self.assertIn("does not match", msgs)
        self.assertIn("YAML does not parse", msgs)
        self.assertIn("never closed", msgs)

    def test_duplicate_ids_fail_templates_do_not(self) -> None:
        self.write("docs/ops/a.md", GOOD_FM)
        self.write("docs/ops/b.md", GOOD_FM)
        self.write("docs/templates/runbook.md", GOOD_FM)
        self.write("docs/templates/how-to.md", GOOD_FM)
        msgs = self.errors()
        self.assertEqual([m for m in msgs if "duplicate id" in m], ["duplicate id OPS-02 (also in docs/ops/a.md)"])

    def test_runbook_states_last_tested(self) -> None:
        # AA-1118: a runbook page needs a date (with where and what) or `untested`; null and a missing key fail.
        tested = GOOD_FM.replace("tested_where: dev-acc2\n", "tested_where: dev-acc2\ntested_evidence: docs/audits/x/\n")
        self.write("docs/ops/runbooks/ok-date.md", tested.replace("OPS-02", "OPS-02-a"))
        self.write("docs/ops/runbooks/ok-untested.md",
                   GOOD_FM.replace("OPS-02", "OPS-02-b").replace("last_tested: 2026-01-01\ntested_where: dev-acc2\n",
                                                                "last_tested: untested\n"))
        self.write("docs/ops/runbooks/null.md", GOOD_FM.replace("OPS-02", "OPS-02-c").replace(
            "last_tested: 2026-01-01", "last_tested: null"))
        self.write("docs/ops/runbooks/missing.md", GOOD_FM.replace("OPS-02", "OPS-02-d").replace(
            "last_tested: 2026-01-01\ntested_where: dev-acc2\n", ""))
        self.write("docs/ops/runbooks/no-evidence.md", GOOD_FM.replace("OPS-02", "OPS-02-e"))
        self.write("docs/ops/runbooks/bad-word.md", GOOD_FM.replace("OPS-02", "OPS-02-f").replace(
            "last_tested: 2026-01-01", "last_tested: never"))
        # outside the runbook folder the rule does not apply (templates keep null)
        self.write("docs/templates/runbook.md", GOOD_FM.replace("last_tested: 2026-01-01", "last_tested: null"))
        pages, parse_errors = check_frontmatter.load_pages(self.root)
        found = parse_errors + check_frontmatter.validate(self.root, pages)
        by_path = {}
        for f in found:
            by_path.setdefault(f.path, []).append(f.message)
        self.assertNotIn("docs/ops/runbooks/ok-date.md", by_path)
        self.assertNotIn("docs/ops/runbooks/ok-untested.md", by_path)
        self.assertNotIn("docs/templates/runbook.md", by_path)
        self.assertIn("missing or null", by_path["docs/ops/runbooks/null.md"][0])
        self.assertIn("missing or null", by_path["docs/ops/runbooks/missing.md"][0])
        self.assertEqual(by_path["docs/ops/runbooks/no-evidence.md"],
                         ["last_tested 2026-01-01 needs tested_evidence: where it ran / what was tested"])
        self.assertIn("does not match", by_path["docs/ops/runbooks/bad-word.md"][0])

    def test_postmortem_times_keep_their_offset(self) -> None:
        pm = GOOD_FM.replace("type: how-to", "type: report").replace(
            "last_tested: 2026-01-01\ntested_where: dev-acc2\n",
            "detected_at: 2026-10-29T13:50:00+07:00\nresolved_at: \"2026-11-12T09:00+07:00\"\n")
        self.write("docs/ops/postmortems/2026-10-29-x.md", pm)
        self.write("docs/ops/postmortems/2026-10-30-y.md", pm.replace("OPS-02", "OPS-03").replace(
            "resolved_at: \"2026-11-12T09:00+07:00\"", "resolved_at: yesterday"))
        pages, _ = check_frontmatter.load_pages(self.root)
        self.assertEqual(dict(pages)["docs/ops/postmortems/2026-10-29-x.md"]["detected_at"], "2026-10-29T13:50:00+07:00")
        msgs = self.errors()
        self.assertEqual(len(msgs), 1)
        self.assertIn("'yesterday' does not match", msgs[0])

    def test_translation_shares_the_english_id(self) -> None:
        vi = GOOD_FM.replace("---\n\n#", "lang: vi\ntranslation_of: docs/ops/rollback.md\n---\n\n#")
        self.write("docs/ops/rollback.md", GOOD_FM)
        self.write("docs/ops/rollback.vi.md", vi)
        self.assertEqual(self.errors(), [])

    def test_translation_rules_fail(self) -> None:
        self.write("docs/ops/rollback.md", GOOD_FM)
        # wrong target, id differs from the English page, English page missing, lang missing
        self.write("docs/ops/rollback.vi.md",
                   GOOD_FM.replace("---\n\n#", "lang: vi\ntranslation_of: docs/ops/other.md\n---\n\n#"))
        self.write("docs/ops/b.vi.md", GOOD_FM.replace("OPS-02", "OPS-07").replace(
            "---\n\n#", "lang: vi\ntranslation_of: docs/ops/b.md\n---\n\n#"))
        self.write("docs/ops/c.md", GOOD_FM.replace("OPS-02", "OPS-08").replace("---\n\n#", "lang: vi\n---\n\n#"))
        msgs = " | ".join(self.errors())
        self.assertIn("translation_of must be docs/ops/rollback.md", msgs)
        self.assertIn("docs/ops/b.md, but that page is missing", msgs)
        self.assertIn("'translation_of' is a required property", msgs)
        self.assertIn("only a translation file", msgs)
        self.assertNotIn("duplicate id", msgs)

    def test_translation_helpers(self) -> None:
        self.assertEqual(docslib.translation_lang("docs/guides/ceo.vi.md"), "vi")
        self.assertIsNone(docslib.translation_lang("docs/guides/ceo.md"))
        self.assertIsNone(docslib.translation_lang("docs/.vi.md"))
        self.assertEqual(docslib.source_of_translation("docs/guides/ceo.vi.md"), "docs/guides/ceo.md")

    def test_freshness_report(self) -> None:
        self.write("docs/ops/rollback.md", GOOD_FM)
        pages, _ = check_frontmatter.load_pages(self.root)
        stale, untested = check_frontmatter.freshness(pages, dt.date(2027, 1, 1))
        self.assertEqual([(r["id"], r["due"]) for r in stale], [("OPS-02", "2026-11-18")])
        self.assertEqual([r["last_tested"] for r in untested], ["2026-01-01"])
        out = self.root / "out/freshness.md"
        check_frontmatter.write_report(out, stale, untested, len(pages), dt.date(2027, 1, 1))
        self.assertIn("| OPS-02 | `docs/ops/rollback.md` | 2026-10-19 | 2026-11-18 | 44 |", out.read_text())

    def test_stale_owner_and_legal_drafts_warn(self) -> None:
        """AA-1282 (S300 audit L6): an owner or legal page left in draft past 60 days is reported; others are not."""
        pages = [
            ("docs/guides/harbour-owner.md", {"id": "G-1", "status": "draft", "audience": ["owner"],
                                              "last_reviewed": "2026-10-01"}),
            ("docs/legal/lighthouse-terms.md", {"id": "L-1", "status": "draft", "audience": ["engineer"],
                                                "last_reviewed": "2026-10-01"}),
            ("docs/legal/fresh-terms.md", {"id": "L-2", "status": "draft", "audience": ["owner"],
                                           "last_reviewed": "2026-11-20"}),
            ("docs/guides/harbour-active.md", {"id": "G-2", "status": "active", "audience": ["owner"],
                                               "last_reviewed": "2026-01-01"}),
            ("docs/guides/engineer-draft.md", {"id": "G-3", "status": "draft", "audience": ["engineer"],
                                               "last_reviewed": "2026-01-01"}),
            ("docs/audits/2026-01-01-old/README.md", {"id": "A-1", "status": "draft", "audience": ["owner"],
                                                      "last_reviewed": "2026-01-01"}),
            ("docs/legal/undated.md", {"id": "L-3", "status": "draft", "audience": ["owner"]}),
        ]
        drafts = check_frontmatter.stale_drafts(pages, dt.date(2026, 12, 9))
        self.assertEqual([(r["id"], r["days"]) for r in drafts], [("L-3", None), ("G-1", 69), ("L-1", 69)])


class DocslibTest(unittest.TestCase):
    def test_split_front_matter(self) -> None:
        self.assertEqual(docslib.split_front_matter("# Title\n"), (None, 1))
        self.assertEqual(docslib.split_front_matter("---\na: 1\n---\n# T\n"), ("a: 1", 4))


if __name__ == "__main__":
    unittest.main()
