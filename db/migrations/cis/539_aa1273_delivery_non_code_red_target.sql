-- Migration 539: AA-1273 (S312, the last Done-when row of the issue; tech lead option a on 12/12/2026: build the card) —
-- the target of the non-code red rate of each app's deploy workflows (the flaky budget) in the platform settings
-- registry (CIS 407; tech lead S279: a threshold is a setting on Platform › Settings, never a code literal or an env
-- var). Same area and pattern as CIS 433, 445 and 450 (AA-1108, AA-1125, AA-1135).
--
-- Why. The root workflow Delivery metrics (tools/delivery/non_code_red.py) publishes per app the share of deploy runs
-- on the default branch that went red for no reason in the change (re-run green, redeployed green on the same commit,
-- or a known infrastructure step) over the last 30 days. Platform › Delivery shows it in a card, each app against the
-- issue's target (under 5 %). The target is policy, so it is this setting; the collector's own target is not served.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), area "delivery", scope platform, impact low, single
--      approval, no evidence, no env override, enforced (services/reports/delivery_settings.py names the key; the
--      reader api/services/delivery_metrics.py ships in the same PR):
--        cis.delivery.non_code_red_target_pct   pct 1-100, default 5 (an app is within target while its rate is
--                                               under this percent; cis.delivery.min_sample runs needed first)
--      Plain label and EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the row, and register 539.
--
-- Behaviour on apply. None for running code: the reader ships with this file and serves the compiled default (5) until
-- the row exists; an administrator's value applies once the row is here. No data changes. DM-6.1: no personal data.
-- DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped WITH its reader in one
-- PR (CIS 458 pattern of a settings seed: the reader falls back to the compiled default, so no readiness raise).
--
-- Number. 539 on 12/12/2026: CIS main max is 538 (AA-1410); the parallel lane of the same wave ships no migration.
-- If the owner main max + 1 differs at merge, renumber: git grep '539_' and "'539'"
-- (this file, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1273.md,
-- tests/integration/test_aa1273_migration_539.py).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the reader is reverted): DELETE the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 539: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 539: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.delivery.non_code_red_target_pct", "app": "cis", "area": "delivery", "label": "Delivery: target for deploy runs red without a code cause (%)", "description": "Platform › Delivery (api/services/delivery_metrics.py) shows each app's non-code red rate: the share of its deploy-workflow runs on the default branch over the last 30 days that went red for no reason in the change (re-run green on the same commit, redeployed green later on the same commit, or every red job failed in a known infrastructure step), from the root collector tools/delivery/non_code_red.py (summary apps[].non_code_red). An app is within target while its rate is under this percent and over target at or above it; with fewer than cis.delivery.min_sample runs read it shows 'too few runs'. Starting value 5 %, the agreed target for steady deploys. The collector's own target is not used for the colour.", "value_type": "pct", "unit": "%", "min_value": 1, "max_value": 100, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The highest share of deploy runs that may go red for reasons outside the change (a test that fails at random, a lost runner, a cloud or registry login that timed out) before an app shows over target on the Delivery page.", "raise": "More random red deploys are tolerated before an app shows over target; flaky steps get less attention.", "lower": "A few random red deploys are enough to show over target; useful once the deploys are steady, to keep them that way.", "when": "Lower it when every app has stayed well under it for a month; raise it only for a short, known period of unstable infrastructure.", "example": "With the default of 5 %, an app with 2 random red runs out of 50 deploy runs (4 %) is within target; 3 out of 50 (6 %) is over target."}, "vi": {"what": "Tỷ lệ cao nhất của các lượt deploy được phép đỏ vì lý do ngoài thay đổi (test hỏng ngẫu nhiên, mất runner, đăng nhập cloud hoặc registry quá thời gian) trước khi một app hiện vượt mục tiêu trên trang Delivery.", "raise": "Chấp nhận nhiều lượt deploy đỏ ngẫu nhiên hơn trước khi app hiện vượt mục tiêu; các bước chập chờn ít được chú ý hơn.", "lower": "Chỉ vài lượt deploy đỏ ngẫu nhiên là app đã hiện vượt mục tiêu; hữu ích khi deploy đã ổn định, để giữ được như vậy.", "when": "Giảm khi mọi app đã ở dưới mức này một khoảng xa suốt một tháng; chỉ tăng trong một giai đoạn ngắn, đã biết trước, khi hạ tầng chưa ổn định.", "example": "Với mặc định 5 %, một app có 2 lượt đỏ ngẫu nhiên trên 50 lượt deploy (4 %) là đạt mục tiêu; 3 trên 50 (6 %) là vượt mục tiêu."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key IN ('cis.delivery.non_code_red_target_pct')
                      AND area = 'delivery' AND approval = 'single' AND enforced AND value_type = 'pct'
                      AND default_value = '5'::jsonb AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 539: the non-code red target setting is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('539', now(), 'AA-1273: the Platform › Delivery non-code red rate target in the settings registry')
ON CONFLICT (version) DO NOTHING;

COMMIT;
