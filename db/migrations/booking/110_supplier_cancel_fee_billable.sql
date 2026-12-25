-- Migration bk-110: AA-1364 (S322) — a supplier's cancellation fee can be billed: a supplier bill line may name a
-- cancelled supplier booking that has a recorded cancellation fee.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: a completed trip does not close while a supplier booking AA owes money for has no supplier bill, and a
-- cancelled booking with a fee is one of them. The supplier bills its fee after the cancel, but the bk-045 line guard
-- took a line on a `confirmed` booking only, so that bill could never be matched and the trip could never close.
--
-- What:
--   1. booking.supplier_bill_items_guard() (replaced, the bk-045 body with one condition changed): a line names a
--      `confirmed` booking, or a `cancelled` one with supplier_cancel_fee above 0. A cancelled booking without a fee
--      (or with 0) and every other status stay refused. Every other rule of the function is unchanged: the bill is
--      received and locked, a line is never updated, maker-checker, the supplier, the trip case, the departure and
--      DM-6.8. The trigger itself is not touched.
--   2. Register bk-110.
--
-- Class: contract (root ADR 0017 d3: it replaces the guard of an existing table). MIG-4: shipped alone in a
-- migration-only PR, applied on Dev, then the AA-1364 code PR raises readiness to it. The running code lists confirmed
-- bookings only, so it never sends such a line from the staff page.
-- DM-6.1: no personal data. DM-7.1: no new table.
-- Locks: none on a table (CREATE OR REPLACE FUNCTION is catalog only); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file in order): CREATE OR REPLACE, ON CONFLICT DO NOTHING.
-- Number: bk-110 (bk-109 is the last on main). If it moves, renumber: file name, this header, the guard, the
-- registration, backend/app/db.py of the code PR and the tests that name it (git grep '110_' and 'bk-110').
-- Undo (a later bk- file, after the code is reverted): CREATE OR REPLACE the bk-045 body of the function, DELETE the
-- bk-110 row of shared.schema_versions. Lines already on cancelled bookings stay (the guard fires on a change only).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-110: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regprocedure('booking.supplier_bill_items_guard()') IS NULL
       OR NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('booking.supplier_bookings')
                         AND attname = 'supplier_cancel_fee' AND NOT attisdropped) THEN
        RAISE EXCEPTION 'bk-110: needs bk-045 (the bill line guard) and supplier_bookings.supplier_cancel_fee first';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION booking.supplier_bill_items_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    v_bill      booking.supplier_bills%ROWTYPE;
    v_booking   RECORD;
BEGIN
    -- Lock the bill first: a line change racing an approve waits for it and then sees the bill approved.
    SELECT * INTO v_bill FROM booking.supplier_bills
     WHERE id = CASE WHEN TG_OP = 'DELETE' THEN OLD.bill_id ELSE NEW.bill_id END FOR UPDATE;
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'a supplier bill line is never updated; delete it and add it again while the bill is received'
            USING ERRCODE = 'check_violation';
    END IF;
    IF v_bill.status IS DISTINCT FROM 'received' THEN
        RAISE EXCEPTION 'supplier bill % is %: its lines are fixed', v_bill.code, coalesce(v_bill.status, 'missing')
            USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    -- Maker-checker: the person adding a line is the bill's last editor (the app marks the bill first), so whoever
    -- changes the lines can never approve them.
    IF NEW.created_by IS NULL OR NEW.created_by IS DISTINCT FROM v_bill.facts_edited_by THEN
        RAISE EXCEPTION 'supplier bill %: a line is added by the person editing the bill (set facts_edited_by first)',
            v_bill.code USING ERRCODE = 'check_violation';
    END IF;
    SELECT sb.code, sb.status, sb.supplier_id, sb.trip_case_id, sb.departure_id, sb.supplier_cancel_fee, tc.channel
      INTO v_booking
      FROM booking.supplier_bookings sb LEFT JOIN booking.trip_cases tc ON tc.id = sb.trip_case_id
     WHERE sb.id = NEW.supplier_booking_id;
    -- bk-110: AA owes a supplier for a confirmed booking (its net) or for a cancelled one with a recorded fee.
    IF v_booking.status IS DISTINCT FROM 'confirmed'
       AND NOT (v_booking.status IS NOT DISTINCT FROM 'cancelled' AND coalesce(v_booking.supplier_cancel_fee, 0) > 0)
    THEN
        RAISE EXCEPTION
            'supplier booking % is %: a bill line names a confirmed booking or a cancelled one with a cancellation fee',
            coalesce(v_booking.code, NEW.supplier_booking_id::text), coalesce(v_booking.status, 'missing')
            USING ERRCODE = 'check_violation';
    END IF;
    IF v_booking.supplier_id <> v_bill.supplier_id THEN
        RAISE EXCEPTION 'supplier booking % is with another supplier than bill %', v_booking.code, v_bill.code
            USING ERRCODE = 'check_violation';
    END IF;
    IF v_bill.trip_case_id IS NOT NULL AND v_booking.trip_case_id IS DISTINCT FROM v_bill.trip_case_id THEN
        RAISE EXCEPTION 'supplier booking % is of another trip case than bill %', v_booking.code, v_bill.code
            USING ERRCODE = 'check_violation';
    END IF;
    IF v_bill.departure_id IS NOT NULL AND v_booking.departure_id IS DISTINCT FROM v_bill.departure_id THEN
        RAISE EXCEPTION 'supplier booking % is not a shared cost of the departure of bill %', v_booking.code, v_bill.code
            USING ERRCODE = 'check_violation';
    END IF;
    -- DM-6.8: a bill with a document (it names guests) never covers a B2B booking.
    IF v_booking.channel = 'b2b' AND EXISTS (
        SELECT 1 FROM booking.ops_files f
         WHERE f.entity_type = 'supplier_bill' AND f.entity_id = v_bill.id AND f.status = 'active'
    ) THEN
        RAISE EXCEPTION 'supplier bill % has a document; it cannot cover the B2B booking % (DM-6.8)', v_bill.code,
            v_booking.code USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

COMMENT ON FUNCTION booking.supplier_bill_items_guard() IS
    'bk-030 (AA-682 S4) + bk-045 (AA-1074) + bk-110 (AA-1364): lines change (insert / delete, never update) only while the bill is received, after locking the bill row; a line is added by the bill''s facts_edited_by (maker-checker); a line names a confirmed booking, or a cancelled one with a cancellation fee above 0, of the bill''s supplier (and of its case or departure); a bill with a document never covers a B2B booking (DM-6.8).';

GRANT EXECUTE ON FUNCTION booking.supplier_bill_items_guard() TO booking;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-110', now(), 'AA-1364: a supplier bill line may name a cancelled booking with a cancellation fee')
ON CONFLICT (version) DO NOTHING;

COMMIT;
