-- Migration 533: AA-1368 (S308; business owner answer 02/12/2026, question 12) — the Review Queue gets an assigned
-- reviewer and a due date for each held tour, and five policy values of the assignment in the platform settings
-- registry.
--
-- Why. Held tours (for example the elephant-riding policy holds) waited in the Review Queue with no owner and no
-- deadline. The business owner chose: "assign one staff member to read each tour and decide sell or fix". In the S308
-- team (root ADR 0025, Note S308) the business owner approves tour content, so she is the default reviewer
-- (configurable). The AA-1368 code PR assigns rows one at a time or in bulk, shows "Late" / "Due today", sends
-- a daily reminder through the admin bell and writes one audit row per decision.
--
-- What:
--   1. silver_aa_internal.review_queue, four nullable columns (no default, no backfill):
--        assigned_to   uuid: the reviewer, a shared.admin_users.id. No foreign key on purpose (the API checks the
--                      person: active, holds review.act; a FK on admin_users breaks the integration tests that delete
--                      from or replay it). NULL = unassigned.
--        assigned_by   text <= 100: who assigned it, 'admin:<id>' or 'system:auto_assign' (the daily pass).
--        assigned_at   timestamptz: when.
--        due_at        timestamptz: the deadline (the code sets the end of an ICT day).
--      CHECK review_queue_assignment_chk: assigned_to and due_at are both set or both NULL, and assigned_by is at
--      most 100 characters. No existing row has either column, so the CHECK cannot fail on data.
--   2. Partial index idx_review_queue_assignee_pending (assigned_to, due_at) WHERE review_status = 'pending': the
--      "assigned to me" filter, the My work tile and the daily reminder digest read only pending rows by reviewer.
--   3. Five rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single
--      approval, no evidence, no env override, enforced (services/quality/review_settings.py names the keys):
--        cis.content.review.due_days           int days 1-30, default 3 (a new assignment is due at the end of the
--                                              ICT day this many days ahead)
--        cis.content.review.default_reviewer   enum business_owner | platform_owner, default business_owner
--        cis.content.review.auto_assign        bool, default true (the daily pass assigns the unassigned pending
--                                              rows to the default reviewer)
--        cis.content.review.reminders_enabled  bool, default true (the daily pass writes one bell row per reviewer
--                                              with open rows)
--        cis.content.review.reminder_hour_ict  int hour 0-23, default 8 (the daily pass runs from this ICT hour)
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   4. Register 533.
--
-- Behaviour on apply. None for running code until the AA-1368 code PR ships: nothing on main reads or writes the new
-- columns, the settings have no value row (the reader serves the compiled defaults), and the index covers no
-- assigned row. The code PR (applied after this file) raises readiness to 533.
--
-- PII (DM-6.1). assigned_to / assigned_by are internal staff ids (the same kind as reviewed_by); no name, no contact.
-- DM-7.1: no new table (the columns follow the review queue's retention).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): additive columns, a constraint, an index and
-- config rows. MIG-4 order: this file ships in a migration-only PR with services/quality/review_settings.py (the keys,
-- for the settings-lint reader check) and the regenerated compiled defaults, Infra Migration Apply applies it on Dev
-- when every job table is idle (root ADR 0017a), then the code PR merges.
--
-- Number. 533 (assigned by the S308 orchestrator). If the owner main max + 1 differs at merge, renumber: git grep
-- '533_' and "'533'" (this file, shared/settings/compiled_defaults.json's _generated line,
-- tests/integration/test_aa1368_migration_533.py, docs/implementation-notes/AA-1368*.md, api/core/readiness.py).
--
-- Preflight (read-only; expected: table 1, new columns 0, pending rows a few hundred at most on Dev):
--   SELECT to_regclass('silver_aa_internal.review_queue') IS NOT NULL AS table_present,
--          (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'silver_aa_internal'
--              AND table_name = 'review_queue' AND column_name IN ('assigned_to', 'due_at')) AS present,
--          (SELECT count(*) FROM silver_aa_internal.review_queue WHERE review_status = 'pending') AS pending;
--
-- Runner. No SET ROLE: DB Migrate runs cis/ files as cis_owner, the owner of silver_aa_internal.review_queue and of
-- the settings tables. No grant change: cis_app holds table-level grants on review_queue, which cover new columns.
--
-- Locks. ALTER TABLE ... ADD COLUMN (nullable, no default: catalog only) and ADD CONSTRAINT (a scan of a few hundred
-- rows) take ACCESS EXCLUSIVE on review_queue, and CREATE INDEX (non-concurrent, a few hundred rows) a SHARE lock,
-- held until COMMIT, well under a second; the Review Queue page and the S1 enqueue wait that long. lock_timeout 10s:
-- fail fast and re-run when idle. Idempotent (IF NOT EXISTS, a guarded constraint, ON CONFLICT DO NOTHING), one
-- transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DROP INDEX the index; ALTER TABLE
-- silver_aa_internal.review_queue DROP CONSTRAINT review_queue_assignment_chk, DROP COLUMN the four columns; DELETE
-- the five keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regclass('silver_aa_internal.review_queue') IS NULL THEN
        RAISE EXCEPTION 'migration 533: silver_aa_internal.review_queue missing';
    END IF;
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 533: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 533: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- ── 1. The columns ─────────────────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE silver_aa_internal.review_queue
    ADD COLUMN IF NOT EXISTS assigned_to UUID,
    ADD COLUMN IF NOT EXISTS assigned_by TEXT,
    ADD COLUMN IF NOT EXISTS assigned_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS due_at TIMESTAMPTZ;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'review_queue_assignment_chk'
                      AND conrelid = 'silver_aa_internal.review_queue'::regclass) THEN
        ALTER TABLE silver_aa_internal.review_queue ADD CONSTRAINT review_queue_assignment_chk
            CHECK ((assigned_to IS NULL) = (due_at IS NULL) AND char_length(assigned_by) <= 100);
    END IF;
