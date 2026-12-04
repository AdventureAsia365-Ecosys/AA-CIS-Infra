-- Migration 502: AA-1197 slice 1 (S299) — the monthly AWS bill of each ecosystem account: one row per (account,
-- month, revision) with its totals and status, its lines by service x record type and by billing entity x record
-- type, a guard that freezes a closed month, and the three settings of the refresh.
--
-- Why. The Spend page only knows Cost Explorer DAILY figures (shared.cost_explorer_snapshot, CIS 167 / AA-1002 S10),
-- stored net of credits, without Cost Explorer's Estimated flag, NetUnblendedCost or the billing entity (AWS vs AWS
-- Marketplace). Nobody can say "the bill of October for the main account was X, final" or hand finance a frozen
-- figure. Slice 1 stores the bill of a month as Cost Explorer reports it (MONTHLY UnblendedCost + NetUnblendedCost),
-- marks it estimated until AWS stops revising it, final after the close day, and closed (frozen) by an administrator.
--
-- What:
--   1. shared.aws_bill_month: bill_id (identity), account_key (a logical key: infra, llm_fallback, llm_serving,
--      management; never an AWS account ID: the ID is resolved at run time for the page), month (the first day),
--      revision (1, 2, ...: a correction of a closed month is a new revision), status estimated | final | closed,
--      source 'ce', the totals at Cost Explorer precision numeric(20,10) (unblended_total, net_unblended_total,
--      tax_total, credit_total, refund_total, marketplace_total), estimated (Cost Explorer's flag for the month),
--      fetched_at, created_at, final_at, closed_at, closed_by (admin:<admin_users.id>). UNIQUE (account_key, month,
--      revision).
--   2. shared.aws_bill_line: line_id (identity), bill_id (FK), dimension service | billing_entity, service or
--      billing_entity (the other one NULL), record_type (Usage, Tax, Credit, Refund, ...), unblended, net_unblended,
--      estimated. UNIQUE NULLS NOT DISTINCT (bill_id, dimension, service, billing_entity, record_type).
--   3. Trigger shared.aws_bill_month_guard (BEFORE INSERT / UPDATE / DELETE): no insert straight as closed; a revision
--      n > 1 needs revision n-1 of the same account and month to exist and be closed (at most one open revision per
--      month); UPDATE and DELETE of a closed row are refused; account_key, month, revision never change; closed only
--      from final, with closed_at and closed_by set.
--      Trigger shared.aws_bill_line_guard (BEFORE INSERT / UPDATE / DELETE): a line of a closed bill is never written
--      (the bill row is read FOR SHARE, so a close and a refresh of the same bill serialise).
--      Trigger shared.aws_bill_no_truncate (BEFORE TRUNCATE, both tables): refused.
--      The guards fire for every role (owner and superuser included); only session_replication_role = replica, in a
--      reviewed DRY RUN file, passes them.
--   4. Grants: cis_app SELECT, INSERT, UPDATE on shared.aws_bill_month (DELETE revoked: a bill is never removed by
--      the app; CIS 245's default privileges would give it), SELECT, INSERT, UPDATE, DELETE on shared.aws_bill_line
--      (a refresh replaces the lines of an open bill; the guard refuses it on a closed one). No other role.
--   5. Four settings in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json), area "spend", scope platform, single approval, enforced (the keys
--      are named by api/services/aws_bill_settings.py):
--        cis.spend.aws_bill_refresh_enabled  bool, default true: the daily aws_bill_refresh job (about 0.04 USD a run)
--        cis.spend.aws_bill_close_day        int day of the month 1-28, default 5: from this day a month that Cost
--                                            Explorer no longer marks Estimated becomes final
--        cis.spend.aws_bill_accounts         list, allowed infra, llm_fallback, llm_serving, management; default
--                                            all four (an account whose Cost Explorer reader is not set up shows
--                                            "not configured" and costs nothing)
--        cis.spend.aws_bill_weak_answer_drop_share  numeric 0.1-0.9, default 0.5: a refresh never replaces a stored
--                                            non-zero bill whose gross usage the new answer cuts by more than this
--                                            share (nor with an empty or zero answer): the months before an
--                                            organization move come back empty, zero or pro forma
--   6. Register 502.
--
-- PII (DM-6.1). None: AWS service names, record types, amounts; closed_by is an actor id, never an e-mail. No tenant
-- column (platform cost), so no RLS (X2 rule a does not apply), like shared.cost_explorer_snapshot.
--
-- Retention (DM-7.1). Proposed: kept for good (a few rows a month per account; the closed bills are the record finance
-- reads). No deletion job. Row in root data standards Part B section 7 and the table rows in root
-- docs/database/schema-ownership.md, in the root PR of this change.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): new tables, but with trigger functions, a
-- REVOKE and a settings seed (INSERT into an existing table), which the expand lint does not take. Migration-only PR
-- (MIG-4), then the code PR (the code feature-detects the tables: 42P01 = "not migrated", HTTP 503).
--
-- Behaviour on apply: none. Both tables are empty; nothing on main reads them or the keys.
--
-- Number. Owner main max + 1, after the place picker settings file of another S299 lane. If the owner main max + 1
-- differs at merge, renumber: git grep '502_' and "'502'" (this file, tests/integration/test_aa1197_migration_502.py,
-- shared/settings/compiled_defaults.json, docs/implementation-notes/AA-1197.md).
--
-- Locks. CREATE TABLE / FUNCTION / TRIGGER on new objects; one INSERT of four rows into shared.setting_definition
-- (its guard allows the file's role, cis_owner). lock_timeout 5s. Idempotent (IF NOT EXISTS, CREATE OR REPLACE,
-- DROP TRIGGER IF EXISTS before CREATE TRIGGER, ON CONFLICT DO NOTHING), one transaction, self-registering.
--
-- Rollback (a new forward migration, after the code PR is reverted; destructive, DRY RUN): DROP TABLE
-- shared.aws_bill_line, shared.aws_bill_month; DROP FUNCTION shared.aws_bill_month_guard(),
-- shared.aws_bill_line_guard(), shared.aws_bill_no_truncate(); DELETE the four keys' value rows, then the keys.
--
-- X1. One BEGIN … COMMIT block, no role switch. Migration Apply runs cis/ files as cis_owner, the owner of schema
-- shared.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- ── 1. The bill of a month ────────────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.aws_bill_month (
    bill_id              bigint          GENERATED ALWAYS AS IDENTITY,
    account_key          text            NOT NULL,
    month                date            NOT NULL,
    revision             integer         NOT NULL DEFAULT 1,
    status               text            NOT NULL DEFAULT 'estimated',
    source               text            NOT NULL DEFAULT 'ce',
    unblended_total      numeric(20,10)  NOT NULL DEFAULT 0,
    net_unblended_total  numeric(20,10)  NOT NULL DEFAULT 0,
    tax_total            numeric(20,10)  NOT NULL DEFAULT 0,
    credit_total         numeric(20,10)  NOT NULL DEFAULT 0,
    refund_total         numeric(20,10)  NOT NULL DEFAULT 0,
    marketplace_total    numeric(20,10)  NOT NULL DEFAULT 0,
    estimated            boolean         NOT NULL DEFAULT true,
    fetched_at           timestamptz     NOT NULL DEFAULT now(),
    created_at           timestamptz     NOT NULL DEFAULT now(),
    final_at             timestamptz,
    closed_at            timestamptz,
    closed_by            text,
    CONSTRAINT aws_bill_month_pkey PRIMARY KEY (bill_id),
    CONSTRAINT aws_bill_month_revision_key UNIQUE (account_key, month, revision),
    CONSTRAINT aws_bill_month_account_chk CHECK (account_key ~ '^[a-z][a-z0-9_]{0,31}$'),
    CONSTRAINT aws_bill_month_month_chk CHECK (month = date_trunc('month', month)::date AND month >= DATE '2020-01-01'),
    CONSTRAINT aws_bill_month_revision_chk CHECK (revision >= 1),
    CONSTRAINT aws_bill_month_status_chk CHECK (status IN ('estimated', 'final', 'closed')),
    CONSTRAINT aws_bill_month_source_chk CHECK (source IN ('ce')),
    CONSTRAINT aws_bill_month_final_chk CHECK ((status = 'estimated') = (final_at IS NULL)),
    CONSTRAINT aws_bill_month_closed_chk CHECK ((status = 'closed') = (closed_at IS NOT NULL)
        AND (status = 'closed') = (closed_by IS NOT NULL)),
    CONSTRAINT aws_bill_month_closed_by_chk CHECK (closed_by IS NULL OR char_length(closed_by) BETWEEN 1 AND 64)
);

