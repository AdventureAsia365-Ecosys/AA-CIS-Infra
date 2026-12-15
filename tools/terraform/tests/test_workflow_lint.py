"""Tests of .github/scripts/workflow_lint.py and the Workflow Lint workflow (S271 lessons guard G15).

Offline: synthetic workflows for each rule, then the repo's own workflows (must be clean), then the shape of
.github/workflows/workflow-lint.yml (actionlint pinned by version and SHA-256, checked before it runs).
Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_workflow_lint.py
"""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import textwrap

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SCRIPT = os.path.join(REPO_ROOT, ".github", "scripts", "workflow_lint.py")
WORKFLOW = os.path.join(REPO_ROOT, ".github", "workflows", "workflow-lint.yml")

_spec = importlib.util.spec_from_file_location("workflow_lint", SCRIPT)
wl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wl)


# git's repo-local variables (`git rev-parse --local-env-vars`). A hook exports GIT_DIR & co.; a test that inherits them
# and runs `git init` in tmp_path works on the real clone instead (S273: core.bare=true in the config every worktree of
# the clone shares). scripts/test_git_env_isolation.py checks this list against git and runs this file with a leak.
GIT_REPO_VARS = ("GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
                 "GIT_OBJECT_DIRECTORY", "GIT_DIR", "GIT_WORK_TREE", "GIT_IMPLICIT_WORK_TREE", "GIT_GRAFT_FILE",
                 "GIT_INDEX_FILE", "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE", "GIT_PREFIX", "GIT_SHALLOW_FILE",
                 "GIT_COMMON_DIR")


def _git_in(tmp_path, monkeypatch, *args: str) -> None:
    """Run git in the temporary repo only: none of the repo-local variables, cwd = tmp_path, no user/system config.

    The variables are also dropped from os.environ (monkeypatch), so the lint's own `git -C` call inherits none.
    """
    for name in GIT_REPO_VARS:
        monkeypatch.delenv(name, raising=False)
    env = {k: v for k, v in os.environ.items() if k not in GIT_REPO_VARS}
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    subprocess.run(["git", *args], cwd=str(tmp_path), env=env, check=True, capture_output=True)


def _lint(body: str, repo_root: str = REPO_ROOT) -> list[str]:
    # the WL1-WL5 fixtures may name actions by tag; WL6 (SHA pins) has its own test
    return [f for f in wl.lint_workflow("demo.yml", textwrap.dedent(body), repo_root) if ":WL6 " not in f]


def test_wl1_sensitive_vars_are_refused_secrets_and_plain_vars_pass():
    bad = _lint("""
        on: push
        jobs:
          a:
            runs-on: ubuntu-24.04
            steps:
              - uses: aws-actions/configure-aws-credentials@0000000000000000000000000000000000000000 # v6.3.0
                with:
                  role-to-assume: ${{ vars.DEMO_SCRUB_ROLE_ARN }}
              - run: echo "${{ vars.DEMO_API_KEY }} ${{ vars.Deploy_Role }}"
        """)
    assert len(bad) == 3 and all(":WL1 " in f for f in bad)
    assert "secrets.DEMO_SCRUB_ROLE_ARN" in bad[0]
    ok = _lint("""
        on: push
        jobs:
          a:
            runs-on: ubuntu-24.04
            steps:
              # vars.DEMO_OLD_ROLE_ARN was moved to secrets (a comment is not a use)
              - run: echo "${{ vars.DEMO_APP_ID }} ${{ vars.PROD_ACCOUNT_READY }} ${{ secrets.DEMO_ROLE_ARN }}"
        """)
    assert ok == []


