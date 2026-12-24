-- Migration 563: AA-1442 (S321 lane l8) -- the agency copy refresh cap and its alert are enforced.
--
-- Why. CIS 458 (AA-1146) seeded cis.content.t2_rerun_monthly_cap_usd (USD a calendar month, default 10) and
-- cis.content.t2_rerun_alert_pct (default 80) with enforced = false, because nothing read them yet. AA-1442 ships the
-- reader in the same PR: services/quality/t2_follow.py (called by the source_fanout job after a Master publish) queues
-- a T2 rewrite of each agency copy whose facts changed while the month's spend plus the rewrites still queued stays
-- within the cap, and alerts once a month at the alert share and at the cap. The settings-lint guard
-- (tests/unit/test_s279_settings_lint.py) refuses an enforced key no code names, so the flag flips with the reader.
--
-- What.
--   1. The block between "settings-edit:begin" and "settings-edit:end" (read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json, regenerated in this PR; the seed-parity test keeps them equal):
--      enforced = true, the description without "not enforced yet", the EN and VI guide "what" without "Not used yet".
--      Label, value type, bounds, default, approval and impact stay.
--   2. A post-check (both rows hold the new fields), and register 563.
--
-- Behaviour on apply. None for running code: the reader and the admin page serve the compiled defaults (regenerated
-- from this block in the same PR); the enforced flag only drives the page badge and settings-lint. No value row changes.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): UPDATEs of existing config rows and a DO block.
-- No readiness raise. MIG-4 deviation, the CIS 424 / 427 / 460 / 468 / 499 / 543 precedent: this file ships in ONE PR
-- with the regenerated compiled_defaults.json and the code that reads the keys, because the seed-parity test binds
-- this block, the generator and compiled_defaults.json together, and settings-lint binds the flag to a reader (either
-- half alone is red); the code reads the keys through the compiled defaults, so a deploy before the apply works. On
-- Dev, Infra Migration Apply once every job table is idle (root ADR 0017a). DM-6.1: no personal data (definition
-- text). DM-7.1: no new table.
--
-- Number. A placeholder (563, tools/github/mig_number.py numbers it at ship: owner main max + 1).
--
-- Locks. UPDATEs of two rows of shared.setting_definition, a small table read by no hot path; the definition guard
-- trigger (CIS 407) allows the file's role, cis_owner. lock_timeout 5s. Re-runnable (the Integration Tests replay
-- every file): the UPDATE skips equal rows.
--
-- Rollback (a new forward migration): enforced = false and the CIS 499 descriptions (only if the reader is reverted).

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m563_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m563_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "cis.content.t2_rerun_monthly_cap_usd", "enforced": true, "description": "The billed model cost a calendar month (UTC) may spend on the automatic rewrite of the agencies' tour copies when a tour's facts change (FactSheet diff; wording-only edits never trigger it; a copy the agency edited by hand is kept). A copy is queued only while the month's spend plus the rewrites still queued stays within the cap; past it the copies are only marked stale and the agencies notified. Read by the agency copy follow of the source change fan-out (tech lead S285 A2: 10 USD a month on Dev, alert at 80 %, cis.content.t2_rerun_alert_pct).", "guide": {"en": {"what": "The most a month may spend on rewriting the agencies' copies of a tour automatically when the tour's facts change. A copy an agency edited by hand is never rewritten, and a wording-only change never triggers a rewrite.", "raise": "More agency copies follow a fact change on their own within the month; the model bill can grow with it.", "lower": "Fewer automatic rewrites; past the cap the copies are only marked out of date and the agencies are told to refresh them.", "when": "Raise it when the alert fires early in the month and agencies wait for refreshed copies; lower it when the bill matters more than freshness.", "example": "With the default of 10 USD, about 40 to 80 agency copies can be refreshed a month at the measured cost per copy."}, "vi": {"what": "Số tiền tối đa một tháng được chi để tự viết lại bản tour của các đại lý khi dữ kiện của tour thay đổi. Bản đại lý đã tự sửa không bao giờ bị viết lại, và thay đổi chỉ về câu chữ không kích hoạt việc viết lại.", "raise": "Nhiều bản của đại lý tự theo kịp thay đổi dữ kiện trong tháng hơn; hoá đơn model có thể tăng theo.", "lower": "Ít lượt tự viết lại hơn; quá mức trần thì các bản chỉ bị đánh dấu lỗi thời và đại lý được báo để tự làm mới.", "when": "Tăng khi cảnh báo bật sớm trong tháng và đại lý phải chờ bản làm mới; giảm khi hoá đơn quan trọng hơn độ mới.", "example": "Với mặc định 10 USD, khoảng 40 đến 80 bản của đại lý được làm mới mỗi tháng theo chi phí đo được cho mỗi bản."}}},
{"key": "cis.content.t2_rerun_alert_pct", "enforced": true, "description": "The share of cis.content.t2_rerun_monthly_cap_usd, committed (spent plus rewrites still queued), at which the operators are alerted (bell + e-mail, once a month; the cap itself alerts once a month too). Read by the agency copy follow of the source change fan-out (tech lead S285 A2: alert at 80 %).", "guide": {"en": {"what": "How much of the monthly cap of the automatic agency-copy refresh may be committed (spent plus rewrites still queued) before the team gets an alert.", "raise": "The alert comes later, closer to the cap; less noise, less time to react before refreshes stop.", "lower": "The alert comes earlier; more time to raise the cap or pause before the agencies' copies stop refreshing.", "when": "Lower it if the cap is often reached before anyone notices; raise it if the alert fires every month without action.", "example": "With the default of 80 % and a cap of 10 USD, the alert fires once 8 USD is spent in the month."}, "vi": {"what": "Phần trăm của mức trần tháng của việc tự làm mới bản đại lý được cam kết (đã chi cộng các lượt viết lại còn chờ) trước khi nhóm nhận cảnh báo.", "raise": "Cảnh báo đến muộn hơn, gần mức trần hơn; ít ồn hơn, ít thời gian xử lý hơn trước khi việc làm mới dừng.", "lower": "Cảnh báo đến sớm hơn; có thêm thời gian để tăng trần hoặc tạm dừng trước khi bản của đại lý ngừng được làm mới.", "when": "Giảm nếu mức trần thường bị chạm trước khi có người để ý; tăng nếu cảnh báo bật hằng tháng mà không ai cần làm gì.", "example": "Với mặc định 80 % và mức trần 10 USD, cảnh báo bật khi đã chi 8 USD trong tháng."}}}
]$edit$::jsonb) AS e (doc)
ON CONFLICT (key) DO UPDATE SET doc = EXCLUDED.doc;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET enforced    = (e.doc ->> 'enforced')::boolean,
       description = e.doc ->> 'description',
       guide       = e.doc -> 'guide'
  FROM m563_edit AS e
 WHERE d.key = e.key
   AND (d.enforced IS DISTINCT FROM (e.doc ->> 'enforced')::boolean
        OR d.description IS DISTINCT FROM e.doc ->> 'description'
        OR d.guide IS DISTINCT FROM e.doc -> 'guide');

-- Post-check: both rows exist with their new fields.
DO $check$
DECLARE
    missing text;
BEGIN
    SELECT string_agg(e.key, ', ' ORDER BY e.key) INTO missing
      FROM m563_edit AS e
     WHERE NOT EXISTS (
           SELECT 1 FROM shared.setting_definition AS d
            WHERE d.key = e.key AND d.enforced = (e.doc ->> 'enforced')::boolean
              AND d.description = e.doc ->> 'description' AND d.guide = e.doc -> 'guide');
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'CIS 563: no definition or not edited (apply 458 first): %', missing;
    END IF;
END
$check$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('563', now(), 'AA-1442: the agency copy refresh cap and its alert are enforced (read by the copy follow)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
