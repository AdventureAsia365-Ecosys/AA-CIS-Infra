-- Migration bk-111: AA-1479 (S323) — the database refuses another agency's rows: row level security on every booking.*
-- table that carries an agency key, and on the tables reached only through one of them.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: finding F1 of docs/security/aa-1476-booking-agency-isolation.md. Until now only booking.b2b_partners and
-- booking.tenant_erasure_log had policies, so a B2B query that forgot its partner filter would have read every agency.
--
-- What:
--   1. A session says it acts for an agency with app.agency_scope (any non-empty value; app/b2b/access.py sets 'agency')
--      next to app.tenant_id (which agency). Three states:
--        no scope               AA's back office (staff admin, jobs, migrations, the contract views other apps read):
--                               every row, read and write, as before.
--        scope + a tenant       that agency's rows only.
--        scope + no tenant      no agency's row (fail closed); AA's shared defaults (section 2d) stay readable.
--      The two older tables follow the same rule: their back office policies now also need "no scope".
--   2. ENABLE + FORCE on 47 tables, each with <table>_back_office and, unless it is AA's own record, <table>_agency.
--      agency_invoice and agency_invoice_line add the one write an agency's cancel needs: its booking's unpaid invoice
--      is voided (a draft deleted).
--      FORCE: a view reads with the row level security of its owner (bk_owner), so a view read by an agency session is
--      fenced too; with no scope bk_owner sees every row, so the views cis_app and tripplanner read keep their rows.
--   3. Five functions count shared stock across agencies: seats and allotments of a departure, rooms and seats of a
--      supplier allotment. An agency session needs those totals (else it would oversell a departure whose other seats
--      it cannot see). They lift the scope for their one query and put it back, and answer totals only: an allotment of
--      another agency has a NULL partner_id. SECURITY INVOKER.
--   4. Register bk-111.
--
-- Tables with no policy, on purpose: audit_logs, notifications and job (no agency key; an agency session only appends),
-- supplier_orders (AA's purchase order to a supplier, no agency key), partner_tiers, partner_tier_discounts and
-- partner_terms_clause (AA's own reference data), departures and their incidents and price adjustments (shared stock),
-- retired_b2c_record (B2C history, no agency), policy_approvals and policy_row_closures (ids of an approval or an end
-- of a price rule, FX rate or cancellation policy: no agency key, no amount). booking.outbox also carries the supply
-- stream (partner_id NULL): an agency session never sees those rows.
--
-- Class: contract (root ADR 0017 d3: it alters existing tables and adds policies). MIG-4: shipped alone in a
-- migration-only PR, applied on Dev, then the AA-1479 code PR sets the scope, reads the counts through the functions and
-- raises readiness. Safe in between and after a code rollback: the running code never sets app.agency_scope, so every
-- new policy answers "back office" and nothing changes until the code PR is live.
-- DM-6.1: no personal data. DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE on each table for the ALTER TABLE and CREATE POLICY statements (catalog only, no rewrite, no
-- scan), held to the commit; lock_timeout 5s, so a busy table fails the run cleanly and it is applied again.
-- Re-runnable (the Integration Tests replay every file in order): ENABLE / FORCE are idempotent, DROP POLICY IF EXISTS
-- before each CREATE POLICY, CREATE OR REPLACE FUNCTION.
-- Number: bk-111 (bk-110 is the last on main). If it moves, renumber: file name, this header, the guard, the
-- registration, backend/app/db.py of the code PR and the tests that name it (git grep '111_' and 'bk-111').
-- Undo: roll the code back first (that alone turns every policy into "back office"). Then, in a later bk- file: for each
-- table DROP POLICY both, NO FORCE, DISABLE ROW LEVEL SECURITY; restore the bk-049 / bk-057 back office conditions; drop
-- the five functions.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-111: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'bk-110') THEN
        RAISE EXCEPTION 'bk-111: needs bk-110 first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-111' AND description NOT LIKE 'AA-1479 agency row level security%') THEN
        RAISE EXCEPTION 'bk-111: the key bk-111 is already held by another migration (not AA-1479): renumber one';
    END IF;
END $$;

-- ── 1. The two tables that already had policies: a scoped session is never the back office ─────────────────────────
ALTER POLICY b2b_partners_back_office ON booking.b2b_partners
    USING (NULLIF(current_setting('app.tenant_id', true), '') IS NULL
           AND NULLIF(current_setting('app.agency_scope', true), '') IS NULL)
    WITH CHECK (NULLIF(current_setting('app.tenant_id', true), '') IS NULL
                AND NULLIF(current_setting('app.agency_scope', true), '') IS NULL);