CREATE INDEX IF NOT EXISTS aws_bill_month_month_idx ON shared.aws_bill_month (month DESC, account_key, revision DESC);

COMMENT ON TABLE shared.aws_bill_month IS
    'AA-1197 (CIS 502): the monthly AWS bill of one ecosystem account as Cost Explorer reports it (MONTHLY '
    'UnblendedCost + NetUnblendedCost, job kind aws_bill_refresh). status estimated (Cost Explorer may still revise '
    'it) -> final (from the close day cis.spend.aws_bill_close_day, once Cost Explorer no longer marks it Estimated) '
    '-> closed (an administrator froze it; trigger aws_bill_month_guard refuses any change). A correction of a closed '
    'month is a new revision. Proposed retention: kept for good (DM-7.1).';
COMMENT ON COLUMN shared.aws_bill_month.account_key IS
    'AA-1197 (502): logical account key (infra, llm_fallback, llm_serving, management); never an AWS account ID.';
COMMENT ON COLUMN shared.aws_bill_month.estimated IS
    'AA-1197 (502): Cost Explorer''s Estimated flag of the month at the last fetch.';
COMMENT ON COLUMN shared.aws_bill_month.marketplace_total IS
    'AA-1197 (502): UnblendedCost of the billing entity "AWS Marketplace" (from the billing-entity lines).';
