-- Migration bk-108: AA-1364 (S321) — case close and settlement (step 10 of the B2B flow): a completed trip case is
-- closed once every supplier bill of it is paid, and the close keeps the final margin.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: a case becomes `completed` by date alone; nothing checked that the suppliers were paid and the agency's money
-- was in, and the realised margin was only ever a live estimate (booking.v_case_profit) that moves with every later
-- bill. Closing settles the case: the money is counted once, from stored rows, and kept.
--
-- What:
--   1. booking.trip_case_closures (new, append-only): one row per closed case (the primary key makes a case close
--      once): the case currency, what the agency paid AA for the booking (`received`, the lines of its paid
--      invoices, before tax), what AA paid its suppliers (`supplier_cost`, the case's paid bills), the case's share of
--      departure costs (`shared_cost`), the margin (= received - supplier_cost - shared_cost, a CHECK), the FX basis
--      used to bring other currencies into the case currency (`fx_basis`: the rate per USD of each currency, its date
--      and where it came from, and every bill and invoice counted), who closed it and when. Role booking: SELECT and
--      INSERT only (a closure is final: no UPDATE, no DELETE).
--   2. booking.supplier_bills: a guard trigger refuses a new bill on a closed case, and a change of the status,
--      amount, currency or trip case of a bill of a closed case (a voided payout would step a paid bill back), so the
--      stored margin stays the money that moved. A bill belongs to a closed case by its trip case or, for a bill
--      without one, by a line on a booking of that case. Notes and other columns stay editable (erasure redacts
--      notes). booking.supplier_bill_items: a guard trigger refuses a new line on a booking of a closed case.
--   3. Register bk-108.
--
-- Class: contract (root ADR 0017 d3): a REVOKE on the new table and triggers on existing ones. MIG-4: shipped alone
-- in a migration-only PR, applied on Dev by Infra Migration Apply once every job table is idle (root ADR 0017a), then
-- the AA-1364 code PR raises readiness to it. The running code reads and writes none of it; no closure row exists
-- before the code PR, so the bill guard never fires.
-- DM-6.1: no personal data (ids, amounts, currencies, rates, staff actor ids); the amounts and the FX basis are
-- conf:commercial. DM-7.1: the table has its retention row in the root data standards (kept with its trip case, the
-- accounting exception of the agency's money records).
-- Locks: SHARE ROW EXCLUSIVE on booking.trip_cases for the FK and on booking.supplier_bills and
-- booking.supplier_bill_items for the triggers, for the length of this file; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, CREATE OR REPLACE, DROP TRIGGER IF EXISTS +
-- CREATE, repeatable grants and revokes, ON CONFLICT DO NOTHING.
-- Number: bk-108 (bk-107 is the last on main). If it moves, renumber: file name, this header, the guard, the
-- registration, backend/app/db.py of the code PR and the tests that name it (git grep '108_' and 'bk-108').
-- Undo (a later bk- file, after the code is reverted): DROP TRIGGER supplier_bills_closed_case_guard ON
-- booking.supplier_bills, DROP FUNCTION booking.supplier_bills_closed_case_guard(), the same for
-- supplier_bill_items_closed_case_guard ON booking.supplier_bill_items, DROP TABLE
-- booking.trip_case_closures, DELETE the bk-108 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-108: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.trip_cases') IS NULL OR to_regclass('booking.supplier_bills') IS NULL THEN
        RAISE EXCEPTION 'bk-108: needs bk-003 (trip cases) and bk-030 (supplier bills) first';
    END IF;
END $$;

-- ── 1. The closure of a trip case ───────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.trip_case_closures (
    trip_case_id   UUID PRIMARY KEY REFERENCES booking.trip_cases (id),
    currency       CHAR(3) NOT NULL,
    received       NUMERIC(14, 2) NOT NULL,
    supplier_cost  NUMERIC(14, 2) NOT NULL,
    shared_cost    NUMERIC(14, 2) NOT NULL DEFAULT 0,
    margin         NUMERIC(14, 2) NOT NULL,
    fx_basis       JSONB NOT NULL,
    closed_by      TEXT NOT NULL,
    closed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT trip_case_closures_currency_chk CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT trip_case_closures_money_chk CHECK (
        received >= 0 AND supplier_cost >= 0 AND shared_cost >= 0
        AND margin = received - supplier_cost - shared_cost),
    CONSTRAINT trip_case_closures_basis_chk CHECK (jsonb_typeof(fx_basis) = 'object'),
    CONSTRAINT trip_case_closures_actor_chk CHECK (length(btrim(closed_by)) BETWEEN 1 AND 128)
);

CREATE INDEX IF NOT EXISTS trip_case_closures_closed_at_idx ON booking.trip_case_closures (closed_at DESC);

COMMENT ON TABLE booking.trip_case_closures IS
    'bk-108 (AA-1364): one row per closed (settled) trip case: the final margin in the case currency from stored '
    'money (paid agency invoice lines of the booking, paid supplier bills of the case, the share of departure costs) '
    'and the FX basis used. Append-only: role booking has SELECT and INSERT only. Staff only, never in booking.b2b.v1.';
COMMENT ON COLUMN booking.trip_case_closures.received IS
    'conf:commercial; what the agency paid AA for the booking: the lines (before tax) of its paid invoices that bill '
    'the case''s hold, in the case currency.';
COMMENT ON COLUMN booking.trip_case_closures.supplier_cost IS
    'conf:commercial; what AA paid its suppliers: the paid bills of the case, in the case currency.';
COMMENT ON COLUMN booking.trip_case_closures.shared_cost IS
    'conf:commercial; the case''s share of departure costs (booking.v_case_profit.shared_cost_usd), in the case currency.';
COMMENT ON COLUMN booking.trip_case_closures.margin IS
    'conf:commercial; received - supplier_cost - shared_cost (a CHECK).';
COMMENT ON COLUMN booking.trip_case_closures.fx_basis IS
    'conf:commercial; the rate per USD of each currency used (value, date, source: the bill''s snapshot, the quote''s '
    'locked rate or the approved rate in force) and every bill and invoice line counted, with its converted amount.';

GRANT SELECT, INSERT ON booking.trip_case_closures TO booking;
REVOKE UPDATE, DELETE, TRUNCATE ON booking.trip_case_closures FROM booking;

-- ── 2. A closed case keeps its supplier bills as they were paid ─────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION booking.supplier_bills_closed_case_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.trip_case_id IS NOT NULL
           AND EXISTS (SELECT 1 FROM booking.trip_case_closures c WHERE c.trip_case_id = NEW.trip_case_id) THEN
            RAISE EXCEPTION 'trip case %: it is closed, a new supplier bill is refused', NEW.trip_case_id
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    -- A bill belongs to a closed case through its own trip case or, for a bill without one (one supplier bill can
    -- cover bookings of several cases), through a line on a supplier booking of that case: the close counted it.
    IF (NEW.status, NEW.amount, NEW.currency, NEW.trip_case_id)
       IS DISTINCT FROM (OLD.status, OLD.amount, OLD.currency, OLD.trip_case_id)
       AND (EXISTS (SELECT 1 FROM booking.trip_case_closures c
                     WHERE c.trip_case_id IN (OLD.trip_case_id, NEW.trip_case_id))
            OR EXISTS (SELECT 1 FROM booking.supplier_bill_items it
                         JOIN booking.supplier_bookings sb ON sb.id = it.supplier_booking_id
                         JOIN booking.trip_case_closures c ON c.trip_case_id = sb.trip_case_id
                        WHERE it.bill_id = OLD.id)) THEN
        RAISE EXCEPTION 'supplier bill %: its trip case is closed, the bill stays as it was paid', OLD.code
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;
COMMENT ON FUNCTION booking.supplier_bills_closed_case_guard() IS
    'bk-108 (AA-1364): no new bill on a closed trip case, and no change of the status, amount, currency or trip '
    'case of a bill of a closed case, by its trip case or by a line on a booking of that case (the stored margin '
    'stays the money that moved).';

GRANT EXECUTE ON FUNCTION booking.supplier_bills_closed_case_guard() TO booking;

DROP TRIGGER IF EXISTS supplier_bills_closed_case_guard ON booking.supplier_bills;
CREATE TRIGGER supplier_bills_closed_case_guard
    BEFORE INSERT OR UPDATE ON booking.supplier_bills
    FOR EACH ROW EXECUTE FUNCTION booking.supplier_bills_closed_case_guard();

-- A new bill line on a supplier booking of a closed case is refused too (a bill without a trip case is not caught by
-- the bill guard above). The case row is locked first (KEY SHARE, against the close's FOR UPDATE), so a line racing
-- a close either waits and then sees the closure, or commits first and the close sees its bill (still open: blocked).
CREATE OR REPLACE FUNCTION booking.supplier_bill_items_closed_case_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_case UUID;
BEGIN
    SELECT sb.trip_case_id INTO v_case FROM booking.supplier_bookings sb WHERE sb.id = NEW.supplier_booking_id;
    IF v_case IS NULL THEN
        RETURN NEW;
    END IF;
    PERFORM 1 FROM booking.trip_cases tc WHERE tc.id = v_case FOR KEY SHARE;
    IF EXISTS (SELECT 1 FROM booking.trip_case_closures c WHERE c.trip_case_id = v_case) THEN
        RAISE EXCEPTION 'trip case %: it is closed, a new supplier bill line on its booking is refused', v_case
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;
COMMENT ON FUNCTION booking.supplier_bill_items_closed_case_guard() IS
    'bk-108 (AA-1364): no new supplier bill line on a booking of a closed trip case (a bill without a trip case '
    'included); the case row is locked first, so a line racing a close is seen by one or refused by the other.';

GRANT EXECUTE ON FUNCTION booking.supplier_bill_items_closed_case_guard() TO booking;

DROP TRIGGER IF EXISTS supplier_bill_items_closed_case_guard ON booking.supplier_bill_items;
CREATE TRIGGER supplier_bill_items_closed_case_guard
    BEFORE INSERT ON booking.supplier_bill_items
    FOR EACH ROW EXECUTE FUNCTION booking.supplier_bill_items_closed_case_guard();

-- ── 3. Post-check ───────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF has_table_privilege('booking', 'booking.trip_case_closures', 'UPDATE')
       OR has_table_privilege('booking', 'booking.trip_case_closures', 'DELETE') THEN
        RAISE EXCEPTION 'bk-108: role booking must not update or delete a closure';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-108', now(), 'AA-1364: trip_case_closures (case close and settlement), closed-case supplier bill guard')
ON CONFLICT (version) DO NOTHING;

COMMIT;