def test_wl2_playwright_jobs_pin_the_runner():
    bad = _lint("""
        on: push
        jobs:
          e2e:
            runs-on: ubuntu-latest
            steps:
              - run: npx playwright install --with-deps chromium
          other:
            runs-on: ubuntu-latest
            steps:
              - run: echo build
        """)
    assert len(bad) == 1 and ":e2e:WL2 " in bad[0] and "ubuntu-24.04" in bad[0]
    ok = _lint("""
        on: push
        jobs:
          e2e:
            runs-on: ubuntu-24.04
            steps:
              - uses: demo-org/playwright-report@0000000000000000000000000000000000000000 # v1.0.0
        """)
    assert ok == []


def test_wl3_npm_ci_needs_a_tracked_lockfile(tmp_path, monkeypatch):
    _git_in(tmp_path, monkeypatch, "init", "-q", ".")
    (tmp_path / "web").mkdir()
    (tmp_path / "web" / "package-lock.json").write_text("{}")
    (tmp_path / "api").mkdir()
    (tmp_path / "api" / "package-lock.json").write_text("{}")  # exists but not tracked (gitignored, S220)
    _git_in(tmp_path, monkeypatch, "add", "web/package-lock.json")
    body = """
        on: push
        jobs:
          web:
            runs-on: ubuntu-24.04
            defaults:
              run:
                working-directory: web
            steps:
              - run: npm ci && npm test
          api:
            runs-on: ubuntu-24.04
            steps:
              - working-directory: api
                run: |
                  # npm ci in a comment is not a run
                  npm ci
          root:
            runs-on: ubuntu-24.04
            steps:
              - run: npm ci
          dyn:
            runs-on: ubuntu-24.04
            steps:
              - working-directory: ${{ matrix.app }}
                run: npm ci
        """
    wl.UNCHECKED.clear()
    findings = _lint(body, str(tmp_path))
    assert [f.split(":")[1] for f in findings] == ["api", "root"]
    assert "api/package-lock.json" in findings[0] and "package-lock.json" in findings[1]
    # AA-1024 S272: an expression working-directory (a matrix of other repos' apps) is listed as unchecked, not refused
    assert wl.UNCHECKED == ["demo.yml:dyn: npm ci in ${{ matrix.app }}"]


def test_skip_switch_and_shell_comments_are_not_a_playwright_use():
    body = """
        on: push
        jobs:
          a:
            runs-on: ubuntu-latest
            steps:
              - run: |
                  # the invented smoke needs Playwright and a live host, so it is not run here
                  echo ${{ vars.DEMO_ROLE_ARN }}
        """
    assert [f.split(":")[2].split()[0] for f in _lint(body)] == ["WL1"]
    assert wl.lint_workflow("demo.yml", textwrap.dedent(body), REPO_ROOT, frozenset({"WL1"})) == []
    assert wl.main(["--skip", "WL9"]) == 2


def test_the_repo_workflows_are_clean():
    findings = []
    wf_dir = os.path.join(REPO_ROOT, ".github", "workflows")
    for name in sorted(os.listdir(wf_dir)):
        if name.endswith((".yml", ".yaml")):
            with open(os.path.join(wf_dir, name), encoding="utf-8") as fh:
                findings += wl.lint_workflow(name, fh.read())
    assert findings == []


def test_wl4_wl5_cache_saves_and_external_downloads():
    # S273 (AA-1024): the full rule tests live in the vendored unittest file of the app repos; here one bad and one good
    # shape of each, so a change of the shared workflow_lint.py is caught in this repo too.
    bad = _lint("""
        on: pull_request
        jobs:
          a:
            runs-on: ubuntu-24.04
            steps:
              - uses: actions/setup-python@0000000000000000000000000000000000000000 # v7.1.0
                with:
                  cache: pip
              - uses: anchore/sbom-action@0000000000000000000000000000000000000000 # v0.24.3
              - name: Fetch demotool
                run: curl -fsSL -o d.tgz https://github.com/demo-org/demotool/releases/download/v1.0.0/d.tar.gz
        """)
    assert [f.split(":")[2].split()[0] for f in bad] == ["WL4", "WL5", "WL5"]
    ok = _lint("""
        on: push
        jobs:
          a:
            runs-on: ubuntu-24.04
            steps:
              - id: c
                uses: actions/cache/restore@0000000000000000000000000000000000000000 # v6.1.0
                with:
                  path: bin
                  key: demo
              - uses: actions/cache/save@0000000000000000000000000000000000000000 # v6.1.0
                if: github.ref == 'refs/heads/main' && steps.c.outputs.cache-hit != 'true'
                with:
                  path: bin
                  key: demo
              - uses: ./.github/actions/release-bin
                with:
                  tool: demotool
        """)
    assert ok == []


