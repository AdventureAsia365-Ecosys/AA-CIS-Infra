-- Migration 536: AA-1409 (S311, wave 1 of the S311 automation proposal) — the setting
-- cis.content.review.expire_live_days: after how many days the daily Review Queue pass closes a pending row of an
-- older version once a newer version of the same tour is live.
--
-- Why. Some pending Review Queue rows hold an older version of a tour whose newer Master is already live. Nobody acts
-- on them; they clutter the business owner's queue and the Late strip on Today, and approving one could publish the
-- older text over the live one. The AA-1409 code PR adds a step to the review_assignment_tick job that closes such a
-- row (status dismissed, system actor, a note, one review.expired audit row; an administrator can reopen it). How
-- long a row waits first is policy (tech lead S279: an administrator-edited setting, audited), never a code literal.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval (no
--      money involved), no evidence, no env override, enforced (services/quality/review_settings.py names the key):
--        cis.content.review.expire_live_days   int days 0-90, default 0 (0 = off: the pass only counts the rows it
--                                              would close, a dry run the tech lead reads before setting a value)
--      Plain label and EN + VI operator guide (CIS 416 rule).
--   2. A post-check, and register 536.
--
-- Behaviour on apply. None for running code: nothing on main reads the key until the AA-1409 code PR ships, and the
-- default 0 keeps the step a dry run after it does. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). MIG-4: this migration-only PR
-- (with the key in services/quality/review_settings.py), then the AA-1409 code PR.
--
-- Number. 536 = CIS main max (535) + 1 on 11/12/2026. If the owner main max + 1 differs at merge, renumber: git grep
-- '536_' and "'536'" (this file, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1409*.md,
-- tests/integration/test_aa1409_migration_536.py).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 536: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 536: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.review.expire_live_days", "app": "cis", "area": "content", "label": "Review Queue: close an older version once the tour is live this many days", "description": "How many days a pending Review Queue row of an older version waits after a newer version of the same tour went live before the daily review assignment pass (job review_assignment_tick) closes it as dismissed, with the system actor and a note, before it assigns or reminds. Only a master-tenant S1 row whose tour has an active Master with no hold, whose version is lower than the live Master's, that is not an elephant-riding policy review, not a held staff rewrite and has no open human draft on its version; the age counts from the later of the row's creation and the time the current Master went live. 0 = off: the pass only counts the rows it would close (a dry run in the job result). Closing never publishes and never changes live text; an administrator can reopen the row. Read by services/quality/review_expire.py. 0-90 days.", "value_type": "int", "unit": "days", "min_value": 0, "max_value": 90, "allowed_values": null, "default_value": 0, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long an old, never-published version of a tour may wait in the Review Queue after a newer version of the same tour is already live. After that many days the daily pass closes it automatically, so nobody has to review text that will never be sold.", "raise": "Old versions stay in the queue longer before they close, so a reviewer has more time to look at them, but the queue and the Late list stay longer.", "lower": "Old versions close sooner and the queue stays short, but a reviewer has less time to notice one before it closes (an administrator can still reopen it).", "when": "Leave it at 0 until the dry-run count in the job result has been checked; then set it to the number of days a reviewer should still see an outdated version.", "example": "With 14, a pending older version of a tour whose newer version went live on the 1st closes on the 15th; with 0 nothing closes and the job only counts."}, "vi": {"what": "Một phiên bản cũ, chưa từng xuất bản của tour được chờ trong Review Queue bao lâu sau khi một phiên bản mới hơn của cùng tour đã lên bán. Quá số ngày đó, lượt chạy hằng ngày tự đóng nó, để không ai phải duyệt nội dung sẽ không bao giờ được bán.", "raise": "Phiên bản cũ ở lại hàng chờ lâu hơn trước khi đóng, người duyệt có thêm thời gian xem, nhưng hàng chờ và danh sách trễ hạn dài lâu hơn.", "lower": "Phiên bản cũ đóng sớm hơn và hàng chờ ngắn, nhưng người duyệt có ít thời gian để nhận ra trước khi nó đóng (quản trị viên vẫn mở lại được).", "when": "Giữ ở 0 cho tới khi đã xem số lượng chạy thử trong kết quả job; sau đó đặt bằng số ngày người duyệt nên còn thấy một phiên bản đã lỗi thời.", "example": "Với 14, một phiên bản cũ đang chờ của tour có phiên bản mới lên bán ngày 1 sẽ đóng vào ngày 15; với 0 không gì bị đóng và job chỉ đếm."}}}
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
                    WHERE key IN ('cis.content.review.expire_live_days')
                      AND approval = 'single' AND enforced AND min_value = 0 AND max_value = 90
                      AND default_value = '0'::jsonb AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 536: the review expire setting is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('536', now(), 'AA-1409: setting cis.content.review.expire_live_days (close older Review Queue versions)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
