-- Migration 503: AA-1197 slice 3 (S299) — the seal of a closed month's AWS bill PDF and the fixed plans of the monthly
-- cost statement.
--
-- Why. The tech lead asked (30/11/2026) for a PDF of each AWS account's monthly bill and a statement of the whole
-- system's monthly cost, other providers included. A closed month (CIS 502: frozen by aws_bill_month_guard) is the
-- record finance keeps, so its PDF must be the same document every time it is downloaded. The PDF is rendered on the
-- server from the frozen rows by a deterministic renderer (no current time in the bytes, no compression whose output
-- could change with a library update); the first rendering of a closed bill stores its SHA-256 here, and every later
-- download is compared with it. The PDF bytes are not stored: the CIS task role has no write-once (Object Lock) bucket,
-- and writing to one would need new IAM (follow-up in docs/implementation-notes/AA-1197.md). The statement adds, next
-- to the AWS bills, the providers the system pays outside AWS (computed from the system's own call ledgers) and the
-- fixed monthly plans (subscriptions no ledger records), which this file makes a setting.
--
-- What:
--   1. shared.aws_bill_pdf: bill_id (FK shared.aws_bill_month), renderer (the renderer version, e.g. aws-bill-pdf/1),
--      sha256 (lower-case hex of the PDF bytes), byte_size, account_label and account_id (the account's role label
--      and 12-digit AWS account ID printed on the document, frozen at the first seal so a later rendering never
--      depends on a value resolved at run time; runtime data, never written in the repo), generated_at,
--      generated_by (<staff role>:<admin_users.id>, never an e-mail). PRIMARY KEY (bill_id, renderer): one seal per
--      closed bill and renderer version (a later layout change is a new renderer version with its own seal; the
--      first seal is never replaced). The application seals at the close (administrator) or, as a fallback, at an
--      administrator's first download, and never when the account ID cannot be resolved.
--   2. Trigger shared.aws_bill_pdf_guard (BEFORE INSERT / UPDATE / DELETE): a seal is inserted only for a bill whose
--      status is closed (the bill row is read FOR SHARE); UPDATE and DELETE are refused. Trigger
--      aws_bill_pdf_no_truncate (BEFORE TRUNCATE) reuses shared.aws_bill_no_truncate() (CIS 502). The guards fire for
--      every role (owner and superuser included); only session_replication_role = replica, in a reviewed DRY RUN file,
--      passes them.
--   3. Grants: cis_app SELECT, INSERT (UPDATE, DELETE, TRUNCATE revoked: CIS 245's default privileges would give them).
--   4. One setting in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json; its reader is api/services/cost_statement_settings.py):
--        cis.spend.fixed_plan_costs_usd  json object {plan name: {"usd": USD per month 0..100000, "from": "YYYY-MM",
--          "to": "YYYY-MM" (optional, inclusive)}}, at most 50 plans, default {} (no fixed plan: the statement shows the
--          AWS bills and the ledger rows only); a plan counts only in the months of its window. The registry's generic
--          json check takes any object here (no min / max: the entries are objects), so the shape is checked by
--          api/services/settings_registry.shape_problem (cost_statement_settings.value_problem) before a value is
--          proposed or approved, and the reader skips a bad entry. Area spend, platform scope, impact low, single
--          approval, no evidence, no env override, enforced. Read by the statement only; nothing is charged or capped
--          by it.
--   5. Register 503.
--
-- PII (DM-6.1). None: hashes, sizes, times, an AWS account label and ID (company data, not personal); generated_by is
-- an actor id, never an e-mail. No tenant column (platform
-- cost), so no RLS, like shared.aws_bill_month.
--
-- Retention (DM-7.1). Proposed: kept for good, like the closed bills it seals (one row per closed bill and renderer
-- version, a few rows a month). No deletion job. Row in root data standards Part B section 7 and the table row in root
-- docs/database/schema-ownership.md, in the root PR of this change.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a new table, but with a trigger function, a
-- REVOKE and a settings seed (INSERT into an existing table), which the expand lint does not take. Migration-only PR
-- (MIG-4), then the code PR (the code feature-detects the table: 42P01 = "not sealed", the PDF is still served).
--
-- Behaviour on apply: none. The table is empty, no value row is seeded, nothing on main reads the table or the key.
--
-- Number. Owner main max + 1 (502 is the bill tables). If it differs at merge, renumber: git grep '503_' and "'503'"
-- (this file, tests/integration/test_aa1197_migration_503.py, shared/settings/compiled_defaults.json,
-- docs/implementation-notes/AA-1197.md).
--
-- Locks. CREATE TABLE / FUNCTION / TRIGGER on new objects; one INSERT of one row into shared.setting_definition (its
-- guard allows the file's role, cis_owner). lock_timeout 5s. Idempotent (IF NOT EXISTS, CREATE OR REPLACE, DROP TRIGGER
-- IF EXISTS before CREATE TRIGGER, ON CONFLICT DO NOTHING), one transaction, self-registering.
--
-- Rollback (a new forward migration, after the code PR is reverted; destructive, DRY RUN): DROP TABLE
-- shared.aws_bill_pdf; DROP FUNCTION shared.aws_bill_pdf_guard(); DELETE the key's value rows, then the key.
--
-- X1. One BEGIN … COMMIT block, no role switch. Migration Apply runs cis/ files as cis_owner, the owner of schema
-- shared.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.aws_bill_month') IS NULL OR to_regprocedure('shared.aws_bill_no_truncate()') IS NULL THEN
        RAISE EXCEPTION 'migration 503: shared.aws_bill_month / shared.aws_bill_no_truncate() missing (apply 502 first)';
    END IF;
END $$;

-- ── 1. The seal of a closed bill's PDF ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.aws_bill_pdf (
    bill_id       bigint       NOT NULL,
    renderer      text         NOT NULL,
    sha256        text         NOT NULL,
    byte_size     integer      NOT NULL,
    account_label text         NOT NULL,
    account_id    text         NOT NULL,
    generated_at  timestamptz  NOT NULL DEFAULT now(),
    generated_by  text         NOT NULL,
    CONSTRAINT aws_bill_pdf_pkey PRIMARY KEY (bill_id, renderer),
    CONSTRAINT aws_bill_pdf_bill_fkey FOREIGN KEY (bill_id) REFERENCES shared.aws_bill_month (bill_id),
    CONSTRAINT aws_bill_pdf_renderer_chk CHECK (renderer ~ '^[a-z][a-z0-9-]{0,40}/[0-9]{1,4}$'),
    CONSTRAINT aws_bill_pdf_sha256_chk CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT aws_bill_pdf_size_chk CHECK (byte_size > 0),
    CONSTRAINT aws_bill_pdf_label_chk CHECK (char_length(account_label) BETWEEN 1 AND 100),
    CONSTRAINT aws_bill_pdf_account_id_chk CHECK (account_id ~ '^[0-9]{12}$'),
    CONSTRAINT aws_bill_pdf_by_chk CHECK (char_length(generated_by) BETWEEN 1 AND 64)
);

