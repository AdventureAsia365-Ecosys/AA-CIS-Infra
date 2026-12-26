-- Migration 573: AA-1474 (S323) — two settings of the content waves (CIS 407; tech lead S279: a limit is a setting on
-- Platform › Settings, never a code literal or an env var alone).
--
-- Why. A3 atomize read one tour at a time (a code literal), and a wave doubles the database time of the shared instance
-- with nothing to hold it back.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area ops, scope platform, single approval, enforced:
--        cis.ops.wave_atomize_parallel_tours   int 1-4, default 1 (today's behaviour)
--        cis.ops.wave_db_seconds_per_hour      int 0-7200, default 0 = no cap (today's behaviour)
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the two rows, and register 573.
--
-- Behaviour on apply. None: both defaults are what runs today, and the compiled defaults ship in this PR. No data changes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and a
-- DO post-check. A settings seed ships with the code that reads it (the CIS 559 / 561 / 568 / 570 / 571 precedent), so no
-- readiness raise. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of two rows. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the two keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 573: shared.setting_definition.guide missing (apply 407 and 416 first)';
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
{"key": "cis.ops.wave_atomize_parallel_tours", "app": "cis", "area": "ops", "label": "Content waves: tours read into activities at once", "description": "How many tours the job runner reads into activities (job kind a3_atomize) at the same time, over all workers. Read at every claim, no deploy needed. The same tour is never read twice at once, and these jobs match activities between tours one tour at a time. Read by shared/jobs/lanes.py.", "value_type": "int", "unit": "tours", "min_value": 1, "max_value": 4, "allowed_values": null, "default_value": 1, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many published tours the job runner reads into activities at the same time.", "raise": "A wave finishes sooner; it uses more database connections (up to 7 per tour) and more AI calls a minute.", "lower": "A wave takes longer and leaves more of the database and the AI limits to other work. 1 is one tour after another.", "when": "Raise it before a large wave when the database is quiet; go back when pages get slow or AI calls are throttled.", "example": "With 1, a wave of 10 tours is read one by one; with 4, four tours are read side by side."}, "vi": {"what": "Số tour đã xuất bản mà bộ chạy job đọc thành hoạt động cùng một lúc.", "raise": "Wave xong sớm hơn; dùng nhiều kết nối database hơn (tối đa 7 cho mỗi tour) và nhiều lượt gọi AI mỗi phút hơn.", "lower": "Wave lâu hơn nhưng chừa nhiều database và hạn mức AI hơn cho việc khác. 1 là đọc lần lượt từng tour.", "when": "Tăng trước một wave lớn khi database đang rảnh; giảm lại khi trang chậm hoặc lượt gọi AI bị giới hạn.", "example": "Với 1, wave 10 tour được đọc lần lượt; với 4, bốn tour được đọc song song."}}},
{"key": "cis.ops.wave_db_seconds_per_hour", "app": "cis", "area": "ops", "label": "Content waves: database time per hour", "description": "The seconds of database statement time CIS may use in one clock hour (UTC) while a content wave is open; 0 = no cap. Over it the job runner starts no new tour of the wave until the next hour; running tours finish, and a tour a person publishes is never held. It counts everything CIS runs (its own rows of pg_stat_statements), checked once a minute. Read by shared/jobs/db_budget.py.", "value_type": "int", "unit": "seconds", "min_value": 0, "max_value": 7200, "allowed_values": null, "default_value": 0, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The seconds of database time CIS may use in one hour while a content wave is open. 0 = no cap.", "raise": "Waves pause less often and finish sooner; TripPlanner and the other apps get less of the database.", "lower": "Waves pause more often and take longer; pages of the other apps stay fast. A value below what CIS uses anyway stops every wave.", "when": "Set it after the measuring script has shown what an hour with a wave uses; lower it when trip planner pages slow down during a wave.", "example": "With 300, a wave that has used 300 seconds by 10:40 starts no new tour until 11:00 UTC. Weekly averages are no guide for one hour: a week with a wave averaged 31 seconds an hour, most of it in a few hours."}, "vi": {"what": "Số giây thời gian database mà CIS được dùng trong một giờ khi có wave nội dung đang mở. 0 = không giới hạn.", "raise": "Wave ít bị tạm dừng và xong sớm hơn; TripPlanner và các ứng dụng khác còn ít database hơn.", "lower": "Wave tạm dừng nhiều hơn và lâu hơn; trang của các ứng dụng khác vẫn nhanh. Giá trị thấp hơn mức CIS vẫn dùng thường ngày sẽ chặn mọi wave.", "when": "Đặt sau khi script đo cho biết một giờ có wave dùng bao nhiêu; giảm khi trang TripPlanner chậm trong lúc chạy wave.", "example": "Với 300, wave dùng hết 300 giây lúc 10:40 sẽ không bắt đầu tour mới cho tới 11:00 UTC. Trung bình tuần không dùng để đặt mức cho một giờ: tuần có wave trung bình 31 giây mỗi giờ, phần lớn dồn vào vài giờ."}}}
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
         WHERE key IN ('cis.ops.wave_atomize_parallel_tours', 'cis.ops.wave_db_seconds_per_hour')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 2 THEN
        RAISE EXCEPTION 'migration 573: the two wave settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('573', now(), 'AA-1474: two settings of the content waves (cis.ops.wave_atomize_parallel_tours, '
                      'cis.ops.wave_db_seconds_per_hour)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
