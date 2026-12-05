-- Migration bk-086: AA-1362 (S305; Jira PR-33 pipeline steps 6 and 8, gap analysis §2.3 slice 6) — the supplier
-- payment schedule and the payout gate: one set of supplier payment terms (the contract's), deposit / balance supplier
-- bills, and the maker-checker early payout that lets AA pay a supplier before the agency has paid.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/086_supplier_payout_gate.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: two overlapping sets of supplier payment terms exist. bk-060 stores structured terms per supplier contract
-- (booking.supplier_contract_terms: deposit_pct, deposit_due_days after the supplier confirms, balance_due_days_before
-- the service or credit_days_after it); bk-067 added a second set on the supplier profile (booking.suppliers
-- .payment_terms, jsonb {basis, deposit_percent, due_days, method, note}). The per-booking agency invoices (bk-084)
-- already read the contract terms (business owner decision D4c: the deposit deadline follows the DMC). The contract
-- terms are the one source of truth from now: this file copies the profile terms into the contracts that state none,
-- and the code PR stops taking new profile terms. Supplier payouts also never checked that the agency had paid; a
-- supplier bill now says which part it bills (deposit, balance or the whole amount) so the payout can wait for the
-- matching agency payment, and an early payout (the business owner may pay a DMC early on purpose) is asked by one
-- admin and approved by another, audited.
--
-- What:
--   1. booking.supplier_bills.bill_kind: 'deposit' | 'balance' | 'full' (default 'full': every bill until now billed
--      what the supplier asked, the payout gate reads it as the whole amount). Changes only while the bill is
--      received, like the other facts (supplier_bills_kind_guard).
--   2. booking.supplier_bills.early_payout_*: the request (requested_by, requested_at, reason 1-500) and its approval
--      (approved_by, approved_at, owner_self). CHECKs: the request columns all or none, the approval columns all or
--      none and only after a request, maker-checker (the approver is not the requester unless owner_self), owner_self
--      = approved by the requester. supplier_bills_kind_guard: an approved early payout is fixed (never withdrawn or
--      changed), a request is made or withdrawn only while the bill is open (received or approved). The business owner
--      marker of owner_self is checked by the shared booking.owner_self_approval_guard (bk-064), final.
--      What an early payout covers is fixed from the request on: while a request exists (pending or approved) the
--      bill's kind, amount, currency, supplier, case and departure never change (supplier_bills_kind_guard) and its
--      lines are never added or deleted (supplier_bill_items_early_payout_guard). Withdraw a pending request first;
--      an approved one stays (cancel the bill and enter a new one). So the second admin approves exactly the bill
--      that is then paid.
--   3. Role booking: UPDATE on the new columns (the table grants are column grants since bk-030).
--   4. The profile terms of each supplier are copied into its DRAFT contracts that set no payment term
--      (no supplier_contract_terms row, or one with deposit, balance and credit all NULL). Mapping (basis code ->
--      contract fields; due_days = the profile's days):
--        prepayment        -> balance_due_days_before = due_days (0 when unset)
--        deposit_balance   -> deposit_pct = deposit_percent, deposit_due_days = 0 (due when the supplier confirms:
--                             the profile kept one day count, which its form defines as days before the service),
--                             balance_due_days_before = due_days (when set)
--        on_arrival        -> balance_due_days_before = 0
--        after_service     -> credit_days_after = due_days (when set)
--        monthly_statement -> credit_days_after = due_days (when set)
--      Any other basis code (an administrator may add some) and a mapping with no field are not copied; the
--      post-check lists them in a NOTICE. Method and note have no contract field: they stay on the profile (read
--      only from the code PR) next to the contract's free-text payment wording. A PUBLISHED contract's terms are
--      fixed (bk-060 supplier_contract_terms_guard) and stay untouched (tech lead, S305: no migration steps past the
--      second-person approval): the post-check lists each published contract that states no payment term while its
--      supplier profile has terms, for staff to set through a new contract version and its approval. Every copied
--      draft contract gets one audit row (actor system,
--      migration:bk-086, before = null, after = the copied fields and the profile terms they came from).
--      The profile column is kept (no drop: a later destructive file once the code no longer reads it).
--
-- Class: contract (root ADR 0017 d3: ADD COLUMNs + CHECKs and triggers on booking.supplier_bills and
-- booking.supplier_bill_items, a data copy into
-- booking.supplier_contract_terms, grants). Migration-only PR first (MIG-4); the code PR raises readiness to bk-086.
-- Until then the running code never writes the new columns (bill_kind stays 'full' through its default, no early
-- payout) and does not read the copied terms differently from terms staff could already set: the per-booking agency
-- invoices (bk-084) start using the copied deposit and balance terms for the invoices they issue after the apply.
-- DM-6.1: early_payout_reason is free text (pii:free_text); no other personal data. DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.supplier_bills (nullable ADD COLUMNs and one with a constant default:
-- no rewrite; the CHECKs validate a few rows), SHARE ROW EXCLUSIVE briefly on booking.supplier_bill_items (CREATE
-- TRIGGER); row locks only on booking.supplier_contract_terms (draft contracts, a few rows).
-- lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- CREATE OR REPLACE, DROP TRIGGER IF EXISTS + CREATE; the copy only touches contracts with no payment term, so a replay
-- copies nothing again and writes no second audit row.
-- Number: owner main max + 1 (S305 coordinator: this lane bk-086). If it moves, renumber: file name, this header, the
-- guard, the post-check, the registration, the tests that name it and CONTEXT.md (git grep '086_' and 'bk-086').
-- Undo (a later bk- file, after the code is reverted): DROP TRIGGER supplier_bills_kind_guard,
-- supplier_bills_early_payout_owner_self and supplier_bill_items_early_payout_guard, DROP FUNCTION
-- booking.supplier_bills_kind_guard() and booking.supplier_bill_items_early_payout_guard(), DROP CONSTRAINT
-- supplier_bills_kind_chk / supplier_bills_early_payout_chk / supplier_bills_early_payout_maker_checker_chk, DROP
-- COLUMN bill_kind and the early_payout_* columns. The copied contract terms stay (staff may have relied on them);
-- the audit rows (actor_ref migration:bk-086) name every contract that got them.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-086: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_bills') IS NULL OR to_regclass('booking.supplier_contract_terms') IS NULL
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute
                       WHERE attrelid = 'booking.suppliers'::regclass AND attname = 'payment_terms'
                         AND NOT attisdropped) THEN
        RAISE EXCEPTION 'bk-086: needs bk-030 (supplier bills), bk-060 (contract terms) and bk-067 (profile terms)';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-086' AND description NOT LIKE 'AA-1362:%') THEN
        RAISE EXCEPTION 'bk-086: the key bk-086 is already held by another migration (not AA-1362): renumber one';
    END IF;
END $$;

-- ── 1. Which part of the supplier's money a bill asks for ────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS bill_kind text NOT NULL DEFAULT 'full';

ALTER TABLE booking.supplier_bills DROP CONSTRAINT IF EXISTS supplier_bills_kind_chk;
ALTER TABLE booking.supplier_bills ADD CONSTRAINT supplier_bills_kind_chk
    CHECK (bill_kind IN ('deposit', 'balance', 'full'));

COMMENT ON COLUMN booking.supplier_bills.bill_kind IS
    'bk-086 (AA-1362): which part of the supplier''s money the bill asks for: deposit (the contract deposit), balance '
    '(the rest) or full (the whole amount, every bill before bk-086). A deposit payout waits for the agency deposit, '
    'a balance or full payout for the agency balance (the payout gate), unless an early payout is approved.';

-- ── 2. The early payout: asked by one admin, approved by another ─────────────────────────────────────────────────

ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS early_payout_requested_by text;
ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS early_payout_requested_at timestamptz;
ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS early_payout_reason text;
ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS early_payout_approved_by text;
ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS early_payout_approved_at timestamptz;
ALTER TABLE booking.supplier_bills ADD COLUMN IF NOT EXISTS early_payout_owner_self boolean NOT NULL DEFAULT false;

ALTER TABLE booking.supplier_bills DROP CONSTRAINT IF EXISTS supplier_bills_early_payout_chk;
ALTER TABLE booking.supplier_bills ADD CONSTRAINT supplier_bills_early_payout_chk CHECK (
    num_nonnulls(early_payout_requested_by, early_payout_requested_at, early_payout_reason) IN (0, 3)
    AND num_nonnulls(early_payout_approved_by, early_payout_approved_at) IN (0, 2)
    AND (early_payout_approved_by IS NULL OR early_payout_requested_by IS NOT NULL)
    AND (early_payout_reason IS NULL OR length(btrim(early_payout_reason)) BETWEEN 1 AND 500)
    AND (early_payout_requested_by IS NULL OR length(btrim(early_payout_requested_by)) BETWEEN 1 AND 128)
    AND (early_payout_approved_by IS NULL OR length(btrim(early_payout_approved_by)) BETWEEN 1 AND 128));

ALTER TABLE booking.supplier_bills DROP CONSTRAINT IF EXISTS supplier_bills_early_payout_maker_checker_chk;
ALTER TABLE booking.supplier_bills ADD CONSTRAINT supplier_bills_early_payout_maker_checker_chk CHECK (
    early_payout_owner_self = (early_payout_approved_by IS NOT NULL
                               AND early_payout_approved_by = early_payout_requested_by)
    AND (early_payout_approved_by IS NULL OR early_payout_approved_by <> early_payout_requested_by
         OR early_payout_owner_self));

COMMENT ON COLUMN booking.supplier_bills.early_payout_requested_by IS
    'bk-086 (AA-1362): the admin who asked to pay this bill before the matching agency payment (payout gate).';
COMMENT ON COLUMN booking.supplier_bills.early_payout_reason IS
    'pii:free_text; bk-086 (AA-1362): why the supplier is paid before the agency (1-500 characters).';
COMMENT ON COLUMN booking.supplier_bills.early_payout_approved_by IS
    'bk-086 (AA-1362): another admin who approved the early payout (maker-checker); fixed once set.';
COMMENT ON COLUMN booking.supplier_bills.early_payout_owner_self IS
    'bk-086 (AA-1362): the business owner approved her own early payout request (bk-064 marker, flagged, final).';

CREATE OR REPLACE FUNCTION booking.supplier_bills_kind_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.early_payout_requested_by IS NOT NULL OR NEW.early_payout_approved_by IS NOT NULL THEN
            RAISE EXCEPTION 'a supplier bill starts without an early payout request' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.bill_kind IS DISTINCT FROM OLD.bill_kind AND (OLD.status <> 'received' OR NEW.status <> 'received') THEN
        RAISE EXCEPTION 'supplier bill %: its kind changes only while it is received', OLD.code
            USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.early_payout_requested_by IS NOT NULL
       AND (NEW.bill_kind, NEW.amount, NEW.currency, NEW.supplier_id, NEW.trip_case_id, NEW.departure_id)
           IS DISTINCT FROM
           (OLD.bill_kind, OLD.amount, OLD.currency, OLD.supplier_id, OLD.trip_case_id, OLD.departure_id) THEN
        RAISE EXCEPTION 'supplier bill %: its kind, amount, currency and scope are fixed once an early payout is asked '
            '(withdraw a pending request first)', OLD.code USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.early_payout_approved_by IS NOT NULL
       AND (NEW.early_payout_requested_by, NEW.early_payout_requested_at, NEW.early_payout_reason,
            NEW.early_payout_approved_by, NEW.early_payout_approved_at, NEW.early_payout_owner_self)
           IS DISTINCT FROM
           (OLD.early_payout_requested_by, OLD.early_payout_requested_at, OLD.early_payout_reason,
            OLD.early_payout_approved_by, OLD.early_payout_approved_at, OLD.early_payout_owner_self) THEN
        RAISE EXCEPTION 'supplier bill %: an approved early payout is fixed', OLD.code
            USING ERRCODE = 'check_violation';
    END IF;
    IF (NEW.early_payout_requested_by, NEW.early_payout_requested_at, NEW.early_payout_reason,
        NEW.early_payout_approved_by)
       IS DISTINCT FROM
       (OLD.early_payout_requested_by, OLD.early_payout_requested_at, OLD.early_payout_reason,
        OLD.early_payout_approved_by)
       AND OLD.status NOT IN ('received', 'approved') THEN
        RAISE EXCEPTION 'supplier bill % is %: an early payout is asked or approved on an open bill only', OLD.code,
            OLD.status USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.supplier_bills_kind_guard() IS
    'bk-086 (AA-1362): a bill starts with no early payout request; its kind changes only while received; once an '
    'early payout is asked its kind, amount, currency and scope are fixed; an approved early payout is fixed; a '
    'request is made, withdrawn or approved only on an open (received / approved) bill.';

GRANT EXECUTE ON FUNCTION booking.supplier_bills_kind_guard() TO booking;

DROP TRIGGER IF EXISTS supplier_bills_kind_guard ON booking.supplier_bills;
CREATE TRIGGER supplier_bills_kind_guard
    BEFORE INSERT OR UPDATE ON booking.supplier_bills
    FOR EACH ROW EXECUTE FUNCTION booking.supplier_bills_kind_guard();

DROP TRIGGER IF EXISTS supplier_bills_early_payout_owner_self ON booking.supplier_bills;
CREATE TRIGGER supplier_bills_early_payout_owner_self
    BEFORE INSERT OR UPDATE ON booking.supplier_bills
    FOR EACH ROW EXECUTE FUNCTION
        booking.owner_self_approval_guard('early_payout_approved_by', 'early_payout_owner_self', 'final');

-- The lines of a bill with an early payout request are fixed (the lines name the agency bookings the gate checks).
-- Locks the bill row first, like supplier_bill_items_guard: a line change racing a request waits and then sees it.
CREATE OR REPLACE FUNCTION booking.supplier_bill_items_early_payout_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_code  text;
    v_asked text;
BEGIN
    SELECT b.code, b.early_payout_requested_by INTO v_code, v_asked
      FROM booking.supplier_bills b
     WHERE b.id = CASE WHEN TG_OP = 'DELETE' THEN OLD.bill_id ELSE NEW.bill_id END FOR UPDATE;
    IF v_asked IS NOT NULL THEN
        RAISE EXCEPTION 'supplier bill %: its lines are fixed once an early payout is asked (withdraw a pending '
            'request first)', v_code USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.supplier_bill_items_early_payout_guard() IS
    'bk-086 (AA-1362): a supplier bill line is never added, changed or deleted while its bill has an early payout '
    'request (pending or approved): the second admin approves the bill as it stands.';

GRANT EXECUTE ON FUNCTION booking.supplier_bill_items_early_payout_guard() TO booking;

DROP TRIGGER IF EXISTS supplier_bill_items_early_payout_guard ON booking.supplier_bill_items;
CREATE TRIGGER supplier_bill_items_early_payout_guard
    BEFORE INSERT OR UPDATE OR DELETE ON booking.supplier_bill_items
    FOR EACH ROW EXECUTE FUNCTION booking.supplier_bill_items_early_payout_guard();

-- ── 3. Role booking writes the new columns ───────────────────────────────────────────────────────────────────────

GRANT UPDATE (bill_kind, early_payout_requested_by, early_payout_requested_at, early_payout_reason,
              early_payout_approved_by, early_payout_approved_at, early_payout_owner_self)
    ON booking.supplier_bills TO booking;

-- ── 4. One set of supplier payment terms: the profile terms move into the contracts that state none ──────────────

WITH profile AS (
    SELECT s.id AS supplier_id, s.payment_terms AS terms, s.payment_terms ->> 'basis' AS basis,
           CASE WHEN jsonb_typeof(s.payment_terms -> 'deposit_percent') IN ('number', 'string')
                     AND (s.payment_terms ->> 'deposit_percent') ~ '^[0-9]{1,3}(\.[0-9]+)?$'
                THEN round((s.payment_terms ->> 'deposit_percent')::numeric, 2) END AS deposit_percent,
           CASE WHEN jsonb_typeof(s.payment_terms -> 'due_days') = 'number'
                     AND (s.payment_terms ->> 'due_days') ~ '^[0-9]{1,3}$'
                     AND (s.payment_terms ->> 'due_days')::int <= 365
                THEN (s.payment_terms ->> 'due_days')::int END AS due_days
      FROM booking.suppliers s
     WHERE s.payment_terms IS NOT NULL AND jsonb_typeof(s.payment_terms) = 'object'
), mapped AS (
    SELECT p.supplier_id, p.terms,
           CASE WHEN p.basis = 'deposit_balance' AND p.deposit_percent > 0 AND p.deposit_percent <= 100
                THEN p.deposit_percent END AS deposit_pct,
           CASE WHEN p.basis = 'deposit_balance' AND p.deposit_percent > 0 AND p.deposit_percent <= 100
                THEN 0 END AS deposit_due_days,
           CASE p.basis WHEN 'prepayment' THEN coalesce(p.due_days, 0)
                        WHEN 'deposit_balance' THEN p.due_days
                        WHEN 'on_arrival' THEN 0 END AS balance_due_days_before,
           CASE WHEN p.basis IN ('after_service', 'monthly_statement') THEN p.due_days END AS credit_days_after
      FROM profile p
), copied AS (
    SELECT c.id AS contract_id, c.title, m.terms, m.deposit_pct::numeric(5,2) AS deposit_pct,
           m.deposit_due_days::smallint AS deposit_due_days,
           m.balance_due_days_before::smallint AS balance_due_days_before,
           m.credit_days_after::smallint AS credit_days_after, t.supplier_contract_id IS NOT NULL AS has_row
      FROM mapped m
      JOIN booking.supplier_contracts c ON c.supplier_id = m.supplier_id AND c.status = 'draft'
      LEFT JOIN booking.supplier_contract_terms t ON t.supplier_contract_id = c.id
     WHERE num_nonnulls(m.deposit_pct, m.balance_due_days_before, m.credit_days_after) > 0
       AND (t.supplier_contract_id IS NULL
            OR num_nonnulls(t.deposit_pct, t.deposit_due_days, t.balance_due_days_before, t.credit_days_after) = 0)
), inserted AS (
    INSERT INTO booking.supplier_contract_terms
        (supplier_contract_id, deposit_pct, deposit_due_days, balance_due_days_before, credit_days_after, created_by)
    SELECT x.contract_id, x.deposit_pct, x.deposit_due_days, x.balance_due_days_before, x.credit_days_after,
           'migration:bk-086'
      FROM copied x
     WHERE NOT x.has_row
    RETURNING supplier_contract_id
), filled AS (
    UPDATE booking.supplier_contract_terms t
       SET deposit_pct = x.deposit_pct, deposit_due_days = x.deposit_due_days,
           balance_due_days_before = x.balance_due_days_before, credit_days_after = x.credit_days_after,
           updated_by = 'migration:bk-086'
      FROM copied x
     WHERE x.has_row AND t.supplier_contract_id = x.contract_id
    RETURNING t.supplier_contract_id
)
INSERT INTO booking.audit_logs (id, actor_type, actor_ref, action, entity_type, entity_id, before, after,
                                entity_label, summary)
SELECT gen_random_uuid(), 'system', 'migration:bk-086', 'supplier_contract.terms_set', 'supplier_contract',
       x.contract_id, NULL,
       jsonb_build_object('deposit_pct', x.deposit_pct, 'deposit_due_days', x.deposit_due_days,
                          'balance_due_days_before', x.balance_due_days_before,
                          'credit_days_after', x.credit_days_after, 'copied_from_supplier_profile', x.terms),
       left(x.title, 200),
       'Payment terms copied from the supplier profile (one set of supplier payment terms: the contract''s)'
  FROM copied x
 WHERE x.contract_id IN (SELECT supplier_contract_id FROM inserted UNION ALL SELECT supplier_contract_id FROM filled);

DO $$
DECLARE
    left_out text;
BEGIN
    SELECT string_agg(c.id::text || ' (' || left(c.title, 60) || ')', ', ' ORDER BY c.id) INTO left_out
      FROM booking.supplier_contracts c
      JOIN booking.suppliers s ON s.id = c.supplier_id
      LEFT JOIN booking.supplier_contract_terms t ON t.supplier_contract_id = c.id
     WHERE c.status = 'published' AND s.payment_terms IS NOT NULL
       AND (t.supplier_contract_id IS NULL
            OR num_nonnulls(t.deposit_pct, t.deposit_due_days, t.balance_due_days_before, t.credit_days_after) = 0);
    IF left_out IS NOT NULL THEN
        RAISE NOTICE 'bk-086: published contracts with no payment term while the supplier profile has terms (set them '
                     'through a new contract version and its approval): %', left_out;
    END IF;
END $$;

COMMENT ON COLUMN booking.suppliers.payment_terms IS
    'conf:commercial; bk-067, superseded by bk-086 (AA-1362): the supplier''s former standard payment terms '
    '(basis, deposit_percent, due_days, method, note). The contract terms (booking.supplier_contract_terms) are the '
    'one source of truth: bk-086 copied these into the contracts that set none; the API takes no new value.';

-- ── 5. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
    skipped text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger
                    WHERE tgrelid = 'booking.supplier_contract_terms'::regclass
                      AND tgname = 'supplier_contract_terms_guard' AND tgenabled = 'O') THEN
        RAISE EXCEPTION 'bk-086: supplier_contract_terms_guard is not enabled';
    END IF;
    SELECT count(*) INTO n FROM pg_catalog.pg_trigger
     WHERE tgrelid = 'booking.supplier_bills'::regclass AND NOT tgisinternal AND tgenabled = 'O'
       AND tgname IN ('supplier_bills_kind_guard', 'supplier_bills_early_payout_owner_self');
    IF n <> 2 THEN
        RAISE EXCEPTION 'bk-086: % of the 2 supplier_bills triggers are enabled', n;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger
                    WHERE tgrelid = 'booking.supplier_bill_items'::regclass AND NOT tgisinternal AND tgenabled = 'O'
                      AND tgname = 'supplier_bill_items_early_payout_guard') THEN
        RAISE EXCEPTION 'bk-086: supplier_bill_items_early_payout_guard is not enabled';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.supplier_bills', 'bill_kind', 'UPDATE')
       OR NOT has_column_privilege('booking', 'booking.supplier_bills', 'early_payout_approved_by', 'UPDATE')
       OR has_table_privilege('booking', 'booking.supplier_bills', 'DELETE') THEN
        RAISE EXCEPTION 'bk-086: role booking grants on supplier_bills differ from this file';
    END IF;
    SELECT string_agg(DISTINCT coalesce(s.payment_terms ->> 'basis', '?'), ', ') INTO skipped
      FROM booking.suppliers s
     WHERE s.payment_terms IS NOT NULL
       AND coalesce(s.payment_terms ->> 'basis', '?')
           NOT IN ('prepayment', 'deposit_balance', 'on_arrival', 'after_service', 'monthly_statement');
    IF skipped IS NOT NULL THEN
        RAISE NOTICE 'bk-086: supplier profile terms with these basis codes were not copied: %', skipped;
    END IF;
    RAISE NOTICE 'bk-086: % contract(s) got their supplier''s profile payment terms',
        (SELECT count(*) FROM booking.audit_logs WHERE actor_ref = 'migration:bk-086');
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-086', now(), 'AA-1362: supplier_bills.bill_kind + early payout (maker-checker), profile payment terms copied into the contract terms (one source of truth)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