ALTER POLICY tenant_erasure_log_back_office ON booking.tenant_erasure_log
    USING (NULLIF(current_setting('app.tenant_id', true), '') IS NULL
           AND NULLIF(current_setting('app.agency_scope', true), '') IS NULL)
    WITH CHECK (NULLIF(current_setting('app.tenant_id', true), '') IS NULL
                AND NULLIF(current_setting('app.agency_scope', true), '') IS NULL);

-- ── 2. Row level security on the agency's tables ──────────────────────────────────────────────────────────────────
-- The settings are read in (SELECT ...): once per statement, not once per row. The scope test is a boolean inside it, so
-- the planner expects half the rows and not one in 200 (which turned the back office's joins into nested loops). The
-- parent lookups come after a scope test, so a back office read never runs them.
-- ── 2a. partner_id: the agency reads and writes its own rows ────────────────────────────────────────────────────────
ALTER TABLE booking.b2b_quotes ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_quotes FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_quotes_back_office ON booking.b2b_quotes;
CREATE POLICY b2b_quotes_back_office ON booking.b2b_quotes
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_quotes_agency ON booking.b2b_quotes;
CREATE POLICY b2b_quotes_agency ON booking.b2b_quotes
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.b2b_holds ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_holds FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_holds_back_office ON booking.b2b_holds;
CREATE POLICY b2b_holds_back_office ON booking.b2b_holds
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_holds_agency ON booking.b2b_holds;
CREATE POLICY b2b_holds_agency ON booking.b2b_holds
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.b2b_cancellations ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_cancellations FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_cancellations_back_office ON booking.b2b_cancellations;
CREATE POLICY b2b_cancellations_back_office ON booking.b2b_cancellations
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_cancellations_agency ON booking.b2b_cancellations;
CREATE POLICY b2b_cancellations_agency ON booking.b2b_cancellations
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.b2b_line_reductions ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_line_reductions FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_line_reductions_back_office ON booking.b2b_line_reductions;
CREATE POLICY b2b_line_reductions_back_office ON booking.b2b_line_reductions
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_line_reductions_agency ON booking.b2b_line_reductions;
CREATE POLICY b2b_line_reductions_agency ON booking.b2b_line_reductions
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.b2b_amendments ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_amendments FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_amendments_back_office ON booking.b2b_amendments;
CREATE POLICY b2b_amendments_back_office ON booking.b2b_amendments
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_amendments_agency ON booking.b2b_amendments;
CREATE POLICY b2b_amendments_agency ON booking.b2b_amendments
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.b2b_final_quotes ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_final_quotes FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_final_quotes_back_office ON booking.b2b_final_quotes;
CREATE POLICY b2b_final_quotes_back_office ON booking.b2b_final_quotes
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_final_quotes_agency ON booking.b2b_final_quotes;
CREATE POLICY b2b_final_quotes_agency ON booking.b2b_final_quotes
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.supplier_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_requests FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_requests_back_office ON booking.supplier_requests;
CREATE POLICY supplier_requests_back_office ON booking.supplier_requests
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS supplier_requests_agency ON booking.supplier_requests;
CREATE POLICY supplier_requests_agency ON booking.supplier_requests
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.outbox FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS outbox_back_office ON booking.outbox;
CREATE POLICY outbox_back_office ON booking.outbox
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS outbox_agency ON booking.outbox;
CREATE POLICY outbox_agency ON booking.outbox
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

-- ── 2b. partner_id: the agency reads its own rows, AA staff and jobs write them ─────────────────────────────────────
ALTER TABLE booking.b2b_desk_bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_desk_bookings FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_desk_bookings_back_office ON booking.b2b_desk_bookings;
CREATE POLICY b2b_desk_bookings_back_office ON booking.b2b_desk_bookings
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_desk_bookings_agency ON booking.b2b_desk_bookings;
CREATE POLICY b2b_desk_bookings_agency ON booking.b2b_desk_bookings
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.departure_allotments ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.departure_allotments FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS departure_allotments_back_office ON booking.departure_allotments;
CREATE POLICY departure_allotments_back_office ON booking.departure_allotments
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS departure_allotments_agency ON booking.departure_allotments;
CREATE POLICY departure_allotments_agency ON booking.departure_allotments
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.departure_fees ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.departure_fees FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS departure_fees_back_office ON booking.departure_fees;
CREATE POLICY departure_fees_back_office ON booking.departure_fees
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS departure_fees_agency ON booking.departure_fees;
CREATE POLICY departure_fees_agency ON booking.departure_fees
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.partner_rate_cards ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.partner_rate_cards FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS partner_rate_cards_back_office ON booking.partner_rate_cards;
CREATE POLICY partner_rate_cards_back_office ON booking.partner_rate_cards
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS partner_rate_cards_agency ON booking.partner_rate_cards;
CREATE POLICY partner_rate_cards_agency ON booking.partner_rate_cards
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.partner_assortment_rules ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.partner_assortment_rules FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS partner_assortment_rules_back_office ON booking.partner_assortment_rules;
CREATE POLICY partner_assortment_rules_back_office ON booking.partner_assortment_rules
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS partner_assortment_rules_agency ON booking.partner_assortment_rules;
CREATE POLICY partner_assortment_rules_agency ON booking.partner_assortment_rules
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.partner_dmc_display ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.partner_dmc_display FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS partner_dmc_display_back_office ON booking.partner_dmc_display;
CREATE POLICY partner_dmc_display_back_office ON booking.partner_dmc_display
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS partner_dmc_display_agency ON booking.partner_dmc_display;
CREATE POLICY partner_dmc_display_agency ON booking.partner_dmc_display
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.partner_hotel_display ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.partner_hotel_display FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS partner_hotel_display_back_office ON booking.partner_hotel_display;
CREATE POLICY partner_hotel_display_back_office ON booking.partner_hotel_display
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS partner_hotel_display_agency ON booking.partner_hotel_display;
CREATE POLICY partner_hotel_display_agency ON booking.partner_hotel_display
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (partner_id = (SELECT p.id FROM booking.b2b_partners p
                        WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid));

-- ── 2c. party_tenant_id ─────────────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE booking.trip_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_cases FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_cases_back_office ON booking.trip_cases;
CREATE POLICY trip_cases_back_office ON booking.trip_cases
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_cases_agency ON booking.trip_cases;
CREATE POLICY trip_cases_agency ON booking.trip_cases
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING (party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid))
    WITH CHECK (party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.agency_invoice ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.agency_invoice FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS agency_invoice_back_office ON booking.agency_invoice;
CREATE POLICY agency_invoice_back_office ON booking.agency_invoice
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS agency_invoice_agency ON booking.agency_invoice;
CREATE POLICY agency_invoice_agency ON booking.agency_invoice
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid));
-- An agency cancels its booking on its own connection, and the cancel ends the booking's unpaid invoices
-- (booking_invoices.release_cancelled): an issued one becomes void, a draft is deleted. Nothing else is written: not a
-- monthly invoice (no source_hold_id), not one of a booking that is not cancelled (the cancel writes its
-- b2b_cancellations row first), not a paid one, and an update can only end in 'void'. The UPDATE policy also covers the
-- row lock (FOR UPDATE) taken before either step, hence 'draft' in it.
DROP POLICY IF EXISTS agency_invoice_agency_void ON booking.agency_invoice;
CREATE POLICY agency_invoice_agency_void ON booking.agency_invoice
    AS PERMISSIVE FOR UPDATE TO booking, bk_owner
    USING (party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid)
           AND status IN ('draft', 'issued')
           AND EXISTS (SELECT 1 FROM booking.b2b_cancellations c WHERE c.hold_id = agency_invoice.source_hold_id))
    WITH CHECK (party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                AND source_hold_id IS NOT NULL AND status = 'void');
