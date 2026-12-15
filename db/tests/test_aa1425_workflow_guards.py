"""AA-1425 slice C: lesson guards that live in workflow steps and their scripts.

Offline: the real `run:` text of each step (or the script it calls) runs in bash with fake `gh` / `aws` / `terraform`
commands first on PATH. Run: python3 -m unittest db.tests.test_aa1425_workflow_guards -v
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
WF = ROOT / ".github" / "workflows"

FAKE = """#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$FAKE_DIR/calls"
. "$FAKE_DIR/$(basename "$0").sh"
"""


def load(name):
    return yaml.safe_load((WF / name).read_text(encoding="utf-8"))


def steps(name, job):
    return load(name)["jobs"][job]["steps"]


def step(name, job, title):
    found = [(i, s) for i, s in enumerate(steps(name, job)) if s.get("name") == title]
    assert len(found) == 1, f"{name}:{job}: step {title!r}"
    return found[0]


class FakeRun(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def run_bash(self, script, fakes, **env):
        for name, body in fakes.items():
            (self.tmp / name).write_text(FAKE, encoding="utf-8")
            (self.tmp / name).chmod(0o755)
            (self.tmp / f"{name}.sh").write_text(body, encoding="utf-8")
        (self.tmp / "calls").write_text("", encoding="utf-8")
        full = {"PATH": f"{self.tmp}:{os.environ['PATH']}", "FAKE_DIR": str(self.tmp), "HOME": str(self.tmp),
                "GITHUB_OUTPUT": str(self.tmp / "output"), "GITHUB_STEP_SUMMARY": str(self.tmp / "summary"), **env}
        # the runner's default shell: bash -e {0}
        proc = subprocess.run(["bash", "-e", "-c", script], env=full, cwd=self.tmp, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60)
        return proc, (self.tmp / "calls").read_text(encoding="utf-8")


class ProbeWaitsForDbMigrate(FakeRun):
    SCRIPT = (ROOT / ".github" / "scripts" / "db-migrate-idle-wait.sh").read_text(encoding="utf-8")
    ENV = {"GITHUB_REPOSITORY": "example/demo", "WAIT_SECONDS": "0", "MAX_TRIES": "3"}

    def test_no_active_run_probes_at_once(self):
        proc, calls = self.run_bash(self.SCRIPT, {"gh": "echo 0"}, **self.ENV)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls.count("gh run list"), 1)
        self.assertIn("--workflow db-migrate.yml", calls)

    def test_waits_until_the_run_script_ends(self):
        gh = '[ "$(grep -c "^gh" "$FAKE_DIR/calls")" -lt 3 ] && echo 1 || echo 0'
        proc, calls = self.run_bash(self.SCRIPT, {"gh": gh}, **self.ENV)
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertEqual(calls.count("gh run list"), 3)

    def test_still_active_after_the_bound_or_no_answer_is_refused(self):
        proc, calls = self.run_bash(self.SCRIPT, {"gh": "echo 1"}, **self.ENV)
        self.assertEqual((proc.returncode, calls.count("gh run list")), (1, 3))
        self.assertIn("not probed", proc.stdout)
        proc, _ = self.run_bash(self.SCRIPT, {"gh": "exit 1"}, **self.ENV)
        self.assertEqual(proc.returncode, 1)

    def test_one_failed_listing_is_retried_and_three_in_a_row_are_refused(self):
        gh = '[ "$(grep -c "^gh" "$FAKE_DIR/calls")" -lt 2 ] && exit 1 || echo 0'
        proc, calls = self.run_bash(self.SCRIPT, {"gh": gh}, **self.ENV)
        self.assertEqual((proc.returncode, calls.count("gh run list")), (0, 2), proc.stdout)
        proc, calls = self.run_bash(self.SCRIPT, {"gh": "exit 1"}, **{**self.ENV, "MAX_TRIES": "9"})
        self.assertEqual((proc.returncode, calls.count("gh run list")), (1, 3))
        self.assertIn("refusing to probe blind", proc.stdout)

    @unittest.skipUnless(shutil.which("jq"), "jq is not installed")
    def test_the_filter_counts_running_and_queued_runs_only(self):
        for status, code in (("in_progress", 1), ("queued", 1), ("pending", 1), ("waiting", 0), ("completed", 0)):
            gh = f"""echo '[{{"status": "{status}"}}]' | jq "${{@: -1}}\""""
            proc, _ = self.run_bash(self.SCRIPT, {"gh": gh}, **self.ENV)
            self.assertEqual(proc.returncode, code, (status, proc.stdout, proc.stderr))

    def test_wired_before_the_credentials_and_callers_grant_actions_read(self):
        i, s = step("db-isolation-probe.yml", "probe", "Wait while a DB Migrate run is active")
        self.assertIn("db-migrate-idle-wait.sh", s["run"])
        creds = [n for n, x in enumerate(steps("db-isolation-probe.yml", "probe"))
                 if "configure-aws-credentials" in str(x.get("uses"))]
        self.assertTrue(creds and i < creds[0])
        self.assertEqual(load("db-isolation-probe.yml")["permissions"].get("actions"), "read")
        callers = 0
        for path in WF.glob("*.yml"):
            for job in (load(path.name).get("jobs") or {}).values():
                if str(job.get("uses", "")).endswith("/db-isolation-probe.yml"):
                    callers += 1
                    self.assertEqual(job["permissions"].get("actions"), "read", path.name)
        self.assertGreaterEqual(callers, 1)
        # its own group: a shared one would cancel a queued migration (AA-993 M3)
        self.assertNotIn("db-migrate", load("db-isolation-probe.yml")["concurrency"]["group"])