COMMENT ON TABLE shared.aws_bill_pdf IS
    'AA-1197 (CIS 503): the SHA-256 of the first PDF rendered for a closed shared.aws_bill_month row, per renderer '
    'version. The PDF is re-rendered deterministically from the frozen rows on every download and compared with this '
    'seal; the bytes are not stored. Insert-only (trigger aws_bill_pdf_guard), only for a closed bill. Proposed '
    'retention: kept for good (DM-7.1).';
COMMENT ON COLUMN shared.aws_bill_pdf.renderer IS
    'AA-1197 (503): the renderer version that produced the sealed bytes (api/services/bill_pdf.py RENDERER).';
COMMENT ON COLUMN shared.aws_bill_pdf.account_id IS
    'AA-1197 (503): the AWS account ID printed on the sealed PDF, frozen at the first seal of the bill (runtime data).';
COMMENT ON COLUMN shared.aws_bill_pdf.generated_by IS
    'AA-1197 (503): <staff role>:<admin_users.id> of the administrator whose close or download sealed it. Never an '
    'e-mail.';

-- ── 2. The guard ──────────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION shared.aws_bill_pdf_guard() RETURNS trigger
    LANGUAGE plpgsql AS $fn$
DECLARE
    v_status text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        SELECT status INTO v_status FROM shared.aws_bill_month WHERE bill_id = NEW.bill_id FOR SHARE;
        IF v_status IS DISTINCT FROM 'closed' THEN
            RAISE EXCEPTION 'shared.aws_bill_pdf: only a closed bill is sealed (bill % is %)', NEW.bill_id,
                coalesce(v_status, 'missing') USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'shared.aws_bill_pdf: % of a seal is refused (bill %, %); a new layout is a new renderer version',
        TG_OP, OLD.bill_id, OLD.renderer USING ERRCODE = 'check_violation';
END
$fn$;

COMMENT ON FUNCTION shared.aws_bill_pdf_guard() IS
    'AA-1197 (CIS 503): a PDF seal is inserted only for a closed bill and is never updated or deleted.';

DROP TRIGGER IF EXISTS aws_bill_pdf_guard_trg ON shared.aws_bill_pdf;
CREATE TRIGGER aws_bill_pdf_guard_trg
    BEFORE INSERT OR UPDATE OR DELETE ON shared.aws_bill_pdf
    FOR EACH ROW EXECUTE FUNCTION shared.aws_bill_pdf_guard();