DROP POLICY IF EXISTS agency_invoice_agency_delete ON booking.agency_invoice;
CREATE POLICY agency_invoice_agency_delete ON booking.agency_invoice
    AS PERMISSIVE FOR DELETE TO booking, bk_owner
    USING (party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid)
           AND status = 'draft'
           AND EXISTS (SELECT 1 FROM booking.b2b_cancellations c WHERE c.hold_id = agency_invoice.source_hold_id));

-- ── 2d. party_tenant_id, NULL = AA's default for every agency: its own rows and the defaults, read only ─────────────
ALTER TABLE booking.billing_terms ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.billing_terms FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS billing_terms_back_office ON booking.billing_terms;
CREATE POLICY billing_terms_back_office ON booking.billing_terms
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS billing_terms_agency ON booking.billing_terms;
CREATE POLICY billing_terms_agency ON booking.billing_terms
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (party_tenant_id IS NULL
           OR party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.trip_plan_billing_terms ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_plan_billing_terms FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_plan_billing_terms_back_office ON booking.trip_plan_billing_terms;
CREATE POLICY trip_plan_billing_terms_back_office ON booking.trip_plan_billing_terms
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_plan_billing_terms_agency ON booking.trip_plan_billing_terms;
CREATE POLICY trip_plan_billing_terms_agency ON booking.trip_plan_billing_terms
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (party_tenant_id IS NULL
           OR party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid));

ALTER TABLE booking.cancellation_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.cancellation_policies FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS cancellation_policies_back_office ON booking.cancellation_policies;
CREATE POLICY cancellation_policies_back_office ON booking.cancellation_policies
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS cancellation_policies_agency ON booking.cancellation_policies;
CREATE POLICY cancellation_policies_agency ON booking.cancellation_policies
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING (party_tenant_id IS NULL
           OR party_tenant_id = (SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid));

