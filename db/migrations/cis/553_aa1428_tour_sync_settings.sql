-- Migration 553: AA-1428 (S314) — the seven values of the tour sync check, seeded in the platform settings registry
-- (CIS 407; tech lead S279: every threshold is a setting on Platform › Settings, never a code literal).
--
-- What:
--   1. Seven rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area ops, scope platform, single approval
--      (the last one maker-checker, like CIS 481 and 483), no evidence, no env override, enforced
--      (services/tour_sync/policy.py names the keys):
--        cis.ops.tour_sync_check_timeout_s     int 5-300, default 60   how long one check may run
--        cis.ops.tour_sync_quiet_minutes       int 5-240, default 10   idle time before an automatic run
--        cis.ops.tour_sync_nightly_hour_utc    int 0-23, default 2     when the nightly run is due
--        cis.ops.tour_sync_keep_days           int 14-730, default 90  how long finished runs are kept
--        cis.ops.tour_sync_max_gap_hours       int 12-168, default 24  a run is due even while tour jobs work
--        cis.ops.tour_sync_unproven_alert_hours int 24-336, default 48 Today says that nothing has been proved
--        cis.ops.tour_sync_close_reason_min_chars int 10-500, default 20 the reason to close a wave without a pass
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the seven rows, and register 553.
--
-- Behaviour on apply. None for running code: the readers ship with this file in the code PR and serve the compiled
-- defaults until the rows exist. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped
-- WITH its readers in the code PR (the CIS 551 pattern: readiness does not require 553).
--
-- Number. 553 on 16/12/2026: 552 (the tables of this check) is its own migration-only PR that merges first. If the owner
-- main max + 1 differs at merge, renumber with tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of seven rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the seven keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 553: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 553: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.ops.tour_sync_check_timeout_s", "app": "cis", "area": "ops", "label": "Tour sync check: time limit of one check", "description": "How many seconds one check of the tour sync check (job kind tour_sync_check) may read the database before it is stopped. A stopped check is shown as not run, and a run with such a check never counts as passed. Read by services/tour_sync/policy.py.", "value_type": "int", "unit": "seconds", "min_value": 5, "max_value": 300, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long one of the checks that compare tours with everything made from them may take.", "raise": "Slow checks finish instead of being stopped, and they hold a database connection longer.", "lower": "The run ends sooner, but a slow check is stopped and the run then proves nothing.", "when": "Raise it when the Tour sync section shows a check that did not run because of time; lower it if the checks slow down the database.", "example": "With the default of 60, a check that needs 75 seconds is stopped and shown as not run."}, "vi": {"what": "Mỗi phép kiểm so tour với mọi thứ được tạo ra từ tour được chạy tối đa bao lâu.", "raise": "Các phép kiểm chậm chạy xong thay vì bị dừng, và giữ kết nối cơ sở dữ liệu lâu hơn.", "lower": "Lượt chạy xong sớm hơn, nhưng phép kiểm chậm bị dừng và cả lượt không chứng minh được gì.", "when": "Tăng khi mục Đồng bộ tour báo có phép kiểm không chạy được vì hết giờ; giảm nếu các phép kiểm làm chậm cơ sở dữ liệu.", "example": "Với mặc định 60, một phép kiểm cần 75 giây sẽ bị dừng và ghi là chưa chạy."}}},
{"key": "cis.ops.tour_sync_quiet_minutes", "app": "cis", "area": "ops", "label": "Tour sync check: quiet time before an automatic run", "description": "How many minutes the tour pipeline (rewrites, atomize, recompute, places, photos) must have been idle before the tour sync check runs by itself after a change or at night. Read by services/tour_sync/schedule.py.", "value_type": "int", "unit": "minutes", "min_value": 5, "max_value": 240, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long the tour jobs must be silent before the check runs by itself.", "raise": "The check waits longer, so it rarely starts between two steps of the same work, and a problem is seen later.", "lower": "The check runs sooner after a change, and may start while the next step is about to be queued.", "when": "Raise it if many runs end as not ready because work started again; lower it if a wave waits too long for its check.", "example": "With the default of 10, a wave whose last job ends at 14:00 is checked at about 14:10."}, "vi": {"what": "Các job tour phải im lặng bao lâu thì phép kiểm mới tự chạy.", "raise": "Phép kiểm chờ lâu hơn nên ít khi chạy chen giữa hai bước của cùng một việc, và sự cố được thấy muộn hơn.", "lower": "Phép kiểm chạy sớm hơn sau mỗi thay đổi, và có thể bắt đầu khi bước kế tiếp sắp vào hàng đợi.", "when": "Tăng nếu nhiều lượt kết thúc là chưa sẵn sàng vì việc lại bắt đầu; giảm nếu một đợt chạy phải chờ phép kiểm quá lâu.", "example": "Với mặc định 10, một đợt có job cuối xong lúc 14:00 được kiểm vào khoảng 14:10."}}},
{"key": "cis.ops.tour_sync_nightly_hour_utc", "app": "cis", "area": "ops", "label": "Tour sync check: nightly run from (hour, UTC)", "description": "The hour of the day (UTC, 0 to 23) from which the nightly tour sync check is due. It starts once the pipeline is quiet; a run after a change later than this hour counts as the nightly run. Read by services/tour_sync/schedule.py.", "value_type": "int", "unit": "hour", "min_value": 0, "max_value": 23, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "From which hour of the night, in UTC, the check runs even when nothing changed.", "raise": "The nightly run comes later, closer to the working morning in Asia.", "lower": "The nightly run comes earlier, and may meet the night jobs of photos and research.", "when": "Change it when the night jobs move; keep it after the photo sync and the free daily place lookups.", "example": "With the default of 2, the nightly check runs at about 9 in the morning in Vietnam, once the night jobs are done."}, "vi": {"what": "Từ mấy giờ đêm, theo UTC, phép kiểm chạy dù không có gì thay đổi.", "raise": "Lượt ban đêm chạy muộn hơn, gần giờ làm việc buổi sáng ở châu Á.", "lower": "Lượt ban đêm chạy sớm hơn, và có thể trùng các job đêm về ảnh và nghiên cứu.", "when": "Đổi khi các job đêm đổi giờ; nên để sau lượt đồng bộ ảnh và lượt tra địa danh miễn phí hằng ngày.", "example": "Với mặc định 2, phép kiểm ban đêm chạy vào khoảng 9 giờ sáng ở Việt Nam, khi các job đêm đã xong."}}},
{"key": "cis.ops.tour_sync_keep_days", "app": "cis", "area": "ops", "label": "Tour sync check: how long runs are kept", "description": "How many days the finished runs of the tour sync check (shared.tour_sync_run) are kept. The job deletes older ones at the end of each run; the newest run always stays. Read by services/tour_sync/policy.py.", "value_type": "int", "unit": "days", "min_value": 14, "max_value": 730, "allowed_values": null, "default_value": 90, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long the results of past checks are kept.", "raise": "More history, a little more space (a few kilobytes a run).", "lower": "Less history; a run that let a wave close may be gone sooner, the wave keeps its own note.", "when": "Raise it to compare months; lower it only if the table grows too fast.", "example": "With the default of 90, a run of 1 March is deleted by the first run after 30 May."}, "vi": {"what": "Kết quả của các lần kiểm trước được giữ bao lâu.", "raise": "Nhiều lịch sử hơn, tốn thêm ít dung lượng (vài kilobyte mỗi lượt).", "lower": "Ít lịch sử hơn; lượt đã cho phép đóng một đợt có thể mất sớm hơn, nhưng đợt đó vẫn giữ ghi chú riêng.", "when": "Tăng để so sánh nhiều tháng; chỉ giảm nếu bảng phình quá nhanh.", "example": "Với mặc định 90, lượt ngày 1 tháng 3 bị xoá ở lượt chạy đầu tiên sau ngày 30 tháng 5."}}},
{"key": "cis.ops.tour_sync_max_gap_hours", "app": "cis", "area": "ops", "label": "Tour sync check: longest time without a run", "description": "How many hours may pass without any run of the tour sync check. After that, from the nightly hour on, a run starts even while tour jobs work: it proves nothing for the checks that need a quiet pipeline, but it is stored and the others still run. Read by services/tour_sync/schedule.py.", "value_type": "int", "unit": "hours", "min_value": 12, "max_value": 168, "allowed_values": null, "default_value": 24, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "After how many hours without a run the check starts even if tour jobs are still working.", "raise": "Fewer runs that cannot prove anything during long work; a check that stopped running is noticed later.", "lower": "More runs during long work, most of them without a verdict.", "when": "Raise it if long waves fill the history with runs that prove nothing.", "example": "With the default of 24, a wave that works for three days gets one run a day, each marked as not ready."}, "vi": {"what": "Sau bao nhiêu giờ không có lượt nào thì phép kiểm vẫn chạy dù các job tour còn đang làm việc.", "raise": "Ít lượt không chứng minh được gì hơn khi có việc kéo dài; phép kiểm ngừng chạy sẽ được nhận ra muộn hơn.", "lower": "Nhiều lượt hơn trong lúc có việc kéo dài, phần lớn không có kết luận.", "when": "Tăng nếu các đợt chạy dài làm lịch sử đầy những lượt không chứng minh được gì.", "example": "Với mặc định 24, một đợt chạy kéo dài ba ngày có mỗi ngày một lượt, đều ghi là chưa sẵn sàng."}}},
{"key": "cis.ops.tour_sync_unproven_alert_hours", "app": "cis", "area": "ops", "label": "Tour sync check: Today warns after (hours without a verdict)", "description": "After how many hours without a run that passed or failed the Today page of the tech lead says that the tour data has not been checked. Runs that proved nothing do not count. Read by api/routers/admin_my_work.py through services/tour_sync/store.py.", "value_type": "int", "unit": "hours", "min_value": 24, "max_value": 336, "allowed_values": null, "default_value": 48, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long the tour data may go without a verdict before Today shows a row about it.", "raise": "Fewer rows during long work, and a check that no longer proves anything stays unseen for longer.", "lower": "The row comes sooner, also while a wave is simply still working.", "when": "Raise it if waves often work for more than two days; keep it above the longest time without a run.", "example": "With the default of 48, a check that last passed on Monday at 9 shows a row on Wednesday after 9."}, "vi": {"what": "Dữ liệu tour được phép không có kết luận bao lâu trước khi trang Hôm nay hiện một dòng nhắc.", "raise": "Ít dòng nhắc hơn khi có việc kéo dài, nhưng phép kiểm không còn chứng minh được gì sẽ bị bỏ sót lâu hơn.", "lower": "Dòng nhắc hiện sớm hơn, kể cả khi một đợt chạy chỉ đơn giản là chưa xong.", "when": "Tăng nếu các đợt chạy thường kéo dài hơn hai ngày; luôn để cao hơn thời gian dài nhất không có lượt chạy.", "example": "Với mặc định 48, phép kiểm đạt lần cuối lúc 9 giờ thứ Hai sẽ hiện dòng nhắc sau 9 giờ thứ Tư."}}},
{"key": "cis.ops.tour_sync_close_reason_min_chars", "app": "cis", "area": "ops", "label": "Tour sync check: shortest reason to close a wave without it", "description": "An administrator who closes a rerun wave although no tour sync check has passed (POST /admin/waves/{id}/close) must write a reason of at least this many characters; the reason is kept with the wave. The database accepts 10 to 1000. Read by api/routers/admin_waves.py. Default 20, like the other written reasons of Platform.", "value_type": "int", "unit": "characters", "min_value": 10, "max_value": 500, "allowed_values": null, "default_value": 20, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The shortest written reason the system accepts when a wave is closed without a passing check.", "raise": "Longer reasons and better records of why a wave was closed early.", "lower": "Faster to close, with thinner records of what was left open.", "when": "Keep 20 unless reviews of closed waves show reasons that say too little.", "example": "With the default 20, \"two test uploads left\" (21 characters) is accepted."}, "vi": {"what": "Độ dài tối thiểu của lý do mà hệ thống chấp nhận khi đóng một đợt chạy dù phép kiểm chưa đạt.", "raise": "Lý do dài hơn, hồ sơ rõ hơn về việc vì sao đóng sớm.", "lower": "Đóng nhanh hơn, hồ sơ về phần còn dang dở sơ sài hơn.", "when": "Giữ 20 trừ khi rà soát các đợt đã đóng thấy lý do quá sơ sài.", "example": "Với mặc định 20, \"two test uploads left\" (21 ký tự) được chấp nhận."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.ops.tour_sync_check_timeout_s',
                       'cis.ops.tour_sync_quiet_minutes',
                       'cis.ops.tour_sync_nightly_hour_utc',
                       'cis.ops.tour_sync_keep_days',
                       'cis.ops.tour_sync_max_gap_hours',
                       'cis.ops.tour_sync_unproven_alert_hours',
                       'cis.ops.tour_sync_close_reason_min_chars')
           AND app = 'cis' AND area = 'ops' AND value_type = 'int' AND enforced
           AND approval = CASE key WHEN 'cis.ops.tour_sync_close_reason_min_chars' THEN 'maker_checker' ELSE 'single' END
           AND shared.setting_guide_complete(guide)) <> 7 THEN
        RAISE EXCEPTION 'migration 553: the seven tour sync settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('553', now(), 'AA-1428: seven settings of the tour sync check (cis.ops.tour_sync_check_timeout_s, '
                      'tour_sync_quiet_minutes, tour_sync_nightly_hour_utc, tour_sync_keep_days, '
                      'tour_sync_max_gap_hours, tour_sync_unproven_alert_hours, tour_sync_close_reason_min_chars)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