DROP TRIGGER IF EXISTS aws_bill_pdf_no_truncate_trg ON shared.aws_bill_pdf;
CREATE TRIGGER aws_bill_pdf_no_truncate_trg
    BEFORE TRUNCATE ON shared.aws_bill_pdf
    FOR EACH STATEMENT EXECUTE FUNCTION shared.aws_bill_no_truncate();

-- ── 3. Grants ─────────────────────────────────────────────────────────────────────────────────────────────────────
GRANT SELECT, INSERT ON shared.aws_bill_pdf TO cis_app;
REVOKE UPDATE, DELETE, TRUNCATE ON shared.aws_bill_pdf FROM cis_app;

-- ── 4. Settings ───────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.spend.fixed_plan_costs_usd", "app": "cis", "area": "spend", "label": "Cost statement: fixed monthly plans (USD)", "description": "The subscriptions the platform pays a fixed price for every month and that no call ledger records (hosting plans, code hosting, tracker, design or chat seats), by plan name: {\"<plan name>\": {\"usd\": <USD per month>, \"from\": \"YYYY-MM\", \"to\": \"YYYY-MM\"}}, \"to\" optional and inclusive, at most 50 plans, each amount 0..100000, for example {\"Vercel Pro\": {\"usd\": 20, \"from\": \"2026-10\"}}. The monthly cost statement (AI & spend > Spend > Statement, its CSV and PDF) adds each plan as a row with basis \"Fixed plan\" in the months of its window only, next to the AWS bills and the system ledger rows. Never list something already in an AWS bill (AWS Support, Marketplace subscriptions) or in a call ledger (the Anthropic, OpenAI, Jev, DataForSEO and geocoder APIs): it would be counted twice. Read only by the statement (api/services/cost_statement.py); nothing is charged or capped by it.", "value_type": "json", "unit": "USD/month", "min_value": null, "max_value": null, "allowed_values": null, "default_value": {}, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The fixed monthly subscriptions the statement adds to the AWS bills and the providers the system records itself: per plan its USD per month and the months it runs (from, and to when it ended).", "raise": "Adding a plan or a higher price: the statement's fixed plan total and grand total go up by that amount in every month of the plan's window.", "lower": "Ending a plan (set \"to\") or removing it: later months no longer show it; removing it also takes it off past statements, so prefer setting \"to\".", "when": "Update it on the day a subscription starts, changes price or ends, so the statement of that month is complete. A price change is the old plan with \"to\" and a new entry with \"from\". Leave out anything an AWS bill or a call ledger already holds.", "example": "With {\"Vercel Pro\": {\"usd\": 20, \"from\": \"2026-10\"}, \"GitHub Team\": {\"usd\": 8, \"from\": \"2026-01\", \"to\": \"2026-09\"}}, the October statement shows one fixed plan row of 20.00 USD; September's shows only GitHub Team, 8.00 USD."}, "vi": {"what": "Các gói thuê bao giá cố định hằng tháng mà bảng kê cộng thêm vào hoá đơn AWS và các nhà cung cấp mà hệ thống tự ghi nhận: mỗi gói có số USD mỗi tháng và các tháng gói chạy (từ, và đến khi đã kết thúc).", "raise": "Thêm một gói hoặc tăng giá: tổng gói cố định và tổng cộng của bảng kê tăng đúng số đó trong mọi tháng thuộc khoảng của gói.", "lower": "Kết thúc một gói (đặt \"to\") hoặc bỏ gói: các tháng sau không còn hiện gói đó; bỏ gói còn làm gói biến mất khỏi bảng kê các tháng cũ, nên ưu tiên đặt \"to\".", "when": "Cập nhật ngay trong ngày một thuê bao bắt đầu, đổi giá hoặc kết thúc, để bảng kê tháng đó đủ. Đổi giá là gói cũ có \"to\" và một mục mới có \"from\". Không ghi những gì hoá đơn AWS hoặc sổ ghi lượt gọi đã có.", "example": "Với {\"Vercel Pro\": {\"usd\": 20, \"from\": \"2026-10\"}, \"GitHub Team\": {\"usd\": 8, \"from\": \"2026-01\", \"to\": \"2026-09\"}}, bảng kê tháng 10 hiện một dòng gói cố định 20.00 USD; tháng 9 chỉ hiện GitHub Team, 8.00 USD."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('503', now(), 'AA-1197: shared.aws_bill_pdf (the SHA-256 seal of a closed month''s AWS bill PDF, insert-only) '
                      'and the cis.spend.fixed_plan_costs_usd setting of the monthly cost statement')
ON CONFLICT (version) DO NOTHING;

COMMIT;