-- ── 2e. Reached through a parent: the row is visible when its parent is (the parent's own policy decides) ───────────
ALTER TABLE booking.b2b_quote_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_quote_lines FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_quote_lines_back_office ON booking.b2b_quote_lines;
CREATE POLICY b2b_quote_lines_back_office ON booking.b2b_quote_lines
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_quote_lines_agency ON booking.b2b_quote_lines;
CREATE POLICY b2b_quote_lines_agency ON booking.b2b_quote_lines
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_quotes o WHERE o.id = b2b_quote_lines.quote_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_quotes o WHERE o.id = b2b_quote_lines.quote_id));

ALTER TABLE booking.b2b_quote_line_parts ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_quote_line_parts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_quote_line_parts_back_office ON booking.b2b_quote_line_parts;
CREATE POLICY b2b_quote_line_parts_back_office ON booking.b2b_quote_line_parts
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_quote_line_parts_agency ON booking.b2b_quote_line_parts;
CREATE POLICY b2b_quote_line_parts_agency ON booking.b2b_quote_line_parts
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_quotes o WHERE o.id = b2b_quote_line_parts.quote_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_quotes o WHERE o.id = b2b_quote_line_parts.quote_id));

ALTER TABLE booking.b2b_hold_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_hold_lines FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_hold_lines_back_office ON booking.b2b_hold_lines;
CREATE POLICY b2b_hold_lines_back_office ON booking.b2b_hold_lines
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_hold_lines_agency ON booking.b2b_hold_lines;
CREATE POLICY b2b_hold_lines_agency ON booking.b2b_hold_lines
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_holds o WHERE o.id = b2b_hold_lines.hold_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_holds o WHERE o.id = b2b_hold_lines.hold_id));

ALTER TABLE booking.supplier_request_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_request_items FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_request_items_back_office ON booking.supplier_request_items;
CREATE POLICY supplier_request_items_back_office ON booking.supplier_request_items
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS supplier_request_items_agency ON booking.supplier_request_items;
CREATE POLICY supplier_request_items_agency ON booking.supplier_request_items
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.supplier_requests o WHERE o.id = supplier_request_items.supplier_request_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.supplier_requests o WHERE o.id = supplier_request_items.supplier_request_id));

ALTER TABLE booking.supplier_cancel_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_cancel_requests FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_cancel_requests_back_office ON booking.supplier_cancel_requests;
CREATE POLICY supplier_cancel_requests_back_office ON booking.supplier_cancel_requests
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS supplier_cancel_requests_agency ON booking.supplier_cancel_requests;
CREATE POLICY supplier_cancel_requests_agency ON booking.supplier_cancel_requests
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_cancellations o WHERE o.id = supplier_cancel_requests.cancellation_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_cancellations o WHERE o.id = supplier_cancel_requests.cancellation_id));

ALTER TABLE booking.b2b_cancel_adjustments ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.b2b_cancel_adjustments FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS b2b_cancel_adjustments_back_office ON booking.b2b_cancel_adjustments;
CREATE POLICY b2b_cancel_adjustments_back_office ON booking.b2b_cancel_adjustments
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS b2b_cancel_adjustments_agency ON booking.b2b_cancel_adjustments;
CREATE POLICY b2b_cancel_adjustments_agency ON booking.b2b_cancel_adjustments
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_cancellations o WHERE o.id = b2b_cancel_adjustments.cancellation_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.b2b_cancellations o WHERE o.id = b2b_cancel_adjustments.cancellation_id));

ALTER TABLE booking.supplier_bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_bookings FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_bookings_back_office ON booking.supplier_bookings;
CREATE POLICY supplier_bookings_back_office ON booking.supplier_bookings
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS supplier_bookings_agency ON booking.supplier_bookings;
CREATE POLICY supplier_bookings_agency ON booking.supplier_bookings
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = supplier_bookings.trip_case_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = supplier_bookings.trip_case_id));

ALTER TABLE booking.trip_case_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_versions FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_versions_back_office ON booking.trip_case_versions;
CREATE POLICY trip_case_versions_back_office ON booking.trip_case_versions
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_versions_agency ON booking.trip_case_versions;
CREATE POLICY trip_case_versions_agency ON booking.trip_case_versions
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_versions.trip_case_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_versions.trip_case_id));

ALTER TABLE booking.trip_case_version_itinerary ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_version_itinerary FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_version_itinerary_back_office ON booking.trip_case_version_itinerary;
CREATE POLICY trip_case_version_itinerary_back_office ON booking.trip_case_version_itinerary
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_version_itinerary_agency ON booking.trip_case_version_itinerary;
CREATE POLICY trip_case_version_itinerary_agency ON booking.trip_case_version_itinerary
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_case_versions o WHERE o.id = trip_case_version_itinerary.trip_case_version_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_case_versions o WHERE o.id = trip_case_version_itinerary.trip_case_version_id));

