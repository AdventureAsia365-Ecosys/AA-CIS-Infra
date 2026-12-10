-- Migration crm-100: AA-1398 — accounting records never leave through the CRM trash. A trip, a booking line or an
-- agency supplier that carries an accounting record is not deletable, and no erase but the agency erase at
-- offboarding deletes one (Vietnamese Accounting Law 88/2015 Art. 13(4), Art. 41(5); Decree 174/2016 Art. 12-15:
-- accounting vouchers are kept 5 or 10 years from the end of the fiscal year; S310 retention review section 6.3).
--
-- Owner: AA-Partner (api/migrations/100_crm_accounting_delete_block.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs (Migration Copy Guard). Key crm-100; if main moves, renumber: file name, this header,
-- Guard 0, the registration below, app/db.py REQUIRED_SCHEMA_VERSIONS (code PR) and the tests that name it
-- (git grep '100_' and 'crm-100').
--
-- Why: crm.trip_delete_blockers (crm-010, never redefined) reads only the crm.trip_commitment ledger: a paid or
-- claimed invoice, a succeeded or refunded payment, a signature, a claimed or received commission, a held or confirmed
-- AA line. A trip with an open, void or expired invoice (a number from the gap-free crm.invoice_sequence), a failed
-- payment or a refund request went to the trash, and the daily crm_lifecycle purge (crm.erase_subject scope trip)
-- would have deleted the invoices, their lines, the payments and the refund requests 7 days later. crm.supplier_bill
-- and crm.supplier_bill_line went by ON DELETE CASCADE with a purged agency supplier or booking line (crm-051), and
-- partner commissions and cancellation charges with their trip (crm-049, crm-056).
--
-- What:
--   1. crm.accounting_delete_blockers(scope, subject) -> text[]: why the erase of one trip, booking line, agency
--      supplier or the agency would take an accounting record with it. Codes (sorted, distinct):
--        has_money          an invoice that has a number (issued: open, payment_claimed, paid, paid_unfulfillable,
--                           expired, or void after issue; a draft voided before issue has no number and is no voucher),
--                           any crm.payment row (the append-only ledger of money received or refunded: it has no failed
--                           or pending state), an executed refund request, a cancellation charge with an amount
--                           (charged, paid or invoiced);
--        has_commission     a partner commission that is not cancelled (accrued, approved, paid), a supplier commission
--                           claimed or received;
--        has_supplier_bill  a supplier bill (any status), or a supplier bill line on one of the trip's lines / on the
--                           line.
--      Scopes: trip, booking_line (has_supplier_bill, has_commission), agency_supplier (has_supplier_bill), tenant
--      (all three, over the whole agency: the offboarding asks for the accounting export first). An invoice without a
--      number (a draft, or a draft voided before issue) is not an accounting voucher: it never blocks. SECURITY DEFINER (crm_owner): the margin-role
--      RESTRICTIVE policies on supplier_bill, supplier_bill_line, commission and partner_commission (crm-035,
--      crm-051, crm-056) would hide those rows from an assistant or a job context, so an invoker function would say
--      "deletable" to whoever cannot see the bill. Every read names app.tenant_id explicitly (FORCE RLS applies to
--      crm_owner as well). No tenant context -> invalid_parameter_value (never "nothing blocks"). EXECUTE: crm_app.
--   2. crm.trip_delete_blockers(trip) = the crm-010 ledger codes UNION crm.accounting_delete_blockers('trip', trip).
--      Same signature, invoker rights, same grant. crm.erase_subject (crm-038 text, unchanged) calls it for scope trip
--      (CRM11 delete_blocked, dry run included), so the trash purge keeps such a trip as it keeps a paid one.
--   3. crm.guard_accounting_erase() BEFORE DELETE on crm.invoice, crm.invoice_line, crm.payment,
--      crm.refund_request, crm.cancellation_charge, crm.partner_commission, crm.commission, crm.supplier_bill and
--      crm.supplier_bill_line: a row that is an accounting record (the rule of item 1, row by row) is refused with
--      SQLSTATE CRM58 accounting_record in EVERY context (review fix: it used to act only inside an erase) but one:
--      the agency erase at offboarding, i.e. crm.erase_subject scope tenant (it sets app.erase_scope = 'tenant' with
--      app.erasing = 'on' for its own transaction, crm-101; the crm-038 text names no scope and counts as the agency
--      erase until crm-101 replaces it in the same run) on an agency whose status is offboarding (after the owner
--      received the export; the CIS tenant erasure saga moves the agency to offboarding first, then calls the same
--      scope). Another erase scope of an offboarding agency is refused too. Why every context: crm_app has DELETE on
--      crm.trip, crm.sales_partner, crm.booking_line and crm.invoice_line (db-schema-reference grants), and
--      crm.cancellation_charge, crm.partner_commission and crm.commission go with their trip, sales partner or line by
--      ON DELETE CASCADE (crm-035, crm-049, crm-056): a plain DELETE FROM crm.trip by the API role would take a
--      charge or a commission without any check. No app code deletes a trip today; the trigger is the database
--      backstop for any path. A draft (an invoice without a number and its lines, a request not executed, a charge of
--      nothing, a cancelled commission) is not a record and still goes. A BEFORE TRUNCATE statement trigger refuses
--      TRUNCATE on the eight tables (crm.payment already has payment_no_truncate): a hand-run script or a migration
--      as crm_owner cannot empty them. SECURITY DEFINER (reads crm.tenant and crm.invoice of OLD.tenant_id
--      explicitly: a foreign-key cascade fires this trigger as the owner without row security, crm-058).
--   4. crm.accounting_digest() -> text: an MD5 over the identity and state of every accounting record of the agency of
--      app.tenant_id (numbered invoices: id, number, status, amounts and their accounting event times, not updated_at,
--      so a payment reminder does not change it; their lines; every payment row; refund requests, cancellation
--      charges, commissions, partner commissions, supplier bills and bill lines: id and updated_at). The offboarding
--      export job stores it BEFORE it reads the tables; the confirmation and the erase compare it with the current
--      digest: any record written, changed or deleted since then (also by a transaction that started before the
--      export and committed after it read the table: review fix, a timestamp comparison missed that) makes the export
--      stale. A record committed between the digest and the table read is in the export but not in the digest: a
--      false "stale", the safe side. SECURITY DEFINER for the same reason as item 1. EXECUTE: crm_app.
--   5. crm.erasure_request.export_built_at (when the offboarding export was built, shown on the receipt) and
--      crm.erasure_request.export_accounting_digest (item 4 at build time). NULL for a request whose export was built
--      before crm-100 (the code treats it as stale when the agency holds accounting records) or waived.
--
-- Order with crm-101 (same batch, one Migration Apply run): crm-101 makes every live scope of crm.erase_subject name
-- itself in app.erase_scope; until then an erase with no scope named counts as the agency erase (item 3).
--
-- Behaviour on apply: a trip with a numbered invoice, a payment row, an executed refund, a cancellation charge with an
-- amount, a live partner commission or a supplier bill line is refused at the trash (409, the code API already maps
-- has_money / has_commission; has_supplier_bill comes with the code PR) and kept by the purge (CRM11). A booking line
-- or agency supplier with a supplier bill is kept by a LIVE purge (CRM58, until the code PR counts it as
-- trash_kept_accounting_record before the erase, DRY RUN included). The S310 pre-purge count found 0 accounting records
-- among the items due in the trash on Dev (10/12/2026). Nothing is deleted or rewritten by the file.
--
-- Class: contract (replaces crm.trip_delete_blockers, adds delete triggers to nine existing tables and truncate
-- triggers to eight, two columns to crm.erasure_request; no '-- migrate:' directive). MIG-4: this migration-only PR,
-- applied on Dev by Infra Migration Apply once every job table is idle, then the code PR (the readiness raise, the
-- trash pre-check for lines and suppliers, the web; it also seeds the setting crm.retention.accounting_years with its
-- reader in crm-103, like crm-099). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change
-- (crm-101 relaxes the client erase, CRM12).
--
-- Rollback (a NEW forward migration): the crm-010 text of crm.trip_delete_blockers; DROP TRIGGER
-- <table>_accounting_guard ON each of the nine tables and <table>_accounting_no_truncate ON the eight; DROP FUNCTION
-- crm.guard_accounting_erase(), crm.guard_accounting_truncate(), crm.accounting_delete_blockers(text, uuid),
-- crm.accounting_digest(); ALTER TABLE crm.erasure_request DROP COLUMN export_built_at, DROP COLUMN
-- export_accounting_digest.
--
-- Runs as crm_owner (Migration Apply live-owner switch), one BEGIN … COMMIT block, no role DDL. Re-runnable (CREATE OR
-- REPLACE FUNCTION / TRIGGER, ON CONFLICT DO NOTHING).
--
-- SQLSTATE: CRM58 accounting_record (CRM57 was the last key in use, crm-089; CRM59 is the next).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '5min';

-- ── Guard 0: runs as the owner, the money tables exist, the key is free ─────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-100: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-058') THEN
        RAISE EXCEPTION 'crm-100: crm-058 (AA-1085 hold guards of one agency) lands first';
    END IF;
    IF to_regclass('crm.invoice') IS NULL OR to_regclass('crm.invoice_line') IS NULL
       OR to_regclass('crm.payment') IS NULL OR to_regclass('crm.refund_request') IS NULL
       OR to_regclass('crm.cancellation_charge') IS NULL OR to_regclass('crm.partner_commission') IS NULL
       OR to_regclass('crm.commission') IS NULL OR to_regclass('crm.supplier_bill') IS NULL
       OR to_regclass('crm.supplier_bill_line') IS NULL OR to_regclass('crm.trip_commitment') IS NULL
       OR to_regprocedure('crm.trip_delete_blockers(uuid)') IS NULL THEN
        RAISE EXCEPTION 'crm-100: a money table or crm.trip_delete_blockers(uuid) is missing';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-100' AND description NOT LIKE 'CRM accounting delete block:%') THEN
        RAISE EXCEPTION 'crm-100: the key crm-100 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. Why an erase would take an accounting record ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.accounting_delete_blockers(p_scope text, p_subject uuid) RETURNS text[]
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
    v_money boolean := false;
    v_commission boolean := false;
    v_bill boolean := false;
    v_codes text[] := '{}';
BEGIN
    IF v_tenant IS NULL OR p_subject IS NULL THEN
        RAISE EXCEPTION 'crm: accounting_delete_blockers needs app.tenant_id and a subject'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_scope = 'trip' THEN
        v_money := EXISTS (SELECT 1 FROM crm.invoice i
                            WHERE i.tenant_id = v_tenant AND i.trip_id = p_subject AND i.number IS NOT NULL)
                OR EXISTS (SELECT 1 FROM crm.payment p WHERE p.tenant_id = v_tenant AND p.trip_id = p_subject)
                OR EXISTS (SELECT 1 FROM crm.refund_request r
                            WHERE r.tenant_id = v_tenant AND r.trip_id = p_subject AND r.status = 'executed')
                OR EXISTS (SELECT 1 FROM crm.cancellation_charge c
                            WHERE c.tenant_id = v_tenant AND c.trip_id = p_subject
                              AND (c.charge_amount > 0 OR c.paid_amount > 0 OR c.invoiced_amount > 0));
        v_commission := EXISTS (SELECT 1 FROM crm.partner_commission pc
                                 WHERE pc.tenant_id = v_tenant AND pc.trip_id = p_subject
                                   AND pc.status <> 'cancelled')
                     OR EXISTS (SELECT 1 FROM crm.commission cm
                                 WHERE cm.tenant_id = v_tenant AND cm.trip_id = p_subject
                                   AND cm.status IN ('claimed', 'received'));
        v_bill := EXISTS (SELECT 1 FROM crm.supplier_bill_line l
                            JOIN crm.booking_line b
                              ON b.tenant_id = l.tenant_id AND b.booking_line_id = l.booking_line_id
                           WHERE l.tenant_id = v_tenant AND b.trip_id = p_subject);
    ELSIF p_scope = 'booking_line' THEN
        v_commission := EXISTS (SELECT 1 FROM crm.commission cm
                                 WHERE cm.tenant_id = v_tenant AND cm.booking_line_id = p_subject
                                   AND cm.status IN ('claimed', 'received'));
        v_bill := EXISTS (SELECT 1 FROM crm.supplier_bill_line l
                           WHERE l.tenant_id = v_tenant AND l.booking_line_id = p_subject);
    ELSIF p_scope = 'agency_supplier' THEN
        v_bill := EXISTS (SELECT 1 FROM crm.supplier_bill s
                           WHERE s.tenant_id = v_tenant AND s.agency_supplier_id = p_subject);
    ELSIF p_scope = 'tenant' THEN
        IF p_subject <> v_tenant THEN
            RAISE EXCEPTION 'crm: accounting_delete_blockers scope tenant names the agency of app.tenant_id'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        v_money := EXISTS (SELECT 1 FROM crm.invoice i WHERE i.tenant_id = v_tenant AND i.number IS NOT NULL)
                OR EXISTS (SELECT 1 FROM crm.payment p WHERE p.tenant_id = v_tenant)
                OR EXISTS (SELECT 1 FROM crm.refund_request r WHERE r.tenant_id = v_tenant AND r.status = 'executed')
                OR EXISTS (SELECT 1 FROM crm.cancellation_charge c
                            WHERE c.tenant_id = v_tenant
                              AND (c.charge_amount > 0 OR c.paid_amount > 0 OR c.invoiced_amount > 0));
        v_commission := EXISTS (SELECT 1 FROM crm.partner_commission pc
                                 WHERE pc.tenant_id = v_tenant AND pc.status <> 'cancelled')
                     OR EXISTS (SELECT 1 FROM crm.commission cm
                                 WHERE cm.tenant_id = v_tenant AND cm.status IN ('claimed', 'received'));
        v_bill := EXISTS (SELECT 1 FROM crm.supplier_bill s WHERE s.tenant_id = v_tenant);
    ELSE
        RAISE EXCEPTION 'crm: accounting_delete_blockers scope % is unknown', p_scope
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    -- Sorted codes (the API orders them for display).
    IF v_commission THEN
        v_codes := v_codes || 'has_commission'::text;
    END IF;
    IF v_money THEN
        v_codes := v_codes || 'has_money'::text;
    END IF;
    IF v_bill THEN
        v_codes := v_codes || 'has_supplier_bill'::text;
    END IF;
    RETURN v_codes;
END;
$$;
REVOKE ALL ON FUNCTION crm.accounting_delete_blockers(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.accounting_delete_blockers(text, uuid) TO crm_app;
COMMENT ON FUNCTION crm.accounting_delete_blockers(text, uuid) IS 'AA-1398 (crm-100, Accounting Law 88/2015 Art. 13(4), 41(5)): why erasing a trip / booking_line / agency_supplier / the tenant (scope) would take an accounting record: has_money (an invoice with a number, any payment row, an executed refund, a cancellation charge with an amount), has_commission (a partner commission not cancelled, a supplier commission claimed or received), has_supplier_bill (a supplier bill, a supplier bill line on the trip''s lines / the line). Empty = no accounting record. SECURITY DEFINER (the margin-role policies would hide bills and commissions), explicit app.tenant_id; no tenant context raises.';

-- ── 2. The trip delete block: the ledger and the accounting records ──────────────────────────────
CREATE OR REPLACE FUNCTION crm.trip_delete_blockers(p_trip uuid) RETURNS text[]
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(array_agg(DISTINCT x.code ORDER BY x.code), '{}'::text[])
      FROM (
          SELECT CASE
                     WHEN c.kind = 'invoice' AND c.line_status IN ('payment_claimed', 'paid', 'paid_unfulfillable') THEN 'has_money'
                     WHEN c.kind = 'payment' AND c.line_status IN ('succeeded', 'refunded') THEN 'has_money'
                     WHEN c.kind = 'signature' AND c.line_status = 'signed' THEN 'has_signature'
                     WHEN c.kind = 'commission' AND c.line_status IN ('claimed', 'received') THEN 'has_commission'
                     WHEN c.kind = 'aa_line' AND c.line_status IN ('held', 'confirmed') THEN 'has_aa_line'
                 END AS code
            FROM crm.trip_commitment c
           WHERE c.trip_id = p_trip AND c.deleted_at IS NULL
          UNION ALL
          SELECT a.code FROM unnest(crm.accounting_delete_blockers('trip', p_trip)) AS a (code)
      ) x
     WHERE x.code IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION crm.trip_delete_blockers(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.trip_delete_blockers(uuid) TO crm_app;
COMMENT ON FUNCTION crm.trip_delete_blockers(uuid) IS 'AA-942 (crm-010, design §3.5, Fix B7) + AA-1398 (crm-100): why a trip cannot be deleted: has_money (paid / claimed invoice, succeeded or refunded payment in the ledger; any invoice with a number, any payment row, an executed refund, a cancellation charge with an amount), has_signature, has_commission (claimed / received; a partner commission not cancelled), has_aa_line (held / confirmed), has_supplier_bill (a supplier bill line on one of its lines). Empty = deletable. Invoker rights; the accounting half is crm.accounting_delete_blockers.';

-- ── 3. Nothing but the agency erase at offboarding deletes an accounting record ──────────────────
CREATE OR REPLACE FUNCTION crm.guard_accounting_erase() RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_record boolean := false;
BEGIN
    -- One statement per table: a record field is read only on the branch of its own table.
    IF TG_TABLE_NAME = 'invoice' THEN
        v_record := OLD.number IS NOT NULL;
    ELSIF TG_TABLE_NAME = 'invoice_line' THEN
        v_record := EXISTS (SELECT 1 FROM crm.invoice i
                             WHERE i.tenant_id = OLD.tenant_id AND i.invoice_id = OLD.invoice_id
                               AND i.number IS NOT NULL);
    ELSIF TG_TABLE_NAME = 'refund_request' THEN
        v_record := OLD.status = 'executed';
    ELSIF TG_TABLE_NAME = 'cancellation_charge' THEN
        v_record := OLD.charge_amount > 0 OR OLD.paid_amount > 0 OR OLD.invoiced_amount > 0;
    ELSIF TG_TABLE_NAME = 'partner_commission' THEN
        v_record := OLD.status <> 'cancelled';
    ELSIF TG_TABLE_NAME = 'commission' THEN
        v_record := OLD.status IN ('claimed', 'received');
    ELSIF TG_TABLE_NAME IN ('payment', 'supplier_bill', 'supplier_bill_line') THEN
        v_record := true;
    END IF;
    IF NOT v_record THEN
        RETURN OLD;  -- a draft, a request not executed, a charge of nothing, a cancelled commission
    END IF;
    -- The one way out: the agency erase (crm.erase_subject scope tenant sets both for its own transaction) of an
    -- agency that is offboarding. Any other erase scope (crm-101 names it in app.erase_scope), a cascade from a trip /
    -- sales partner / line, or a direct DELETE is refused, whatever the agency's status. An erase that names no scope
    -- is the crm-038 text of crm.erase_subject, which crm-101 replaces in the same Migration Apply run: it counts as
    -- the agency erase (its other scopes never reach these tables but by the cascades of booking_line and
    -- agency_supplier, which a live purge of an offboarding agency does not run).
    IF COALESCE(current_setting('app.erasing', true), '') = 'on'
       AND COALESCE(NULLIF(current_setting('app.erase_scope', true), ''), 'tenant') = 'tenant'
       AND EXISTS (SELECT 1 FROM crm.tenant t WHERE t.tenant_id = OLD.tenant_id AND t.status = 'offboarding') THEN
        RETURN OLD;
    END IF;
    RAISE EXCEPTION 'crm: accounting_record (a % row is an accounting record; only the agency erase at offboarding deletes it)',
        TG_TABLE_NAME USING ERRCODE = 'CRM58';
END;
$$;
REVOKE ALL ON FUNCTION crm.guard_accounting_erase() FROM PUBLIC;
COMMENT ON FUNCTION crm.guard_accounting_erase() IS 'AA-1398 (crm-100, SQLSTATE CRM58 accounting_record): a row that is an accounting record (an invoice with a number and its lines, a payment row, an executed refund, a cancellation charge with an amount, a partner commission not cancelled, a supplier commission claimed or received, a supplier bill and its lines) is deleted only by the agency erase at offboarding (app.erasing = on, app.erase_scope = tenant, set by crm.erase_subject scope tenant, and the agency status offboarding). Every other delete is refused: another erase scope, a cascade from a trip, sales partner or booking line, a direct DELETE. SECURITY DEFINER: reads crm.tenant / crm.invoice of OLD.tenant_id explicitly (a cascade fires it without row security).';

CREATE OR REPLACE FUNCTION crm.guard_accounting_truncate() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION 'crm: accounting_record (TRUNCATE of crm.% would delete accounting records of every agency)',
        TG_TABLE_NAME USING ERRCODE = 'CRM58';
END;
$$;
REVOKE ALL ON FUNCTION crm.guard_accounting_truncate() FROM PUBLIC;
COMMENT ON FUNCTION crm.guard_accounting_truncate() IS 'AA-1398 (crm-100, SQLSTATE CRM58): BEFORE TRUNCATE on the accounting tables (crm.payment has its own payment_no_truncate): row triggers do not fire on TRUNCATE, so it is refused outright.';

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['invoice', 'invoice_line', 'payment', 'refund_request', 'cancellation_charge',
                             'partner_commission', 'commission', 'supplier_bill', 'supplier_bill_line'] LOOP
        EXECUTE format('CREATE OR REPLACE TRIGGER %I BEFORE DELETE ON crm.%I '
                       'FOR EACH ROW EXECUTE FUNCTION crm.guard_accounting_erase()', t || '_accounting_guard', t);
        CONTINUE WHEN t = 'payment';  -- payment_no_truncate (crm-016)
        EXECUTE format('CREATE OR REPLACE TRIGGER %I BEFORE TRUNCATE ON crm.%I '
                       'FOR EACH STATEMENT EXECUTE FUNCTION crm.guard_accounting_truncate()',
                       t || '_accounting_no_truncate', t);
    END LOOP;
END $$;

-- ── 4. A digest of the agency's accounting records (the offboarding export's freshness) ──────────
CREATE OR REPLACE FUNCTION crm.accounting_digest() RETURNS text
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
BEGIN
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'crm: accounting_digest needs app.tenant_id' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    -- One line per record, in a fixed order; an invoice counts by its accounting state, not updated_at (a reminder
    -- only touches updated_at), a payment row is append-only (its id), the others by updated_at.
    RETURN md5(coalesce((
        SELECT string_agg(x.line, E'\n' ORDER BY x.line)
          FROM (SELECT concat_ws('|', 'invoice', i.invoice_id, i.number, i.status, i.currency, i.total_amount,
                                 i.issued_at, i.claimed_at, i.paid_at, i.voided_at) AS line
                  FROM crm.invoice i WHERE i.tenant_id = v_tenant AND i.number IS NOT NULL
                UNION ALL
                SELECT concat_ws('|', 'invoice_line', l.line_id, l.amount, l.updated_at)
                  FROM crm.invoice_line l
                  JOIN crm.invoice i ON i.tenant_id = l.tenant_id AND i.invoice_id = l.invoice_id
                 WHERE l.tenant_id = v_tenant AND i.number IS NOT NULL
                UNION ALL
                SELECT concat_ws('|', 'payment', p.payment_id) FROM crm.payment p WHERE p.tenant_id = v_tenant
                UNION ALL
                SELECT concat_ws('|', 'refund_request', r.refund_id, r.status, r.updated_at)
                  FROM crm.refund_request r WHERE r.tenant_id = v_tenant
                UNION ALL
                SELECT concat_ws('|', 'cancellation_charge', c.charge_id, c.updated_at)
                  FROM crm.cancellation_charge c WHERE c.tenant_id = v_tenant
                UNION ALL
                SELECT concat_ws('|', 'partner_commission', pc.partner_commission_id, pc.status, pc.updated_at)
                  FROM crm.partner_commission pc WHERE pc.tenant_id = v_tenant
                UNION ALL
                SELECT concat_ws('|', 'commission', cm.commission_id, cm.status, cm.updated_at)
                  FROM crm.commission cm WHERE cm.tenant_id = v_tenant
                UNION ALL
                SELECT concat_ws('|', 'supplier_bill', s.supplier_bill_id, s.updated_at)
                  FROM crm.supplier_bill s WHERE s.tenant_id = v_tenant
                UNION ALL
                SELECT concat_ws('|', 'supplier_bill_line', b.supplier_bill_line_id, b.updated_at)
                  FROM crm.supplier_bill_line b WHERE b.tenant_id = v_tenant) x), ''));
END;
$$;
REVOKE ALL ON FUNCTION crm.accounting_digest() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.accounting_digest() TO crm_app;
COMMENT ON FUNCTION crm.accounting_digest() IS 'AA-1398 (crm-100): an MD5 over the identity and state of every accounting record of the agency of app.tenant_id (numbered invoices by their accounting state, their lines, payments, refund requests, cancellation charges, commissions, partner commissions, supplier bills and bill lines). The offboarding export job stores it before reading the tables (crm.erasure_request.export_accounting_digest); the confirmation and the erase compare: a different digest = a stale export. SECURITY DEFINER (the margin-role policies would hide bills and commissions), explicit app.tenant_id; no tenant context raises.';

-- ── 5. When the offboarding export was built, and the digest it was built against ───────────────
ALTER TABLE crm.erasure_request ADD COLUMN IF NOT EXISTS export_built_at timestamptz;
ALTER TABLE crm.erasure_request ADD COLUMN IF NOT EXISTS export_accounting_digest text;
COMMENT ON COLUMN crm.erasure_request.export_built_at IS 'AA-1398 (crm-100): when the offboarding export was built (the job transaction''s time), shown on the receipt. NULL: waived, not built yet, or built before crm-100.';
COMMENT ON COLUMN crm.erasure_request.export_accounting_digest IS 'AA-1398 (crm-100): crm.accounting_digest() taken by the export job before it read the tables; the erase refuses (accounting_export_stale) when the current digest differs. NULL: waived, not built yet, or built before crm-100 (stale when the agency holds accounting records).';

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF to_regprocedure('crm.accounting_delete_blockers(text, uuid)') IS NULL
       OR to_regprocedure('crm.accounting_digest()') IS NULL
       OR NOT EXISTS (SELECT 1 FROM pg_attribute
                       WHERE attrelid = 'crm.erasure_request'::regclass AND attname = 'export_accounting_digest'
                         AND NOT attisdropped)
       OR (SELECT count(*) FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname = 'crm' AND tg.tgname LIKE '%\_accounting\_guard' AND NOT tg.tgisinternal) <> 9
       OR (SELECT count(*) FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname = 'crm' AND tg.tgname LIKE '%\_accounting\_no\_truncate' AND NOT tg.tgisinternal) <> 8 THEN
        RAISE EXCEPTION 'crm-100: the accounting delete block is not complete';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-100', now(), 'CRM accounting delete block: accounting records block the trash and every delete but the agency erase at offboarding, export digest (AA-1398)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