COMMENT ON COLUMN shared.aws_bill_month.closed_by IS
    'AA-1197 (502): admin:<admin_users.id> of the administrator who closed the month. Never an e-mail.';

-- ── 2. Its lines ──────────────────────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.aws_bill_line (
    line_id         bigint          GENERATED ALWAYS AS IDENTITY,
    bill_id         bigint          NOT NULL,
    dimension       text            NOT NULL,
    service         text,
    billing_entity  text,
    record_type     text            NOT NULL,
    unblended       numeric(20,10)  NOT NULL,
    net_unblended   numeric(20,10)  NOT NULL,
    estimated       boolean         NOT NULL,
    CONSTRAINT aws_bill_line_pkey PRIMARY KEY (line_id),
    CONSTRAINT aws_bill_line_bill_fkey FOREIGN KEY (bill_id) REFERENCES shared.aws_bill_month (bill_id),
    CONSTRAINT aws_bill_line_key UNIQUE NULLS NOT DISTINCT (bill_id, dimension, service, billing_entity, record_type),
    CONSTRAINT aws_bill_line_dimension_chk CHECK (
        (dimension = 'service' AND service IS NOT NULL AND billing_entity IS NULL)
        OR (dimension = 'billing_entity' AND billing_entity IS NOT NULL AND service IS NULL)),
    CONSTRAINT aws_bill_line_text_chk CHECK (char_length(record_type) BETWEEN 1 AND 100
        AND (service IS NULL OR char_length(service) BETWEEN 1 AND 300)
        AND (billing_entity IS NULL OR char_length(billing_entity) BETWEEN 1 AND 100))
);

COMMENT ON TABLE shared.aws_bill_line IS
    'AA-1197 (CIS 502): the lines of a shared.aws_bill_month row: dimension service (SERVICE x RECORD_TYPE) or '
    'billing_entity (BILLING_ENTITY x RECORD_TYPE), each the month''s UnblendedCost and NetUnblendedCost. A refresh '
    'replaces the lines of an open bill; trigger aws_bill_line_guard refuses any write to the lines of a closed one.';

-- ── 3. The guards ─────────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION shared.aws_bill_month_guard() RETURNS trigger
    LANGUAGE plpgsql AS $fn$