ALTER TABLE booking.version_item_costs ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.version_item_costs FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS version_item_costs_back_office ON booking.version_item_costs;
CREATE POLICY version_item_costs_back_office ON booking.version_item_costs
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS version_item_costs_agency ON booking.version_item_costs;
CREATE POLICY version_item_costs_agency ON booking.version_item_costs
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_case_version_itinerary o WHERE o.id = version_item_costs.version_item_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_case_version_itinerary o WHERE o.id = version_item_costs.version_item_id));

ALTER TABLE booking.trip_case_checks ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_checks FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_checks_back_office ON booking.trip_case_checks;
CREATE POLICY trip_case_checks_back_office ON booking.trip_case_checks
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_checks_agency ON booking.trip_case_checks;
CREATE POLICY trip_case_checks_agency ON booking.trip_case_checks
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_checks.trip_case_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_checks.trip_case_id));

ALTER TABLE booking.trip_case_status_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_status_history FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_status_history_back_office ON booking.trip_case_status_history;
CREATE POLICY trip_case_status_history_back_office ON booking.trip_case_status_history
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_status_history_agency ON booking.trip_case_status_history;
CREATE POLICY trip_case_status_history_agency ON booking.trip_case_status_history
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_status_history.trip_case_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_status_history.trip_case_id));

ALTER TABLE booking.trip_case_countries ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_countries FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_countries_back_office ON booking.trip_case_countries;
CREATE POLICY trip_case_countries_back_office ON booking.trip_case_countries
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_countries_agency ON booking.trip_case_countries;
CREATE POLICY trip_case_countries_agency ON booking.trip_case_countries
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_countries.trip_case_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_countries.trip_case_id));

ALTER TABLE booking.trip_case_legs ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_legs FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_legs_back_office ON booking.trip_case_legs;
CREATE POLICY trip_case_legs_back_office ON booking.trip_case_legs
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_legs_agency ON booking.trip_case_legs;
CREATE POLICY trip_case_legs_agency ON booking.trip_case_legs
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_legs.trip_case_id))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_legs.trip_case_id));

ALTER TABLE booking.agency_invoice_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.agency_invoice_line FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS agency_invoice_line_back_office ON booking.agency_invoice_line;
CREATE POLICY agency_invoice_line_back_office ON booking.agency_invoice_line
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS agency_invoice_line_agency ON booking.agency_invoice_line;
CREATE POLICY agency_invoice_line_agency ON booking.agency_invoice_line
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.agency_invoice o WHERE o.id = agency_invoice_line.invoice_id));
-- The lines of a booking invoice that has just been voided are marked voided (a deleted draft takes its lines by cascade).
DROP POLICY IF EXISTS agency_invoice_line_agency_void ON booking.agency_invoice_line;
CREATE POLICY agency_invoice_line_agency_void ON booking.agency_invoice_line
    AS PERMISSIVE FOR UPDATE TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.agency_invoice o WHERE o.id = agency_invoice_line.invoice_id
                          AND o.source_hold_id IS NOT NULL AND o.status = 'void'))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL) AND voided
           AND EXISTS (SELECT 1 FROM booking.agency_invoice o WHERE o.id = agency_invoice_line.invoice_id
                          AND o.source_hold_id IS NOT NULL AND o.status = 'void'));

ALTER TABLE booking.agency_payment ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.agency_payment FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS agency_payment_back_office ON booking.agency_payment;
CREATE POLICY agency_payment_back_office ON booking.agency_payment
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS agency_payment_agency ON booking.agency_payment;
CREATE POLICY agency_payment_agency ON booking.agency_payment
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.agency_invoice o WHERE o.id = agency_payment.invoice_id));

ALTER TABLE booking.trip_case_part_waivers ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_part_waivers FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_part_waivers_back_office ON booking.trip_case_part_waivers;
CREATE POLICY trip_case_part_waivers_back_office ON booking.trip_case_part_waivers
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS trip_case_part_waivers_agency ON booking.trip_case_part_waivers;
CREATE POLICY trip_case_part_waivers_agency ON booking.trip_case_part_waivers
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND EXISTS (SELECT 1 FROM booking.trip_cases o WHERE o.id = trip_case_part_waivers.trip_case_id));

ALTER TABLE booking.partner_price_approvals ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.partner_price_approvals FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS partner_price_approvals_back_office ON booking.partner_price_approvals;
CREATE POLICY partner_price_approvals_back_office ON booking.partner_price_approvals
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
DROP POLICY IF EXISTS partner_price_approvals_agency ON booking.partner_price_approvals;
CREATE POLICY partner_price_approvals_agency ON booking.partner_price_approvals
    AS PERMISSIVE FOR SELECT TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NOT NULL)
           AND (partner_tier_discount_id IS NOT NULL
                OR EXISTS (SELECT 1 FROM booking.partner_rate_cards o
                            WHERE o.id = partner_price_approvals.partner_rate_card_id)
                OR EXISTS (SELECT 1 FROM booking.partner_assortment_rules o
                            WHERE o.id = partner_price_approvals.partner_assortment_rule_id)));

