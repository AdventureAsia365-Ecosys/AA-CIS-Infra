-- Migration 514: AA-1277 (S301) — a reseller invoice recorded as a month's official AWS bill for one account: the
-- invoice table with its maker-checker states, the bill's link to it, and the guards that freeze both once the month
-- is closed.
--
-- Why. After the organization move of 02/12/2026 the infrastructure account's Cost Explorer can no longer read
-- November: the stored November bill (CIS 502) is the pre-move estimate and can never become final, so the month
-- cannot close (ops calendar OC-100). The reseller's invoice is the real figure. An administrator records it (number,
-- date, amount USD, the PDF) for one account and month; a second person approves it (or the same one while two-person
-- approval is off, recorded); the month then shows the invoice figure with status final and the Cost Explorer
-- estimate next to it; closing the month freezes it. The monthly cost statement uses it.
--
-- What:
--   1. shared.aws_bill_invoice: invoice_id (identity), account_key, month (first day, as CIS 502), invoice_number,
--      invoice_date (not before the month), amount_usd numeric(14,2) 0..1000000, currency 'USD' only, pdf (bytea, the
--      invoice file: starts with %PDF-, at most 5 MiB), pdf_sha256 (CHECK: equals encode(sha256(pdf), 'hex')),
--      pdf_filename, note, estimate_usd (the bill's Cost Explorer unblended_total when it was approved; NULL with no
--      stored bill), status proposed | approved | rejected | withdrawn | superseded, proposed_by / proposed_at,
--      decided_by / decided_at / decision_note / self_approved, superseded_at. One open proposal per account and month
--      (partial unique index).
--   2. shared.aws_bill_month: source allows 'invoice' (CIS 502 allowed 'ce' only) and a new column invoice_id (FK to
--      1); CHECK source = 'invoice' exactly when invoice_id is set. The bill keeps its Cost Explorer totals and lines
--      (the estimate); the official figure of an invoice-backed month is the invoice amount.
--   3. Trigger shared.aws_bill_invoice_guard (BEFORE INSERT / UPDATE / DELETE): insert only as proposed (no decision
--      fields); the invoice fields (account, month, number, date, amount, currency, PDF, file name, note, proposer)
--      never change; estimate_usd only at the approval; moves: proposed -> approved | rejected | withdrawn (decided_by
--      and decided_at set; a rejection carries a note), approved -> superseded (superseded_at set), nothing else;
--      nothing moves out of approved while a closed bill links the invoice; DELETE refused. TRUNCATE refused through
--      CIS 502's shared.aws_bill_no_truncate().
--      Trigger shared.aws_bill_month_invoice_guard (BEFORE INSERT / UPDATE OF invoice_id on shared.aws_bill_month): a
--      bill links only an approved invoice of the same account and month; an invoice-backed bill never loses its
--      invoice (invoice_id is never cleared). CIS 502's aws_bill_month_guard still freezes a closed bill, invoice_id
--      included.
--      The guards fire for every role (owner and superuser included); only session_replication_role = replica, in a
--      reviewed DRY RUN file, passes them.
--   4. Grants: cis_app SELECT, INSERT, UPDATE on shared.aws_bill_invoice (DELETE, TRUNCATE revoked: CIS 245's default
--      privileges would give them). shared.aws_bill_month keeps CIS 502's grants (table-level UPDATE covers the new
--      column).
--   5. Register 514.
--
-- PII (DM-6.1). The invoice PDF is a vendor document to the company: it may name the company's billing contact
-- (business contact data, no customer or traveller data). proposed_by / decided_by are actor ids
-- (admin:<admin_users.id>), never an e-mail. Read only through spend.read routes. No tenant column (platform cost), so
-- no RLS (X2 rule a does not apply), like shared.aws_bill_month.
--
-- Retention (DM-7.1). Proposed: kept for good, like the closed bills (a few invoices a month, about 100 KB each). No
-- deletion job. Row in root data standards Part B section 7 and the table row in root
-- docs/database/schema-ownership.md, in the root PR of this change.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a new table, but with trigger functions, an
-- ALTER of an existing table's CHECK and a REVOKE, which the expand lint does not take. Migration-only PR (MIG-4),
-- then the code PR.
--
-- Behaviour on apply: none. The table is empty; every existing bill keeps source 'ce' and invoice_id NULL (the new
-- CHECK holds for them); nothing on main reads the new table or column.
--
-- Number. Owner main max + 1 (513 on 02/12/2026, S301 lane l1277). If it differs at merge, renumber: git grep '514_'
-- and "'514'" (this file, tests/integration/test_aa1277_migration_514.py, docs/implementation-notes/AA-1277.md).
--
-- Locks. CREATE TABLE / FUNCTION / TRIGGER on new objects; ALTER TABLE shared.aws_bill_month (ADD COLUMN without a
-- default, DROP / ADD CONSTRAINT: ACCESS EXCLUSIVE for a moment; a few dozen rows, the CHECK scan is instant).
-- lock_timeout 5s. Idempotent (IF NOT EXISTS, CREATE OR REPLACE, DROP ... IF EXISTS before CREATE / ADD), one
-- transaction, self-registering.
--
-- Rollback (a new forward migration, after the code PR is reverted; destructive, DRY RUN): DROP TRIGGER
-- aws_bill_month_invoice_trg; ALTER TABLE shared.aws_bill_month DROP CONSTRAINT aws_bill_month_invoice_chk, DROP
-- COLUMN invoice_id, restore aws_bill_month_source_chk to ('ce') (only after every 'invoice' row is gone); DROP TABLE
-- shared.aws_bill_invoice; DROP FUNCTION shared.aws_bill_invoice_guard(), shared.aws_bill_month_invoice_guard().
--
-- X1. One BEGIN … COMMIT block, no role switch. Migration Apply runs cis/ files as cis_owner, the owner of schema
-- shared and of shared.aws_bill_month.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.aws_bill_month') IS NULL OR to_regprocedure('shared.aws_bill_no_truncate()') IS NULL THEN
        RAISE EXCEPTION 'migration 514: shared.aws_bill_month / shared.aws_bill_no_truncate() missing (apply 502 first)';
    END IF;