def test_wl7_gh_api_with_a_content_field_is_refused_and_an_input_file_passes():
    # AA-1425 (lesson S279): the base64 body in argv exceeds the kernel argument limit for a big migration file.
    for call in ('gh api -X PUT "repos/$R/contents/$F" -f content="$(base64 -w0 f)" -f message=copy',
                 'gh api -X PUT "repos/$R/contents/$F" --raw-field content="$B64"',
                 'gh api -X PUT "repos/$R/contents/$F" -F content=@body.b64',
                 'gh api -X PUT "repos/$R/contents/$F" \\\n' + " " * 22 + '--field "content=$B64"'):
        bad = _lint(f"""
            on: push
            jobs:
              sync:
                runs-on: ubuntu-24.04
                steps:
                  - name: Put file
                    run: |
                      {call}
            """)
        assert [f for f in bad if ":WL7 " in f], call
    ok = _lint("""
        on: push
        jobs:
          sync:
            runs-on: ubuntu-24.04
            steps:
              - name: Put file
                run: |
                  jq -n --arg c "$(base64 -w0 f)" '{content: $c, message: "copy"}' > put.json
                  gh api -X PUT "repos/$REPO/contents/$F" --input put.json
                  gh api "repos/$REPO/contents/$F" -f ref=main
                  # gh api -X PUT x -f content=old (a shell comment is never a use)
        """)
    assert [f for f in ok if ":WL7 " in f] == []
    assert "WL7" in wl.RULES  # a repo can --skip it while it moves its uses


def test_wl6_actions_are_pinned_to_a_commit_sha_with_their_tag():
    # S273 (AA-1024, root ADR 0021 decision 2.3): the full rule tests live in the vendored unittest file of the app
    # repos; here one bad and one good shape of each, so a change of the shared workflow_lint.py is caught here too.
    sha = "0123456789abcdef0123456789abcdef01234567"
    body = textwrap.dedent(f"""
        on: push
        jobs:
          shared:
            uses: demo-org/demo-workflows/.github/workflows/demo.yml@main
          a:
            runs-on: ubuntu-24.04
            steps:
              - uses: demo-org/demo-setup@v3
              - uses: demo-org/demo-setup@{sha}
              - uses: demo-org/demo-setup@{sha} # v3.1.0
              - uses: demo-org/demo-cache/save@{sha} # v6.1.0
              - uses: ./.github/actions/release-bin
              - uses: docker://demo/image@sha256:{"a" * 64}
              - uses: docker://demo/image:1.0
        """)
    found = wl.lint_workflow("demo.yml", body, REPO_ROOT, frozenset(wl.RULES))
    assert [f.split(":")[1] for f in found] == ["shared", "a", "a", "-"], found
    assert all(":WL6 " in f for f in found)
    assert "@main is not pinned" in found[0] and "demo-setup@v3 is not pinned" in found[1]
    assert "docker://demo/image:1.0 is not pinned" in found[2] and "keep the release tag" in found[3]
    # the setup-node major of a SHA pin comes from its `# vX.Y.Z` comment (v4 has no package-manager-cache input)
    node = """
        on: push
        jobs:
          a:
            runs-on: ubuntu-24.04
            steps:
              - uses: actions/setup-node@{sha} # {tag}
        """
    assert _lint(node.format(sha=sha, tag="v4.4.0")) == []
    assert [f.split(":")[2].split()[0] for f in _lint(node.format(sha=sha, tag="v7.1.0"))] == ["WL4"]