-- ── 2f. AA's own records about a trip or a supplier: no agency request reads them, so an agency session sees none ───
-- trip_case_closures: AA's settlement of a case, with its margin. Its bk-108 guards read it only in a write of
-- supplier_bills or supplier_bill_items, which an agency session cannot make either.
ALTER TABLE booking.trip_case_closures ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.trip_case_closures FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS trip_case_closures_back_office ON booking.trip_case_closures;
DROP POLICY IF EXISTS trip_case_closures_agency ON booking.trip_case_closures;  -- an earlier draft of this file had it
CREATE POLICY trip_case_closures_back_office ON booking.trip_case_closures
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));

ALTER TABLE booking.agency_invoice_reminder ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.agency_invoice_reminder FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS agency_invoice_reminder_back_office ON booking.agency_invoice_reminder;
CREATE POLICY agency_invoice_reminder_back_office ON booking.agency_invoice_reminder
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.supplier_request_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_request_links FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_request_links_back_office ON booking.supplier_request_links;
CREATE POLICY supplier_request_links_back_office ON booking.supplier_request_links
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.staff_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.staff_assignments FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS staff_assignments_back_office ON booking.staff_assignments;
CREATE POLICY staff_assignments_back_office ON booking.staff_assignments
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.ops_files ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.ops_files FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ops_files_back_office ON booking.ops_files;
CREATE POLICY ops_files_back_office ON booking.ops_files
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.supplier_bills ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_bills FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_bills_back_office ON booking.supplier_bills;
CREATE POLICY supplier_bills_back_office ON booking.supplier_bills
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.supplier_bill_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_bill_items FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_bill_items_back_office ON booking.supplier_bill_items;
CREATE POLICY supplier_bill_items_back_office ON booking.supplier_bill_items
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.supplier_payouts ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.supplier_payouts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS supplier_payouts_back_office ON booking.supplier_payouts;
CREATE POLICY supplier_payouts_back_office ON booking.supplier_payouts
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));
ALTER TABLE booking.departure_costs ENABLE ROW LEVEL SECURITY;
ALTER TABLE booking.departure_costs FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS departure_costs_back_office ON booking.departure_costs;
CREATE POLICY departure_costs_back_office ON booking.departure_costs
    AS PERMISSIVE FOR ALL TO booking, bk_owner
    USING ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL))
    WITH CHECK ((SELECT NULLIF(current_setting('app.agency_scope', true), '') IS NULL));

-- ── 3. Shared stock, counted over every agency ─────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.departure_seat_usage(p_departures UUID[], p_at TIMESTAMPTZ, p_exclude_hold UUID)
RETURNS TABLE (departure_id UUID, held INTEGER, sold INTEGER)
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
#variable_conflict use_column
DECLARE
    v_scope TEXT := current_setting('app.agency_scope', true);
BEGIN
    PERFORM set_config('app.agency_scope', '', true);
    RETURN QUERY
    SELECT l.departure_id,
           coalesce(sum(l.seats) FILTER (
               WHERE h.status = 'active' AND h.expires_at > coalesce(p_at, now())), 0)::int,
           coalesce(sum(l.seats) FILTER (
               WHERE h.status = 'confirmed' AND l.status NOT IN ('declined', 'cancelled')), 0)::int
      FROM booking.b2b_hold_lines l
      JOIN booking.b2b_holds h ON h.id = l.hold_id
     WHERE l.departure_id = ANY(p_departures) AND (p_exclude_hold IS NULL OR h.id <> p_exclude_hold)
     GROUP BY l.departure_id;
    PERFORM set_config('app.agency_scope', coalesce(v_scope, ''), true);
END $$;

CREATE OR REPLACE FUNCTION booking.departure_allotment_usage(p_departures UUID[], p_at TIMESTAMPTZ)
RETURNS TABLE (departure_id UUID, partner_id UUID, seats INTEGER, release_days_before INTEGER, used INTEGER)
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
#variable_conflict use_column
DECLARE
    v_scope TEXT := current_setting('app.agency_scope', true);
    v_own   UUID;
BEGIN
    SELECT p.id INTO v_own FROM booking.b2b_partners p
     WHERE p.tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid;
    PERFORM set_config('app.agency_scope', '', true);
    RETURN QUERY
    SELECT a.departure_id,
           CASE WHEN coalesce(v_scope, '') = '' OR a.partner_id = v_own THEN a.partner_id END,
           a.seats::int, a.release_days_before::int,
           coalesce((
               SELECT sum(hl.seats) FROM booking.b2b_hold_lines hl JOIN booking.b2b_holds hh ON hh.id = hl.hold_id
                WHERE hl.departure_id = a.departure_id AND hh.partner_id = a.partner_id
                  AND ((hh.status = 'active' AND hh.expires_at > coalesce(p_at, now()))
                       OR (hh.status = 'confirmed' AND hl.status NOT IN ('declined', 'cancelled')))), 0)::int
      FROM booking.departure_allotments a
     WHERE a.departure_id = ANY(p_departures) AND a.approved_at IS NOT NULL AND a.ended_at IS NULL
       AND a.released_at IS NULL;
    PERFORM set_config('app.agency_scope', coalesce(v_scope, ''), true);