END $$;

-- ── 1. The invoice ────────────────────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.aws_bill_invoice (
    invoice_id      bigint          GENERATED ALWAYS AS IDENTITY,
    account_key     text            NOT NULL,
    month           date            NOT NULL,
    invoice_number  text            NOT NULL,
    invoice_date    date            NOT NULL,
    amount_usd      numeric(14,2)   NOT NULL,
    currency        text            NOT NULL DEFAULT 'USD',
    pdf             bytea           NOT NULL,
    pdf_sha256      text            NOT NULL,
    pdf_filename    text            NOT NULL,
    note            text,
    estimate_usd    numeric(20,10),
    status          text            NOT NULL DEFAULT 'proposed',
    proposed_by     text            NOT NULL,
    proposed_at     timestamptz     NOT NULL DEFAULT now(),
    decided_by      text,
    decided_at      timestamptz,
    decision_note   text,
    self_approved   boolean         NOT NULL DEFAULT false,
    superseded_at   timestamptz,
    CONSTRAINT aws_bill_invoice_pkey PRIMARY KEY (invoice_id),
    CONSTRAINT aws_bill_invoice_account_chk CHECK (account_key ~ '^[a-z][a-z0-9_]{0,31}$'),
    CONSTRAINT aws_bill_invoice_month_chk CHECK (month = date_trunc('month', month)::date
        AND month >= DATE '2020-01-01'),
    CONSTRAINT aws_bill_invoice_number_chk CHECK (char_length(invoice_number) BETWEEN 1 AND 64
        AND invoice_number !~ '[[:cntrl:]]' AND invoice_number = btrim(invoice_number)),
    CONSTRAINT aws_bill_invoice_date_chk CHECK (invoice_date >= month),
    CONSTRAINT aws_bill_invoice_amount_chk CHECK (amount_usd >= 0 AND amount_usd <= 1000000),
    CONSTRAINT aws_bill_invoice_currency_chk CHECK (currency = 'USD'),
    CONSTRAINT aws_bill_invoice_pdf_chk CHECK (octet_length(pdf) BETWEEN 5 AND 5242880
        AND substring(pdf FROM 1 FOR 5) = '\x255044462d'::bytea),
    CONSTRAINT aws_bill_invoice_sha_chk CHECK (pdf_sha256 = encode(sha256(pdf), 'hex')),
    CONSTRAINT aws_bill_invoice_filename_chk CHECK (char_length(pdf_filename) BETWEEN 1 AND 200
        AND pdf_filename !~ '[[:cntrl:]/\\]'),
    CONSTRAINT aws_bill_invoice_note_chk CHECK (note IS NULL OR char_length(note) BETWEEN 1 AND 500),
    CONSTRAINT aws_bill_invoice_status_chk CHECK (status IN ('proposed', 'approved', 'rejected', 'withdrawn',
                                                            'superseded')),
    CONSTRAINT aws_bill_invoice_actor_chk CHECK (char_length(proposed_by) BETWEEN 1 AND 64
        AND (decided_by IS NULL OR char_length(decided_by) BETWEEN 1 AND 64)),
    CONSTRAINT aws_bill_invoice_decided_chk CHECK ((status = 'proposed') = (decided_at IS NULL)
        AND (decided_at IS NULL) = (decided_by IS NULL)),
    CONSTRAINT aws_bill_invoice_reject_note_chk CHECK (status <> 'rejected' OR decision_note IS NOT NULL),
    CONSTRAINT aws_bill_invoice_decision_note_chk CHECK (decision_note IS NULL
        OR char_length(decision_note) BETWEEN 1 AND 1000),
    CONSTRAINT aws_bill_invoice_self_chk CHECK (NOT self_approved OR status IN ('approved', 'superseded')),
    CONSTRAINT aws_bill_invoice_superseded_chk CHECK ((status = 'superseded') = (superseded_at IS NOT NULL))
);