def test_dependabot_bumps_the_pinned_actions_weekly_in_one_group():
    with open(os.path.join(REPO_ROOT, ".github", "dependabot.yml"), encoding="utf-8") as fh:
        cfg = yaml.safe_load(fh)
    gha = [u for u in cfg["updates"] if u["package-ecosystem"] == "github-actions"]
    assert len(gha) == 1
    dirs = gha[0].get("directories") or [gha[0].get("directory")]
    assert "/" in dirs and "/.github/actions/*" in dirs
    assert gha[0]["schedule"]["interval"] == "weekly" and gha[0].get("groups")
    wf_dir = os.path.join(REPO_ROOT, ".github", "workflows")
    for name in os.listdir(wf_dir):   # never auto-merged: no workflow step approves or merges a Dependabot PR
        with open(os.path.join(wf_dir, name), encoding="utf-8") as fh:
            text = wl._strip_comments(fh.read())
        assert not ("dependabot" in text.lower() and re.search(
            r"gh\s+pr\s+(?:merge|review)|auto-?merge|enablePullRequestAutoMerge", text, re.I)), name


def test_the_repo_composite_actions_are_clean():
    actions = os.path.join(REPO_ROOT, ".github", "actions")
    findings = []
    for name in sorted(os.listdir(actions)):
        path = os.path.join(actions, name, "action.yml")
        if os.path.isfile(path):
            with open(path, encoding="utf-8") as fh:
                findings += wl.lint_action(name, fh.read())
    assert findings == []


def test_cli_exit_codes(tmp_path):
    good = tmp_path / "good.yml"
    good.write_text("on: push\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo ok\n")
    bad = tmp_path / "bad.yml"
    bad.write_text("on: push\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo ${{ vars.DEMO_ROLE_ARN }}\n")
    broken = tmp_path / "broken.yml"
    broken.write_text("on: [push\n")
    assert wl.main([str(good)]) == 0
    assert wl.main([str(good), str(bad)]) == 1
    assert wl.main([str(broken)]) == 2


def test_workflow_lint_workflow_pins_and_verifies_actionlint():
    with open(WORKFLOW, encoding="utf-8") as fh:
        text = fh.read()
    wf = yaml.safe_load(text)
    on = wf.get("on", wf.get(True))
    for event in ("pull_request", "push"):
        assert ".github/workflows/**" in on[event]["paths"] and ".github/scripts/workflow_lint.py" in on[event]["paths"]
    assert wf["permissions"] == {"contents": "read"}
    job = wf["jobs"]["workflow-lint"]
    assert job["runs-on"] == "ubuntu-24.04"
    steps = {s.get("name", ""): s for s in job["steps"]}
    # S273 (AA-1024): actionlint from the cached, sha256-pinned release-bin action (pins.txt), not a bare download.
    install = steps["Install actionlint (pinned, checksum verified)"]
    assert install["uses"] == "./.github/actions/release-bin" and install["with"] == {"tool": "actionlint"}
    pins = os.path.join(REPO_ROOT, ".github", "actions", "release-bin", "pins.txt")
    with open(pins, encoding="utf-8") as fh:
        assert re.search(r"(?m)^actionlint v\d+\.\d+\.\d+ x86_64 [0-9a-f]{64} https://github\.com/rhysd/", fh.read())
    for needle in ("test_release_bin.py", "test_cache_cleanup.py"):
        assert needle in steps["Repo workflow rules"]["run"]
    assert steps["actionlint"]["run"].startswith("actionlint ")
    assert ".github/scripts/workflow_lint.py" in steps["Repo workflow rules"]["run"]
    assert steps["Checkout"]["with"]["persist-credentials"] is False
    assert "secrets." not in text