END $$;

CREATE OR REPLACE FUNCTION booking.supply_rooms_booked(p_ids UUID[], p_from DATE, p_to DATE)
RETURNS TABLE (id UUID, supplier_id UUID, day DATE, used INTEGER)
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
#variable_conflict use_column
DECLARE
    v_scope TEXT := current_setting('app.agency_scope', true);
BEGIN
    PERFORM set_config('app.agency_scope', '', true);
    RETURN QUERY
    SELECT b.hotel_room_type_id, b.supplier_id, d.night::date AS day,
           sum(greatest(coalesce(b.quantity, 1), 1))::int AS used
    FROM booking.supplier_bookings b
    CROSS JOIN LATERAL generate_series(
        b.service_date::timestamp, (b.service_date + greatest(coalesce(b.nights, 1), 1) - 1)::timestamp, interval '1 day'
    ) AS d(night)
    WHERE b.hotel_room_type_id = ANY(p_ids) AND b.status IN ('requested', 'confirmed')
      AND b.service_date <= p_to AND b.service_date + greatest(coalesce(b.nights, 1), 1) - 1 >= p_from
      -- A booking of a line held from an allotment: supply_rooms_held counts the line, not the booking.
      AND NOT EXISTS (
          SELECT 1 FROM booking.trip_case_version_itinerary i
          JOIN booking.trip_case_versions v ON v.id = i.trip_case_version_id
          JOIN booking.b2b_holds h ON h.trip_case_id = v.trip_case_id
          JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.line_no = i.position
          WHERE i.id = b.version_item_id AND l.held_as = 'available' AND l.status = 'confirmed')
    GROUP BY 1, 2, 3;
    PERFORM set_config('app.agency_scope', coalesce(v_scope, ''), true);
END $$;

CREATE OR REPLACE FUNCTION booking.supply_rooms_held(p_ids UUID[], p_from DATE, p_to DATE, p_exclude_hold UUID)
RETURNS TABLE (id UUID, supplier_id UUID, day DATE, used INTEGER)
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
#variable_conflict use_column
DECLARE
    v_scope TEXT := current_setting('app.agency_scope', true);
BEGIN
    PERFORM set_config('app.agency_scope', '', true);
    RETURN QUERY
    WITH held AS (
        SELECT substr(q.component_id, 4)::uuid AS room_type_id, k.supplier_id, q.service_date,
               greatest(coalesce(q.nights, 1), 1) AS nights,
               CASE WHEN jsonb_array_length(q.rooms) > 0
                   THEN (SELECT sum(greatest(coalesce((e ->> 'count')::int, 1), 1))
                           FROM jsonb_array_elements(q.rooms) e)
                   ELSE (q.pax_adult + q.pax_child + 1) / 2 END AS rooms
        FROM booking.b2b_hold_lines l
        JOIN booking.b2b_holds h ON h.id = l.hold_id
        JOIN booking.b2b_quote_lines q ON q.quote_id = h.quote_id AND q.line_no = l.line_no
        JOIN booking.supplier_rates x ON x.id = q.supplier_rate_ids[1]
        JOIN booking.supplier_contracts k ON k.id = x.supplier_contract_id
        WHERE l.held_as = 'available' AND q.component_id LIKE 'rt:%'
          AND ((h.status = 'active' AND h.expires_at > now() AND l.status = 'available')
               OR (h.status = 'confirmed' AND l.status = 'confirmed'))
          AND h.id IS DISTINCT FROM p_exclude_hold
          AND q.service_date <= p_to AND q.service_date + greatest(coalesce(q.nights, 1), 1) - 1 >= p_from
    )
    SELECT held.room_type_id, held.supplier_id, d.night::date AS day,
           sum(held.rooms)::int AS used
    FROM held
    CROSS JOIN LATERAL generate_series(
        held.service_date::timestamp, (held.service_date + held.nights - 1)::timestamp, interval '1 day'
    ) AS d(night)
    WHERE held.room_type_id = ANY(p_ids)
    GROUP BY 1, 2, 3;
    PERFORM set_config('app.agency_scope', coalesce(v_scope, ''), true);
END $$;

CREATE OR REPLACE FUNCTION booking.supply_seats_booked(p_ids UUID[], p_from DATE, p_to DATE)
RETURNS TABLE (id UUID, supplier_id UUID, day DATE, used INTEGER)
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
#variable_conflict use_column
DECLARE
    v_scope TEXT := current_setting('app.agency_scope', true);