DECLARE
    v_prev text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status = 'closed' THEN
            RAISE EXCEPTION 'shared.aws_bill_month: a bill is never inserted as closed (%, %)', NEW.account_key,
                NEW.month USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.revision > 1 THEN
            SELECT status INTO v_prev FROM shared.aws_bill_month
             WHERE account_key = NEW.account_key AND month = NEW.month AND revision = NEW.revision - 1;
            IF v_prev IS DISTINCT FROM 'closed' THEN
                RAISE EXCEPTION 'shared.aws_bill_month: revision % of (%, %) needs revision % closed first (it is %)',
                    NEW.revision, NEW.account_key, NEW.month, NEW.revision - 1, coalesce(v_prev, 'missing')
                    USING ERRCODE = 'check_violation';
            END IF;
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'closed' THEN
        RAISE EXCEPTION 'shared.aws_bill_month: % of a closed month is refused (%, %, revision %); a correction is a '
            'new revision', TG_OP, OLD.account_key, OLD.month, OLD.revision USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    IF NEW.account_key IS DISTINCT FROM OLD.account_key OR NEW.month IS DISTINCT FROM OLD.month
       OR NEW.revision IS DISTINCT FROM OLD.revision OR NEW.bill_id IS DISTINCT FROM OLD.bill_id THEN
        RAISE EXCEPTION 'shared.aws_bill_month: account_key, month and revision never change'
            USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.status = 'closed' AND OLD.status <> 'final' THEN
        RAISE EXCEPTION 'shared.aws_bill_month: only a final month can be closed (%, % is %)', OLD.account_key,
            OLD.month, OLD.status USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$fn$;

COMMENT ON FUNCTION shared.aws_bill_month_guard() IS
    'AA-1197 (CIS 502): a closed bill is frozen (no UPDATE / DELETE); no insert as closed; revision n needs revision '
    'n-1 closed; account, month and revision never change; closed only from final.';

CREATE OR REPLACE FUNCTION shared.aws_bill_line_guard() RETURNS trigger
    LANGUAGE plpgsql AS $fn$
DECLARE
    v_status text;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        SELECT status INTO v_status FROM shared.aws_bill_month WHERE bill_id = OLD.bill_id FOR SHARE;
        IF v_status = 'closed' THEN
            RAISE EXCEPTION 'shared.aws_bill_line: % of a line of a closed bill is refused (bill %)', TG_OP,
                OLD.bill_id USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        SELECT status INTO v_status FROM shared.aws_bill_month WHERE bill_id = NEW.bill_id FOR SHARE;
        IF v_status = 'closed' THEN
            RAISE EXCEPTION 'shared.aws_bill_line: % of a line of a closed bill is refused (bill %)', TG_OP,
                NEW.bill_id USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    RETURN OLD;
END
$fn$;

COMMENT ON FUNCTION shared.aws_bill_line_guard() IS
    'AA-1197 (CIS 502): refuses INSERT / UPDATE / DELETE of a line whose bill (shared.aws_bill_month) is closed.';

CREATE OR REPLACE FUNCTION shared.aws_bill_no_truncate() RETURNS trigger
    LANGUAGE plpgsql AS $fn$
BEGIN
    RAISE EXCEPTION '%: TRUNCATE is refused (closed AWS bills are frozen)', TG_TABLE_NAME
        USING ERRCODE = 'check_violation';
END
$fn$;

DROP TRIGGER IF EXISTS aws_bill_month_guard_trg ON shared.aws_bill_month;
CREATE TRIGGER aws_bill_month_guard_trg
    BEFORE INSERT OR UPDATE OR DELETE ON shared.aws_bill_month
    FOR EACH ROW EXECUTE FUNCTION shared.aws_bill_month_guard();
DROP TRIGGER IF EXISTS aws_bill_month_no_truncate_trg ON shared.aws_bill_month;
CREATE TRIGGER aws_bill_month_no_truncate_trg
    BEFORE TRUNCATE ON shared.aws_bill_month
    FOR EACH STATEMENT EXECUTE FUNCTION shared.aws_bill_no_truncate();
DROP TRIGGER IF EXISTS aws_bill_line_guard_trg ON shared.aws_bill_line;
CREATE TRIGGER aws_bill_line_guard_trg
    BEFORE INSERT OR UPDATE OR DELETE ON shared.aws_bill_line
    FOR EACH ROW EXECUTE FUNCTION shared.aws_bill_line_guard();
DROP TRIGGER IF EXISTS aws_bill_line_no_truncate_trg ON shared.aws_bill_line;
CREATE TRIGGER aws_bill_line_no_truncate_trg
    BEFORE TRUNCATE ON shared.aws_bill_line
    FOR EACH STATEMENT EXECUTE FUNCTION shared.aws_bill_no_truncate();

-- ── 4. Grants ─────────────────────────────────────────────────────────────────────────────────────────────────────
GRANT SELECT, INSERT, UPDATE ON shared.aws_bill_month TO cis_app;
REVOKE DELETE, TRUNCATE ON shared.aws_bill_month FROM cis_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON shared.aws_bill_line TO cis_app;
REVOKE TRUNCATE ON shared.aws_bill_line FROM cis_app;