class SnapshotWaitsForAvailable(FakeRun):
    def snapshot(self, aws):
        run = step("db-migrate.yml", "migrate", "Snapshot RDS before a destructive migration")[1]["run"]
        for expr in ("github.run_id", "github.run_attempt", "inputs.environment"):
            run = run.replace("${{ %s }}" % expr, "1")
        self.assertNotIn("${{", run)
        return self.run_bash(run, {"aws": aws}, DB_INSTANCE="demo-db", VERSION="900", MIGRATION="cis/900_x.sql")

    def test_available_takes_the_snapshot_without_a_wait(self):
        proc, calls = self.snapshot('case "$*" in *describe-db-instances*) echo available ;; esac')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertNotIn("wait db-instance-available", calls)
        self.assertIn("create-db-snapshot", calls)

    def test_backing_up_waits_first(self):
        proc, calls = self.snapshot('case "$*" in *describe-db-instances*) echo backing-up ;; esac')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertLess(calls.index("wait db-instance-available"), calls.index("create-db-snapshot"))

    def test_never_available_stops_before_the_snapshot(self):
        proc, calls = self.snapshot('case "$*" in *describe-db-instances*) echo backing-up ;; '
                                    '*"wait db-instance-available"*) exit 255 ;; esac')
        self.assertEqual(proc.returncode, 1)
        self.assertIn("still 'backing-up'", proc.stdout)
        self.assertNotIn("create-db-snapshot", calls)


@unittest.skipUnless(shutil.which("jq"), "jq is not installed")
class PostApplyPlan(FakeRun):
    def post(self, rc, changes=()):
        (self.tmp / "plan.json").write_text(json.dumps({"resource_changes": list(changes)}), encoding="utf-8")
        run = step("terraform-apply.yml", "terraform-apply", "Post-apply plan (converged?)")[1]["run"]
        # setup-terraform's layout: terraform-bin is the real binary; `terraform` is the wrapper, which exits 0 when the
        # real exit code is 0 or 2 (wrapper/terraform.js), so a step that reads $? of the wrapper never sees 2.
        real = f"""case "$1" in plan) exit {rc} ;; show) cat "$FAKE_DIR/plan.json" ;; esac"""
        wrapper = 'terraform-bin "$@"; RC=$?; [ "$RC" = 2 ] && RC=0; exit "$RC"'
        fakes = {"terraform": wrapper}
        if rc is not None:
            fakes["terraform-bin"] = real
        return self.run_bash(run, fakes)[0]

    def test_no_changes_is_quiet(self):
        proc = self.post(0)
        self.assertEqual(proc.returncode, 0)
        self.assertIn("(converged)", proc.stdout)
        self.assertNotIn("::warning::", proc.stdout)

    def test_a_client_still_missing_its_scopes_is_flagged_by_address_only(self):
        proc = self.post(2, [
            {"address": "aws_cognito_user_pool_client.demo",
             "change": {"actions": ["update"], "after": {"allowed_oauth_scopes": ["SENTINEL"]}}},
            {"address": "aws_s3_bucket.same", "change": {"actions": ["no-op"]}}])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("::warning::not converged", proc.stdout)
        self.assertNotIn("(converged)", proc.stdout)
        self.assertIn("aws_cognito_user_pool_client.demo`: update", proc.stdout)
        self.assertNotIn("aws_s3_bucket.same", proc.stdout)
        self.assertNotIn("SENTINEL", proc.stdout)

    def test_a_failed_plan_is_not_reported_as_converged(self):
        for rc in (1, None):  # None: terraform-bin is missing (wrapper layout changed)
            proc = self.post(rc)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("post-apply plan failed", proc.stdout)
            self.assertNotIn("(converged)", proc.stdout)

    def test_runs_after_the_apply_under_the_same_condition(self):
        ai, apply = step("terraform-apply.yml", "terraform-apply", "Terraform Apply")
        pi, post = step("terraform-apply.yml", "terraform-apply", "Post-apply plan (converged?)")
        self.assertLess(ai, pi)
        self.assertEqual(post["if"], apply["if"])


class DependabotPlan(FakeRun):
    def test_first_step_refuses_only_a_dependabot_pr(self):
        i, s = step("terraform-plan.yml", "terraform-plan", "Dependabot PRs get no secrets")
        self.assertEqual(i, 0)
        self.assertEqual(s["if"], "github.event.pull_request.user.login == 'dependabot[bot]'")
        proc, _ = self.run_bash(s["run"], {})
        self.assertEqual(proc.returncode, 1)
        self.assertIn("aa-agent branch", proc.stdout)


class ErdDesignWiring(unittest.TestCase):
    def test_the_advisory_job_checks_the_copies_of_the_pr(self):
        s = step("migration-copy-guard.yml", "retention-rows", "Enforced design ERD page names the tables")[1]
        self.assertIn("pull_request", s["if"])
        self.assertIn("db/check_erd_design.py design --files", s["run"])


if __name__ == "__main__":
    unittest.main()