BEGIN
    PERFORM set_config('app.agency_scope', '', true);
    RETURN QUERY
    SELECT b.service_id, b.supplier_id, b.service_date AS day,
           sum(greatest(coalesce(b.pax, 1), 1))::int AS used
    FROM booking.supplier_bookings b
    WHERE b.service_id = ANY(p_ids) AND b.status IN ('requested', 'confirmed')
      AND b.service_date BETWEEN p_from AND p_to
    GROUP BY 1, 2, 3;
    PERFORM set_config('app.agency_scope', coalesce(v_scope, ''), true);
END $$;

REVOKE ALL ON FUNCTION booking.departure_seat_usage(uuid[], timestamptz, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.departure_seat_usage(uuid[], timestamptz, uuid) TO booking;
REVOKE ALL ON FUNCTION booking.departure_allotment_usage(uuid[], timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.departure_allotment_usage(uuid[], timestamptz) TO booking;
REVOKE ALL ON FUNCTION booking.supply_rooms_booked(uuid[], date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.supply_rooms_booked(uuid[], date, date) TO booking;
REVOKE ALL ON FUNCTION booking.supply_rooms_held(uuid[], date, date, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.supply_rooms_held(uuid[], date, date, uuid) TO booking;
REVOKE ALL ON FUNCTION booking.supply_seats_booked(uuid[], date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION booking.supply_seats_booked(uuid[], date, date) TO booking;

COMMENT ON FUNCTION booking.departure_seat_usage(uuid[], timestamptz, uuid) IS
    'bk-111 (AA-1479): seats held and sold per departure over every agency (totals only), also for an agency session.';
COMMENT ON FUNCTION booking.departure_allotment_usage(uuid[], timestamptz) IS
    'bk-111 (AA-1479): allotments in force per departure with their use; partner_id is NULL for another agency''s when the session acts for an agency.';
COMMENT ON FUNCTION booking.supply_rooms_booked(uuid[], date, date) IS
    'bk-111 (AA-1479): rooms booked per room type, supplier and night over every agency (totals only).';
COMMENT ON FUNCTION booking.supply_rooms_held(uuid[], date, date, uuid) IS
    'bk-111 (AA-1479): rooms held from an allotment per room type, supplier and night over every agency (totals only).';
COMMENT ON FUNCTION booking.supply_seats_booked(uuid[], date, date) IS
    'bk-111 (AA-1479): seats booked per service, supplier and day over every agency (totals only).';

DO $$
DECLARE
    v_bad TEXT;
BEGIN
    SELECT string_agg(t.name, ', ') INTO v_bad
      FROM unnest(ARRAY[
        'b2b_quotes', 'b2b_holds', 'b2b_cancellations', 'b2b_line_reductions', 'b2b_amendments',
        'b2b_final_quotes', 'supplier_requests', 'outbox', 'b2b_desk_bookings', 'departure_allotments',
        'departure_fees', 'partner_rate_cards', 'partner_assortment_rules', 'partner_dmc_display',
        'partner_hotel_display', 'trip_cases', 'agency_invoice', 'billing_terms', 'trip_plan_billing_terms',
        'cancellation_policies', 'b2b_quote_lines', 'b2b_quote_line_parts', 'b2b_hold_lines',
        'supplier_request_items', 'supplier_cancel_requests', 'b2b_cancel_adjustments', 'supplier_bookings',
        'trip_case_versions', 'trip_case_version_itinerary', 'version_item_costs', 'trip_case_checks',
        'trip_case_status_history', 'trip_case_countries', 'trip_case_legs', 'agency_invoice_line',
        'agency_payment', 'trip_case_closures', 'trip_case_part_waivers', 'partner_price_approvals',
        'agency_invoice_reminder', 'supplier_request_links', 'staff_assignments', 'ops_files',
        'supplier_bills', 'supplier_bill_items', 'supplier_payouts', 'departure_costs'
      ]) AS t(name)
      JOIN pg_catalog.pg_class c ON c.oid = ('booking.' || t.name)::regclass
     WHERE NOT (c.relrowsecurity AND c.relforcerowsecurity)
        OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policy p
                        WHERE p.polrelid = c.oid AND p.polname = t.name || '_back_office');
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'bk-111: row level security is not enabled, forced and with its policy on %', v_bad;
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-111', now(), 'AA-1479 agency row level security: 47 tables ENABLE + FORCE with <table>_back_office (no app.agency_scope: every row) and <table>_agency (scope + app.tenant_id: own rows), shared stock counted by departure_seat_usage, departure_allotment_usage, supply_rooms_booked, supply_rooms_held, supply_seats_booked')
ON CONFLICT (version) DO NOTHING;

COMMIT;