CREATE UNIQUE INDEX IF NOT EXISTS aws_bill_invoice_one_open_idx ON shared.aws_bill_invoice (account_key, month)
    WHERE status = 'proposed';
CREATE INDEX IF NOT EXISTS aws_bill_invoice_month_idx ON shared.aws_bill_invoice (account_key, month, invoice_id DESC);

COMMENT ON TABLE shared.aws_bill_invoice IS
    'AA-1277 (CIS 514): a reseller invoice recorded as the official AWS bill of one account and month (the PDF in pdf, '
    'its SHA-256 proven by a CHECK). proposed -> approved (maker-checker: a second person, or the proposer while '
    'cis.settings.two_person_approval is off, self_approved) | rejected | withdrawn; approved -> superseded by a newer '
    'approved invoice of an open bill. An approved invoice is linked by shared.aws_bill_month.invoice_id; trigger '
    'aws_bill_invoice_guard keeps the invoice fields unchanged and freezes it once a closed bill links it. Proposed '
    'retention: kept for good (DM-7.1).';
COMMENT ON COLUMN shared.aws_bill_invoice.estimate_usd IS
    'AA-1277 (514): the bill''s Cost Explorer unblended_total when the invoice was approved (NULL: no stored bill). '
    'amount_usd minus this is the difference the approver saw.';
COMMENT ON COLUMN shared.aws_bill_invoice.proposed_by IS
    'AA-1277 (514): admin:<admin_users.id> of the administrator who recorded the invoice. Never an e-mail.';
COMMENT ON COLUMN shared.aws_bill_invoice.self_approved IS
    'AA-1277 (514): true when the proposer approved it (allowed only while two-person approval is off).';