-- ── 5. Settings ───────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.spend.aws_bill_refresh_enabled", "app": "cis", "area": "spend", "label": "Monthly AWS bills: daily refresh on", "description": "On: once per UTC day, from the hour of cis.spend.ce_daily_refresh_hour_utc, the api's ops metrics sampler queues one aws_bill_refresh job (services/jobs/aws_bill_refresh_job.py). It reads the monthly bill of each account in cis.spend.aws_bill_accounts from AWS Cost Explorer (MONTHLY, by service and record type, and by billing entity and record type) for the current month and, until it is final, the previous month, and stores it in shared.aws_bill_month / shared.aws_bill_line (AI & spend > Spend > Monthly bills). About 0.01 USD per Cost Explorer request, 2 requests per account a run. Off: nothing is queued; the stored bills keep their last figures.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether the platform reads each account's monthly AWS bill from Cost Explorer once a day by itself.", "raise": "On: the Monthly bills tab shows this month and last month at most about a day old; each run costs about 0.04 USD (about 1.2 USD a month).", "lower": "Off: no daily charge; the stored bills keep their last figures and last month never becomes final by itself.", "when": "Leave it on while the AWS bills are watched; turn it off only when no account runs anything.", "example": "With the default on and the hour at 1, the bills are read a little after 01:00 UTC (08:00 in Vietnam) every day."}, "vi": {"what": "Nền tảng có tự đọc hoá đơn AWS hằng tháng của từng tài khoản từ Cost Explorer mỗi ngày một lần hay không.", "raise": "Bật: tab Monthly bills hiện tháng này và tháng trước, cũ nhất khoảng một ngày; mỗi lượt tốn khoảng 0.04 USD (khoảng 1.2 USD mỗi tháng).", "lower": "Tắt: không tốn tiền mỗi ngày; hoá đơn đã lưu giữ số cuối cùng và tháng trước không tự chuyển sang chốt.", "when": "Để bật khi còn theo dõi hoá đơn AWS; chỉ tắt khi không tài khoản nào chạy gì.", "example": "Với mặc định bật và giờ chạy là 1, hoá đơn được đọc ngay sau 01:00 UTC (08:00 giờ Việt Nam) mỗi ngày."}}},
{"key": "cis.spend.aws_bill_close_day", "app": "cis", "area": "spend", "label": "Monthly AWS bills: close day", "description": "The day of the following month from which a month's AWS bill becomes final: on or after this day (UTC), the aws_bill_refresh job marks the previous month final once AWS Cost Explorer no longer marks it Estimated, and stops reading it. A final month can then be closed (frozen) by an administrator on AI & spend > Spend > Monthly bills. Before this day the month stays estimated even when Cost Explorer has dropped the flag.", "value_type": "int", "unit": "day of month", "min_value": 1, "max_value": 28, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "From which day of the next month a month's AWS bill counts as final.", "raise": "A later day: the bill is read for more days and catches late credits, refunds and taxes; it becomes final and closable later.", "lower": "An earlier day: the bill becomes final sooner; a late adjustment from AWS may then need a correction (a new revision).", "when": "Move it when AWS usually issues its invoice on another day, or when finance needs the figure earlier.", "example": "With the default 5, October's bill becomes final from 5 November, once Cost Explorer no longer marks October as estimated."}, "vi": {"what": "Từ ngày nào của tháng sau thì hoá đơn AWS của một tháng được coi là đã chốt.", "raise": "Ngày muộn hơn: hoá đơn được đọc thêm nhiều ngày, bắt được tín dụng, hoàn tiền và thuế đến muộn; chốt và đóng được muộn hơn.", "lower": "Ngày sớm hơn: hoá đơn chốt sớm hơn; một điều chỉnh muộn của AWS khi đó có thể cần bản sửa (revision mới).", "when": "Đổi khi AWS thường xuất hoá đơn vào ngày khác, hoặc khi kế toán cần số sớm hơn.", "example": "Với mặc định 5, hoá đơn tháng 10 chốt từ ngày 5 tháng 11, khi Cost Explorer không còn đánh dấu tháng 10 là ước tính."}}},
{"key": "cis.spend.aws_bill_accounts", "app": "cis", "area": "spend", "label": "Monthly AWS bills: accounts read", "description": "The ecosystem accounts whose monthly AWS bill the aws_bill_refresh job reads from Cost Explorer: infra (the main infrastructure account), llm_fallback (the LLM fallback account), llm_serving (the account that serves the LLM models) and management (the organization management account). An account whose Cost Explorer reader is not set up yet is listed as not configured by the job and costs nothing. Each configured account read costs about 0.02 USD a run. Default: all four.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["infra", "llm_fallback", "llm_serving", "management"], "default_value": ["infra", "llm_fallback", "llm_serving", "management"], "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which AWS accounts get their monthly bill read and stored.", "raise": "Adding an account: its bill appears on the Monthly bills tab; about 0.02 USD more a run.", "lower": "Removing an account: its stored bills stay, but they are no longer refreshed.", "when": "Add an account once its Cost Explorer reader is set up; remove one that no longer runs anything.", "example": "With the default (all four), the tab shows every account; one whose Cost Explorer reader is not set up yet shows as not configured."}, "vi": {"what": "Những tài khoản AWS nào được đọc và lưu hoá đơn hằng tháng.", "raise": "Thêm một tài khoản: hoá đơn của nó hiện trên tab Monthly bills; tốn thêm khoảng 0.02 USD mỗi lượt.", "lower": "Bỏ một tài khoản: hoá đơn đã lưu vẫn còn nhưng không được cập nhật nữa.", "when": "Thêm tài khoản khi quyền đọc Cost Explorer của nó đã sẵn sàng; bỏ tài khoản không còn chạy gì.", "example": "Với mặc định (cả bốn), tab hiện mọi tài khoản; tài khoản chưa có quyền đọc Cost Explorer hiện là chưa cấu hình."}}},
{"key": "cis.spend.aws_bill_weak_answer_drop_share", "app": "cis", "area": "spend", "label": "Monthly AWS bills: keep the stored bill when usage drops by more than", "description": "The aws_bill_refresh job never replaces a stored non-zero monthly bill with a weaker answer from AWS Cost Explorer: an answer with no groups, a zero total, or gross usage (the Usage record types, so a late credit or refund does not count) lower than the stored usage by more than this share. It keeps the stored bill, writes no revision and lists the month under kept_stored in the job result; only an administrator's correction replaces it. Why: after an account joins another AWS organization, its Cost Explorer can no longer read the months before the move (they come back empty, zero or pro forma).", "value_type": "numeric", "unit": "share of stored usage", "min_value": 0.1, "max_value": 0.9, "allowed_values": null, "default_value": 0.5, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How far a month's usage may fall in a new Cost Explorer answer before the stored bill is kept instead.", "raise": "A higher share: only a deeper fall keeps the stored bill; a real large correction from AWS goes through by itself, but a partly empty answer may too.", "lower": "A lower share: smaller falls already keep the stored bill; a genuine downward correction then needs an administrator's correction run.", "when": "Keep the default around an organization move; lower it if partial answers slip through, raise it if real corrections are held back.", "example": "With the default 0.5, a stored month with 200 USD of usage keeps its figure when a refresh answers 90 USD of usage, and takes 120 USD."}, "vi": {"what": "Mức sử dụng của một tháng được giảm bao nhiêu trong câu trả lời mới của Cost Explorer trước khi hoá đơn đã lưu được giữ lại.", "raise": "Tỉ lệ cao hơn: chỉ khi giảm sâu hơn mới giữ hoá đơn đã lưu; một điều chỉnh lớn thật của AWS tự đi qua, nhưng câu trả lời thiếu một phần cũng có thể đi qua.", "lower": "Tỉ lệ thấp hơn: giảm ít đã giữ hoá đơn đã lưu; một điều chỉnh giảm thật khi đó cần quản trị viên chạy bản sửa.", "when": "Giữ mặc định quanh lúc chuyển tổ chức; hạ xuống nếu câu trả lời thiếu lọt qua, tăng lên nếu điều chỉnh thật bị giữ lại.", "example": "Với mặc định 0.5, một tháng đã lưu 200 USD sử dụng giữ nguyên số khi lượt làm mới trả về 90 USD, và nhận 120 USD."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('502', now(), 'AA-1197: shared.aws_bill_month / shared.aws_bill_line (monthly AWS bill per account, frozen '
                      'once closed) and the cis.spend.aws_bill_* settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