END $$;

COMMENT ON COLUMN silver_aa_internal.review_queue.assigned_to IS
    'AA-1368 (CIS 533): the reviewer of this row, a shared.admin_users.id (no FK; the API checks the person is active '
    'and holds review.act). NULL = unassigned. Set by POST /admin/review-queue/assign or the daily review assignment '
    'pass (setting cis.content.review.auto_assign).';
COMMENT ON COLUMN silver_aa_internal.review_queue.assigned_by IS
    'AA-1368 (CIS 533): who assigned the row: admin:<admin_users.id> or system:auto_assign.';
COMMENT ON COLUMN silver_aa_internal.review_queue.due_at IS
    'AA-1368 (CIS 533): the review deadline, the end (23:59:59 ICT) of a day; set together with assigned_to. Late = '
    'past due_at while pending.';

-- ── 2. The index ───────────────────────────────────────────────────────────────────────────────────────────────────
CREATE INDEX IF NOT EXISTS idx_review_queue_assignee_pending
    ON silver_aa_internal.review_queue (assigned_to, due_at)
    WHERE review_status = 'pending';

-- ── 3. The settings ────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.review.due_days", "app": "cis", "area": "content", "label": "Review Queue: days to review an assigned tour", "description": "How many days a reviewer has for a Review Queue row assigned to them: the due date is the end (23:59 ICT) of the day this many days after the assignment. The assign dialog proposes it and the person may pick another date; the daily auto-assign uses it as it is. A row past its due date shows Late, one due before 23:59 ICT today shows Due today. Read by services/quality/review_assignment.py. 1-30 days.", "value_type": "int", "unit": "days", "min_value": 1, "max_value": 30, "allowed_values": null, "default_value": 3, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many days a reviewer gets to read a held tour assigned to them and decide to sell it or send it back to fix. The Review Queue and My work show the due date and mark a late tour.", "raise": "Reviewers get more time, so fewer tours show as late, but a held tour may stay off sale longer before anyone looks at it.", "lower": "Held tours are decided sooner and come back on sale faster, but the reviewer gets more reminders and more tours show as late.", "when": "Raise it when the reviewer is away or the queue is long for a while; lower it when held tours wait too long off sale.", "example": "With the default of 3 days, a tour assigned on Monday is due at the end of Thursday (Vietnam time)."}, "vi": {"what": "Số ngày người duyệt có để đọc một tour bị giữ được giao cho mình và quyết định bán hay trả về sửa. Review Queue và My work hiện hạn duyệt và đánh dấu tour trễ hạn.", "raise": "Người duyệt có thêm thời gian nên ít tour bị trễ hạn hơn, nhưng tour bị giữ có thể nằm ngoài danh sách bán lâu hơn trước khi có người xem.", "lower": "Tour bị giữ được quyết định sớm hơn và quay lại bán nhanh hơn, nhưng người duyệt nhận nhiều nhắc việc hơn và nhiều tour bị trễ hạn hơn.", "when": "Tăng khi người duyệt vắng mặt hoặc hàng chờ dài trong một thời gian; giảm khi tour bị giữ chờ quá lâu ngoài danh sách bán.", "example": "Với mặc định 3 ngày, tour được giao vào thứ Hai sẽ đến hạn vào cuối ngày thứ Năm (giờ Việt Nam)."}}},
{"key": "cis.content.review.default_reviewer", "app": "cis", "area": "content", "label": "Review Queue: default reviewer", "description": "Who reviews a held tour when nobody chose a reviewer: the assign dialog's preselected person and the daily auto-assign. business_owner = the staff member with the business-owner marker; platform_owner = the oldest active platform owner. When that person is missing, inactive or cannot review (no review.act), the other one is used; when neither fits, the row stays unassigned. Read by services/quality/review_assignment.py.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["business_owner", "platform_owner"], "default_value": "business_owner", "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The person who reviews a held tour by default: the business owner, or the platform owner (the tech lead). New held tours are assigned to this person, and the assign dialog suggests them first.", "raise": "business_owner: the person who approves tour content decides every held tour by default, as the business owner asked.", "lower": "platform_owner: the tech lead gets the held tours by default, for example while the business owner is away.", "when": "Switch to platform_owner while the business owner cannot review for a while; switch back when she returns.", "example": "With the default business_owner, a new held tour is assigned to the business owner and is due a few days later."}, "vi": {"what": "Người mặc định duyệt tour bị giữ: chủ doanh nghiệp, hoặc chủ nền tảng (trưởng nhóm kỹ thuật). Tour bị giữ mới được giao cho người này và hộp thoại giao việc gợi ý người này trước.", "raise": "business_owner: người duyệt nội dung tour quyết định mọi tour bị giữ theo mặc định, đúng như chủ doanh nghiệp yêu cầu.", "lower": "platform_owner: trưởng nhóm kỹ thuật nhận tour bị giữ theo mặc định, ví dụ khi chủ doanh nghiệp đi vắng.", "when": "Chuyển sang platform_owner khi chủ doanh nghiệp không duyệt được trong một thời gian; chuyển lại khi chị ấy quay lại.", "example": "Với mặc định business_owner, tour bị giữ mới được giao cho chủ doanh nghiệp và đến hạn sau vài ngày."}}},
{"key": "cis.content.review.auto_assign", "app": "cis", "area": "content", "label": "Review Queue: assign new held tours automatically", "description": "Whether the daily review assignment pass (job review_assignment_tick, queued by the api's ops metrics sampler once per ICT day from cis.content.review.reminder_hour_ict) assigns every unassigned pending Review Queue row to the default reviewer (cis.content.review.default_reviewer), due cis.content.review.due_days later. It also moves a row whose reviewer was disabled or lost review.act back to the default reviewer. Off: new rows stay unassigned until someone assigns them on the Review Queue. Read by services/quality/review_assignment.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether new held tours get the default reviewer and a due date automatically once a day, so no held tour waits without an owner.", "raise": "On: every held tour gets a reviewer and a due date within a day, even when nobody opens the Review Queue.", "lower": "Off: a held tour waits unassigned until a person assigns it on the Review Queue; nothing reminds anyone about it.", "when": "Turn it off only while the team assigns every held tour by hand, for example to split a large backlog between people.", "example": "With the default (on), a tour held on Tuesday afternoon is assigned to the default reviewer on Wednesday morning."}, "vi": {"what": "Có tự động giao người duyệt mặc định và hạn duyệt cho tour bị giữ mới mỗi ngày một lần hay không, để không tour bị giữ nào chờ mà không có người phụ trách.", "raise": "Bật: mọi tour bị giữ có người duyệt và hạn duyệt trong vòng một ngày, kể cả khi không ai mở Review Queue.", "lower": "Tắt: tour bị giữ chờ mà không có người phụ trách tới khi có người giao trên Review Queue; không ai được nhắc về nó.", "when": "Chỉ tắt khi nhóm tự giao từng tour bị giữ bằng tay, ví dụ để chia một lượng tồn lớn cho nhiều người.", "example": "Với mặc định (bật), tour bị giữ chiều thứ Ba được giao cho người duyệt mặc định vào sáng thứ Tư."}}},
{"key": "cis.content.review.reminders_enabled", "app": "cis", "area": "content", "label": "Review Queue: daily reminder to reviewers", "description": "Whether the daily review assignment pass writes one admin bell row (shared.notifications, event review.assignment.reminder, roles admin and content) per reviewer who has pending Review Queue rows assigned: how many, how many are late and how many are due today. Off: no reminder; the rows still show on the Review Queue and on My work. Read by services/quality/review_assignment.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether each reviewer gets one reminder a day in the notification bell, saying how many held tours wait for them, how many are late and how many are due today.", "raise": "On: a reviewer is reminded every morning while held tours wait for them.", "lower": "Off: no daily reminder; reviewers see their tours only when they open My work or the Review Queue.", "when": "Turn it off when the reminders are noise, for example while the whole team works the queue every day anyway.", "example": "With the default (on), a reviewer with 4 held tours, 1 of them late, sees one reminder in the bell each morning."}, "vi": {"what": "Mỗi người duyệt có nhận một nhắc việc mỗi ngày trên chuông thông báo hay không, cho biết bao nhiêu tour bị giữ đang chờ họ, bao nhiêu đã trễ hạn và bao nhiêu đến hạn hôm nay.", "raise": "Bật: người duyệt được nhắc mỗi sáng khi còn tour bị giữ chờ họ.", "lower": "Tắt: không có nhắc việc hằng ngày; người duyệt chỉ thấy tour của mình khi mở My work hoặc Review Queue.", "when": "Tắt khi nhắc việc trở thành nhiễu, ví dụ khi cả nhóm đã xử lý hàng chờ mỗi ngày.", "example": "Với mặc định (bật), người duyệt có 4 tour bị giữ, 1 tour trễ hạn, thấy một nhắc việc trên chuông mỗi sáng."}}},
{"key": "cis.content.review.reminder_hour_ict", "app": "cis", "area": "content", "label": "Review Queue: hour of the daily assignment and reminder (Vietnam time)", "description": "From which hour (ICT, UTC+7) of each day the api's ops metrics sampler queues the daily review assignment pass (job review_assignment_tick, idempotency key per ICT day): the auto-assign of new held tours and the reviewer reminders. Read by services/quality/review_assignment.py. 0-23.", "value_type": "int", "unit": "hour", "min_value": 0, "max_value": 23, "allowed_values": null, "default_value": 8, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The hour of the day, in Vietnam time, from which the daily pass assigns new held tours and sends the reviewer reminders.", "raise": "A later hour: the reminder arrives later in the day and includes the tours held during the morning.", "lower": "An earlier hour: the reminder is waiting when the working day starts, but tours held after it wait for the next day's pass.", "when": "Change it when the reviewer starts work at another time, so the reminder is the first thing they see.", "example": "With the default of 8, the pass runs once a day soon after 8 in the morning, Vietnam time."}, "vi": {"what": "Giờ trong ngày, theo giờ Việt Nam, mà từ đó lượt chạy hằng ngày giao tour bị giữ mới và gửi nhắc việc cho người duyệt.", "raise": "Giờ muộn hơn: nhắc việc đến muộn hơn trong ngày và gồm cả các tour bị giữ trong buổi sáng.", "lower": "Giờ sớm hơn: nhắc việc đã có sẵn khi bắt đầu ngày làm việc, nhưng tour bị giữ sau giờ đó phải chờ lượt chạy ngày hôm sau.", "when": "Đổi khi người duyệt bắt đầu làm việc vào giờ khác, để nhắc việc là thứ đầu tiên họ thấy.", "example": "Với mặc định 8, lượt chạy diễn ra mỗi ngày một lần ngay sau 8 giờ sáng giờ Việt Nam."}}}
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
         WHERE key IN ('cis.content.review.due_days', 'cis.content.review.default_reviewer',
                       'cis.content.review.auto_assign', 'cis.content.review.reminders_enabled',
                       'cis.content.review.reminder_hour_ict')
           AND approval = 'single' AND enforced) <> 5 THEN
        RAISE EXCEPTION 'migration 533: the five review assignment keys are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('533', now(),
        'AA-1368: Review Queue reviewer and due date columns, assignee index and five review assignment settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