-- ── 2. The bill's link ────────────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE shared.aws_bill_month ADD COLUMN IF NOT EXISTS invoice_id bigint;
ALTER TABLE shared.aws_bill_month DROP CONSTRAINT IF EXISTS aws_bill_month_invoice_fkey;
ALTER TABLE shared.aws_bill_month ADD CONSTRAINT aws_bill_month_invoice_fkey FOREIGN KEY (invoice_id)
    REFERENCES shared.aws_bill_invoice (invoice_id);
ALTER TABLE shared.aws_bill_month DROP CONSTRAINT IF EXISTS aws_bill_month_source_chk;
ALTER TABLE shared.aws_bill_month ADD CONSTRAINT aws_bill_month_source_chk CHECK (source IN ('ce', 'invoice'));
ALTER TABLE shared.aws_bill_month DROP CONSTRAINT IF EXISTS aws_bill_month_invoice_chk;
ALTER TABLE shared.aws_bill_month ADD CONSTRAINT aws_bill_month_invoice_chk
    CHECK ((source = 'invoice') = (invoice_id IS NOT NULL));
CREATE INDEX IF NOT EXISTS aws_bill_month_invoice_idx ON shared.aws_bill_month (invoice_id)
    WHERE invoice_id IS NOT NULL;

COMMENT ON COLUMN shared.aws_bill_month.invoice_id IS
    'AA-1277 (514): the approved reseller invoice (shared.aws_bill_invoice) that is this month''s official figure; '
    'NULL: the Cost Explorer figure is the bill. Set together with source = ''invoice'' and never cleared.';
COMMENT ON COLUMN shared.aws_bill_month.source IS
    'AA-1197 (502) / AA-1277 (514): ce = the Cost Explorer figure is the bill; invoice = the linked invoice amount is '
    'the official figure (the totals and lines stay the Cost Explorer estimate).';

-- ── 3. The guards ─────────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION shared.aws_bill_invoice_guard() RETURNS trigger
    LANGUAGE plpgsql AS $fn$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'proposed' OR NEW.decided_by IS NOT NULL OR NEW.decided_at IS NOT NULL
           OR NEW.decision_note IS NOT NULL OR NEW.self_approved OR NEW.superseded_at IS NOT NULL
           OR NEW.estimate_usd IS NOT NULL THEN
            RAISE EXCEPTION 'shared.aws_bill_invoice: an invoice is inserted only as an open proposal'
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'shared.aws_bill_invoice: DELETE is refused (invoice %); withdraw or reject it instead',
            OLD.invoice_id USING ERRCODE = 'check_violation';
    END IF;
    IF (NEW.invoice_id, NEW.account_key, NEW.month, NEW.invoice_number, NEW.invoice_date, NEW.amount_usd,
        NEW.currency, NEW.pdf_sha256, NEW.pdf_filename, NEW.note, NEW.proposed_by, NEW.proposed_at)
       IS DISTINCT FROM
       (OLD.invoice_id, OLD.account_key, OLD.month, OLD.invoice_number, OLD.invoice_date, OLD.amount_usd,
        OLD.currency, OLD.pdf_sha256, OLD.pdf_filename, OLD.note, OLD.proposed_by, OLD.proposed_at)
       OR NEW.pdf IS DISTINCT FROM OLD.pdf THEN
        RAISE EXCEPTION 'shared.aws_bill_invoice: the invoice fields never change (invoice %); record a new invoice',
            OLD.invoice_id USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status = 'proposed' AND NEW.status IN ('approved', 'rejected', 'withdrawn') THEN
        IF NEW.status <> 'approved' AND NEW.estimate_usd IS DISTINCT FROM OLD.estimate_usd THEN
            RAISE EXCEPTION 'shared.aws_bill_invoice: estimate_usd is set only by an approval'
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'approved' AND NEW.status = 'superseded' THEN
        IF EXISTS (SELECT 1 FROM shared.aws_bill_month WHERE invoice_id = OLD.invoice_id AND status = 'closed') THEN
            RAISE EXCEPTION 'shared.aws_bill_invoice: invoice % is the figure of a closed month and never changes',
                OLD.invoice_id USING ERRCODE = 'check_violation';
        END IF;
        IF (NEW.decided_by, NEW.decided_at, NEW.decision_note, NEW.self_approved, NEW.estimate_usd)
           IS DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_note, OLD.self_approved, OLD.estimate_usd) THEN
            RAISE EXCEPTION 'shared.aws_bill_invoice: a superseded invoice keeps its approval'
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'shared.aws_bill_invoice: % -> % is not allowed (invoice %)', OLD.status, NEW.status,
        OLD.invoice_id USING ERRCODE = 'check_violation';
END
$fn$;

COMMENT ON FUNCTION shared.aws_bill_invoice_guard() IS
    'AA-1277 (CIS 514): insert only as proposed; invoice fields never change; proposed -> approved | rejected | '
    'withdrawn, approved -> superseded (not while a closed bill links it); no DELETE.';

CREATE OR REPLACE FUNCTION shared.aws_bill_month_invoice_guard() RETURNS trigger
    LANGUAGE plpgsql AS $fn$
DECLARE
    v_inv record;
BEGIN
    IF TG_OP = 'UPDATE' AND OLD.invoice_id IS NOT NULL AND NEW.invoice_id IS NULL THEN
        RAISE EXCEPTION 'shared.aws_bill_month: an invoice-backed bill keeps its invoice (%, %); record a newer one',
            OLD.account_key, OLD.month USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.invoice_id IS NULL OR (TG_OP = 'UPDATE' AND NEW.invoice_id IS NOT DISTINCT FROM OLD.invoice_id) THEN
        RETURN NEW;
    END IF;
    SELECT account_key, month, status INTO v_inv FROM shared.aws_bill_invoice WHERE invoice_id = NEW.invoice_id
       FOR SHARE;
    IF NOT FOUND OR v_inv.status <> 'approved' OR v_inv.account_key <> NEW.account_key OR v_inv.month <> NEW.month THEN
        RAISE EXCEPTION 'shared.aws_bill_month: a bill links only an approved invoice of its own account and month '
            '(%, %, invoice %)', NEW.account_key, NEW.month, NEW.invoice_id USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$fn$;

COMMENT ON FUNCTION shared.aws_bill_month_invoice_guard() IS
    'AA-1277 (CIS 514): shared.aws_bill_month.invoice_id names an approved invoice of the same account and month and '
    'is never cleared.';

DROP TRIGGER IF EXISTS aws_bill_invoice_guard_trg ON shared.aws_bill_invoice;
CREATE TRIGGER aws_bill_invoice_guard_trg
    BEFORE INSERT OR UPDATE OR DELETE ON shared.aws_bill_invoice
    FOR EACH ROW EXECUTE FUNCTION shared.aws_bill_invoice_guard();
DROP TRIGGER IF EXISTS aws_bill_invoice_no_truncate_trg ON shared.aws_bill_invoice;
CREATE TRIGGER aws_bill_invoice_no_truncate_trg
    BEFORE TRUNCATE ON shared.aws_bill_invoice
    FOR EACH STATEMENT EXECUTE FUNCTION shared.aws_bill_no_truncate();
DROP TRIGGER IF EXISTS aws_bill_month_invoice_trg ON shared.aws_bill_month;
CREATE TRIGGER aws_bill_month_invoice_trg
    BEFORE INSERT OR UPDATE OF invoice_id ON shared.aws_bill_month
    FOR EACH ROW EXECUTE FUNCTION shared.aws_bill_month_invoice_guard();

-- ── 4. Grants ─────────────────────────────────────────────────────────────────────────────────────────────────────
GRANT SELECT, INSERT, UPDATE ON shared.aws_bill_invoice TO cis_app;
REVOKE DELETE, TRUNCATE ON shared.aws_bill_invoice FROM cis_app;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('514', now(), 'AA-1277: shared.aws_bill_invoice (a reseller invoice as a month''s official AWS bill, '
                      'maker-checker, frozen with its closed month) and shared.aws_bill_month.invoice_id / source invoice')
ON CONFLICT (version) DO NOTHING;

COMMIT;
