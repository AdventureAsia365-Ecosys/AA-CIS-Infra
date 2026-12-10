-- Migration bk-094: AA-1363 (S310; B2B booking pipeline slice 7, PR-33 steps 8 and 9, S302 gap analysis 2.3) — the
-- pre-travel hard gates: what still blocks a sold trip (its open lines), the supplier reconfirmation before travel and
-- the two day counts of these gates.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/094_pretravel_gates.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why (gap analysis 2.3, "the gate exists but leaks"): the pre_departure gate reads the supply state, and the supply
-- state does not count (a) an agency line still on the B2B desk (on_request: AA has not answered the agency) nor (b) a
-- sold tour line with no components (sold before tours were split, or at a hand price whose operating DMC has no
-- booking yet): such a case reads "none" and passes. After pre_departure the on_trip gate checks the date only, so a
-- booking re-requested, declined or added later never stops the trip. And there is no T-7 reconfirmation.
--
-- What:
--   1. booking.supplier_bookings: reconfirmed_at (timestamptz) and reconfirmed_by (the staff member's id, as
--      confirmed_by): the supplier said again, close to travel, that the booking stands (PR-33 step 9). CHECK
--      supplier_bookings_reconfirmed_chk: both or neither, a 1..128 character id. Trigger
--      supplier_bookings_reconfirm_guard (BEFORE INSERT OR UPDATE): a new booking is never reconfirmed; only a booking
--      that stays confirmed is reconfirmed, never before its confirmation, and never cleared by hand; a re-request
--      (confirmed -> requested, a change with the supplier) clears it, since the supplier confirms again.
--   2. booking.v_trip_case_supply_blockers (new view, read-only to the app): one row per thing that keeps a sold trip
--      from being ready, kind:
--        desk_open        an agency line of the confirmed hold still on_request (AA has not answered the agency);
--        tour_no_parts    a confirmed tour line (no departure) with no components and no confirmed supplier booking
--                         of its own itinerary item (the version item at the line's position: the whole-tour booking
--                         of a hand-priced tour, or one staff add for a tour sold before the split);
--        booking_waiting  a supplier booking still pending or requested;
--        item_not_booked  a room or service of the approved version not booked and with no live booking (the items
--                         the supply state counts);
--        part_not_booked  a sold tour component (no departure, not waived) with no live booking.
--      Columns: trip_case_id, kind, ref (line ref, booking code, item / line position), label (short staff text:
--      the component kind, the booking's description, the item's title), service_date (null when unknown).
--   3. booking.v_trip_case_supply_state REPLACED (same columns, so an older file's replay still replaces it): the
--      state is "confirming" (never "none" or "booked") while the case has a desk_open or tour_no_parts blocker.
--      Every reader of the state (the lifecycle job, the case page badge, the readiness board, the pre_departure
--      guard) now sees these lines as not ready; the lines themselves are read from the blockers view.
--   4. booking.trip_cases_post_sale_guard() REPLACED (bk-076 body): pre_departure AND on_trip need the supply state
--      "booked" or "none" and refuse with the blocking lines named (at most 10, kind and ref); on_trip and completed
--      keep their date rules. The reconfirmation day count is a policy value: the app's lifecycle job checks it (the
--      database has no reader of policy values), the database checks the supply.
--   5. Two pricing policy parameters (Pricing > Policy, section operations, approver group pricing), version 1 made by
--      the migration ('seed:bk-094'), submitted and approved by another actor, in force from 2026-01-01:
--        supplier_reconfirm_days   7  (days) a trip goes on_trip only when every confirmed supplier booking of its
--                                     travel window was confirmed or reconfirmed at most this many days before the
--                                     start date (PR-33 step 9, T-7);
--        open_lines_alert_days    14  (days) the daily job bk_open_lines_alert tells staff about a trip starting
--                                     within this many days that still has open lines.
--      Key, type, bounds and group: backend/app/pricing/policy_params_ops.py.
--   6. Register bk-094.
--
-- Class: contract (root ADR 0017 d3): columns, a CHECK and a trigger on an existing table, a replaced view and
-- function, config rows. MIG-4: shipped alone in a migration-only PR, applied on Dev by Infra Migration Apply once every
-- job table is idle (root ADR 0017a), then the AA-1363 code PR raises readiness to bk-094.
-- Before the code PR: the running code never writes the new columns (the guard leaves them alone), reads the state
-- view's columns by name (unchanged) and does not know the two keys (app.pricing.policy_values
-- ignores a key the code does not know). Behaviour change at apply, by design: a case with an open desk line or a
-- part-less tour line no longer reaches pre_departure (the lifecycle job reports it blocked "not_booked" and notifies
-- staff), and a case in pre_departure whose supply reopened is refused at on_trip ("refused" in the job result).
-- DM-6.1: reconfirmed_by is a staff id (like confirmed_by), no traveller data; the view's labels are staff text of the
-- case (booking description, itinerary title). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.supplier_bookings (two nullable columns without a default, a CHECK
-- validated over a handful of rows, a trigger), on the two views and the guard function; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP ... IF EXISTS + ADD,
-- CREATE OR REPLACE, ON CONFLICT DO NOTHING.
-- Number: main max + 1 (bk-093 on main). If it moves, renumber: file name, this header, the guard, the registration,
-- the ids (…b94000…) and the tests that name it (git grep '094_' and 'bk-094').
-- Undo (a later bk- file, after the code is reverted): restore the bk-076 guard body and the bk-065 view body, DROP
-- VIEW v_trip_case_supply_blockers, DROP TRIGGER supplier_bookings_reconfirm_guard, DROP FUNCTION
-- booking.supplier_bookings_reconfirm_guard(), DROP the CHECK and the two columns, DELETE the seed:bk-094 events, then
-- the versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-094: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.v_trip_case_supply_state') IS NULL OR to_regclass('booking.pricing_policy') IS NULL
       OR to_regclass('booking.b2b_quote_line_parts') IS NULL THEN
        RAISE EXCEPTION 'bk-094: needs bk-065 (tour components, supply state) and bk-050 (pricing policy) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-094' AND description NOT LIKE 'AA-1363:%') THEN
        RAISE EXCEPTION 'bk-094: the key bk-094 is already held by another migration (not AA-1363): renumber one';
    END IF;
END $$;

-- ── 1. Reconfirmation of a supplier booking ─────────────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_bookings ADD COLUMN IF NOT EXISTS reconfirmed_at timestamptz;
ALTER TABLE booking.supplier_bookings ADD COLUMN IF NOT EXISTS reconfirmed_by text;

ALTER TABLE booking.supplier_bookings DROP CONSTRAINT IF EXISTS supplier_bookings_reconfirmed_chk;
ALTER TABLE booking.supplier_bookings ADD CONSTRAINT supplier_bookings_reconfirmed_chk CHECK (
    (reconfirmed_at IS NULL) = (reconfirmed_by IS NULL)
    AND (reconfirmed_by IS NULL OR length(btrim(reconfirmed_by)) BETWEEN 1 AND 128)
);

COMMENT ON COLUMN booking.supplier_bookings.reconfirmed_at IS
    'bk-094 (AA-1363, PR-33 step 9): when staff recorded that the supplier reconfirmed this confirmed booking close to travel; cleared by a re-request. The on_trip gate needs it (or the confirmation) within supplier_reconfirm_days of the start date.';
COMMENT ON COLUMN booking.supplier_bookings.reconfirmed_by IS
    'bk-094 (AA-1363): the staff member (cis_user_id, as confirmed_by) who recorded the reconfirmation.';

CREATE OR REPLACE FUNCTION booking.supplier_bookings_reconfirm_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $fn$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.reconfirmed_at IS NOT NULL THEN
            RAISE EXCEPTION 'a new supplier booking is not reconfirmed yet' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    -- A re-request is a change with the supplier: its next confirmation stands for a new reconfirmation.
    IF OLD.status = 'confirmed' AND NEW.status = 'requested' THEN
        NEW.reconfirmed_at := NULL;
        NEW.reconfirmed_by := NULL;
        RETURN NEW;
    END IF;
    IF (NEW.reconfirmed_at, NEW.reconfirmed_by) IS DISTINCT FROM (OLD.reconfirmed_at, OLD.reconfirmed_by) THEN
        IF NEW.reconfirmed_at IS NULL OR OLD.status <> 'confirmed' OR NEW.status <> 'confirmed'
           OR NEW.reconfirmed_at < NEW.confirmed_at THEN
            RAISE EXCEPTION 'supplier booking %: only a confirmed booking is reconfirmed, after its confirmation',
                OLD.code USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    RETURN NEW;
END
$fn$;

COMMENT ON FUNCTION booking.supplier_bookings_reconfirm_guard() IS
    'bk-094 (AA-1363): a new booking is not reconfirmed; only a booking that stays confirmed is reconfirmed, never before its confirmation and never cleared by hand; a re-request clears the reconfirmation.';

GRANT EXECUTE ON FUNCTION booking.supplier_bookings_reconfirm_guard() TO booking;

DROP TRIGGER IF EXISTS supplier_bookings_reconfirm_guard ON booking.supplier_bookings;
CREATE TRIGGER supplier_bookings_reconfirm_guard
    BEFORE INSERT OR UPDATE ON booking.supplier_bookings
    FOR EACH ROW EXECUTE FUNCTION booking.supplier_bookings_reconfirm_guard();

-- ── 2. What still blocks a sold trip ────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE VIEW booking.v_trip_case_supply_blockers AS
SELECT h.trip_case_id, 'desk_open'::text AS kind, l.line_ref AS ref, ql.component_kind AS label,
       ql.service_date
  FROM booking.b2b_holds h
  JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.status = 'on_request'
  JOIN booking.b2b_quote_lines ql ON ql.quote_id = h.quote_id AND ql.line_no = l.line_no
 WHERE h.status = 'confirmed'
UNION ALL
SELECT h.trip_case_id, 'tour_no_parts'::text, l.line_ref, ql.component_kind, ql.service_date
  FROM booking.b2b_holds h
  JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.status = 'confirmed'
  JOIN booking.b2b_quote_lines ql ON ql.quote_id = h.quote_id AND ql.line_no = l.line_no
                                 AND ql.component_kind = 'trip_plan' AND ql.departure_id IS NULL
 WHERE h.status = 'confirmed'
   AND NOT EXISTS (SELECT 1 FROM booking.b2b_quote_line_parts qp
                    WHERE qp.quote_id = ql.quote_id AND qp.line_no = ql.line_no)
   AND NOT EXISTS (
       SELECT 1
         FROM booking.trip_case_versions v
         JOIN booking.trip_case_version_itinerary i ON i.trip_case_version_id = v.id AND i.position = l.line_no
         JOIN booking.supplier_bookings b ON b.version_item_id = i.id AND b.status = 'confirmed'
        WHERE v.trip_case_id = h.trip_case_id AND v.is_approved AND v.deleted_at IS NULL)
UNION ALL
SELECT b.trip_case_id, 'booking_waiting'::text, b.code, left(b.item_description, 200), b.service_date
  FROM booking.supplier_bookings b
 WHERE b.trip_case_id IS NOT NULL AND b.status IN ('pending', 'requested')
UNION ALL
SELECT tc.id, 'item_not_booked'::text, i.position::text, left(i.title, 200),
       tc.start_date + (i.day_from - 1)
  FROM booking.trip_cases tc
  JOIN booking.trip_case_versions v ON v.trip_case_id = tc.id AND v.is_approved AND v.deleted_at IS NULL
  JOIN booking.trip_case_version_itinerary i ON i.trip_case_version_id = v.id
  LEFT JOIN booking.b2b_holds h ON tc.channel = 'b2b' AND h.trip_case_id = tc.id
  LEFT JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.line_no = i.position
 WHERE (i.hotel_room_type_id IS NOT NULL OR i.service_id IS NOT NULL)
   AND (l.status IS NULL OR l.status NOT IN ('declined', 'cancelled', 'confirmed'))
   AND NOT EXISTS (SELECT 1 FROM booking.supplier_bookings b
                    WHERE b.version_item_id = i.id AND b.status IN ('pending', 'requested', 'confirmed'))
UNION ALL
SELECT h.trip_case_id, 'part_not_booked'::text, l.line_ref || ' day ' || qp.day_no::text, ql.component_kind,
       qp.service_date
  FROM booking.b2b_holds h
  JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.status = 'confirmed'
  JOIN booking.b2b_quote_lines ql ON ql.quote_id = h.quote_id AND ql.line_no = l.line_no AND ql.departure_id IS NULL
  JOIN booking.b2b_quote_line_parts qp ON qp.quote_id = ql.quote_id AND qp.line_no = ql.line_no
 WHERE h.status = 'confirmed'
   AND NOT EXISTS (SELECT 1 FROM booking.trip_case_part_waivers w WHERE w.quote_part_id = qp.id)
   AND NOT EXISTS (SELECT 1 FROM booking.supplier_bookings b
                    WHERE b.quote_part_id = qp.id AND b.status IN ('pending', 'requested', 'confirmed'));

COMMENT ON VIEW booking.v_trip_case_supply_blockers IS
    'bk-094 (AA-1363): one row per thing that keeps a sold trip from being ready: desk_open (an agency line still on request), tour_no_parts (a confirmed tour line with no components and no confirmed booking of its itinerary item), booking_waiting (a pending / requested supplier booking), item_not_booked and part_not_booked (an approved room / service item or a sold tour component with no live booking). ref = line ref, booking code, item position or "<line> day <n>"; label = short staff text.';

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON booking.v_trip_case_supply_blockers FROM booking;
GRANT SELECT ON booking.v_trip_case_supply_blockers TO booking;

-- ── 3. The supply state counts the open lines ───────────────────────────────────────────────────────────────────

CREATE OR REPLACE VIEW booking.v_trip_case_supply_state AS
SELECT tc.id AS trip_case_id,
       (items.to_book + parts.to_book)::int AS items_to_book,
       (items.booked + parts.booked)::int AS items_booked,
       coalesce(sb.live, 0)::int AS live,
       coalesce(sb.confirmed, 0)::int AS confirmed,
       coalesce(sb.waiting, 0)::int AS waiting,
       coalesce(sb.declined, 0)::int AS declined,
       CASE
           WHEN lines.open > 0 THEN 'confirming'
           WHEN coalesce(sb.live, 0) = 0 AND items.to_book + parts.to_book = 0 THEN 'none'
           WHEN coalesce(sb.live, 0) = coalesce(sb.confirmed, 0)
                AND items.booked + parts.booked = items.to_book + parts.to_book THEN 'booked'
           ELSE 'confirming'
       END AS state
FROM booking.trip_cases tc
CROSS JOIN LATERAL (
    SELECT count(*) AS to_book,
           count(*) FILTER (
               WHERE EXISTS (SELECT 1 FROM booking.supplier_bookings b
                              WHERE b.version_item_id = i.id AND b.status = 'confirmed')
                  OR l.status = 'confirmed') AS booked
      FROM booking.trip_case_versions v
      JOIN booking.trip_case_version_itinerary i ON i.trip_case_version_id = v.id
      LEFT JOIN booking.b2b_holds h ON tc.channel = 'b2b' AND h.trip_case_id = tc.id
      LEFT JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.line_no = i.position
     WHERE v.trip_case_id = tc.id AND v.is_approved AND v.deleted_at IS NULL
       AND (i.hotel_room_type_id IS NOT NULL OR i.service_id IS NOT NULL)
       AND (l.status IS NULL OR l.status NOT IN ('declined', 'cancelled'))
) items
CROSS JOIN LATERAL (
    SELECT count(*) AS to_book,
           count(*) FILTER (
               WHERE EXISTS (SELECT 1 FROM booking.supplier_bookings b
                              WHERE b.quote_part_id = qp.id AND b.status = 'confirmed')) AS booked
      FROM booking.b2b_holds h
      JOIN booking.b2b_hold_lines l ON l.hold_id = h.id AND l.status = 'confirmed'
      JOIN booking.b2b_quote_lines ql ON ql.quote_id = h.quote_id AND ql.line_no = l.line_no
                                     AND ql.departure_id IS NULL
      JOIN booking.b2b_quote_line_parts qp ON qp.quote_id = ql.quote_id AND qp.line_no = ql.line_no
     WHERE tc.channel = 'b2b' AND h.trip_case_id = tc.id AND h.status = 'confirmed'
       AND NOT EXISTS (SELECT 1 FROM booking.trip_case_part_waivers w WHERE w.quote_part_id = qp.id)
) parts
CROSS JOIN LATERAL (
    SELECT count(*) AS open
      FROM booking.v_trip_case_supply_blockers x
     WHERE x.trip_case_id = tc.id AND x.kind IN ('desk_open', 'tour_no_parts')
) lines
LEFT JOIN LATERAL (
    SELECT count(*) FILTER (WHERE b.status IN ('pending', 'requested', 'confirmed')) AS live,
           count(*) FILTER (WHERE b.status = 'confirmed') AS confirmed,
           count(*) FILTER (WHERE b.status IN ('pending', 'requested')) AS waiting,
           count(*) FILTER (WHERE b.status = 'declined') AS declined
      FROM booking.supplier_bookings b
     WHERE b.trip_case_id = tc.id
) sb ON true;

COMMENT ON VIEW booking.v_trip_case_supply_state IS
    'bk-026 (AA-682 D1) + bk-065 (AA-1149) + bk-094 (AA-1363): per trip case, supply items of the approved version and sold tour components to book / booked, live / confirmed / waiting / declined supplier bookings and state none | confirming | booked (booked = the "Confirmed & Booked" badge; confirming while an agency line is still on the desk or a part-less tour line has no confirmed booking, booking.v_trip_case_supply_blockers). Live = pending / requested / confirmed.';

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON booking.v_trip_case_supply_state FROM booking;
GRANT SELECT ON booking.v_trip_case_supply_state TO booking;

-- ── 4. pre_departure and on_trip re-check the supply and name what blocks ──────────────────────────────────────

CREATE OR REPLACE FUNCTION booking.trip_cases_post_sale_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    v_live     INTEGER;
    v_state    TEXT;
    v_blocking TEXT;
BEGIN
    SELECT count(*) INTO v_live FROM booking.supplier_bookings
     WHERE trip_case_id = NEW.id AND status IN ('pending', 'requested', 'confirmed');

    IF NEW.status = 'supplier_confirming' AND v_live = 0 THEN
        RAISE EXCEPTION 'trip case %: supplier_confirming needs a live supplier booking', NEW.code
            USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.status = 'confirmed' AND OLD.status = 'supplier_confirming' AND v_live > 0 THEN
        RAISE EXCEPTION 'trip case %: back to confirmed only when no live supplier booking is left', NEW.code
            USING ERRCODE = 'check_violation';
    END IF;
    -- bk-094 (AA-1363): both travel gates need every line and supplier booking confirmed, and say what blocks.
    IF NEW.status IN ('pre_departure', 'on_trip') THEN
        SELECT state INTO v_state FROM booking.v_trip_case_supply_state WHERE trip_case_id = NEW.id;
        IF v_state IS DISTINCT FROM 'booked' AND v_state IS DISTINCT FROM 'none' THEN
            SELECT string_agg(x.kind || ' ' || x.ref, ', ' ORDER BY x.kind, x.ref) INTO v_blocking
              FROM (SELECT kind, ref FROM booking.v_trip_case_supply_blockers
                     WHERE trip_case_id = NEW.id ORDER BY kind, ref LIMIT 10) x;
            RAISE EXCEPTION 'trip case %: % needs every line and supplier booking confirmed (supply is %; blocking: %)',
                NEW.code, NEW.status, v_state, coalesce(v_blocking, 'none listed') USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    IF NEW.status = 'on_trip' AND (NEW.start_date IS NULL OR NEW.start_date > current_date) THEN
        RAISE EXCEPTION 'trip case %: on_trip only from its start date', NEW.code USING ERRCODE = 'check_violation';
    ELSIF NEW.status = 'completed' AND (NEW.end_date IS NULL OR NEW.end_date >= current_date) THEN
        RAISE EXCEPTION 'trip case %: completed only after its end date', NEW.code USING ERRCODE = 'check_violation';
    ELSIF NEW.status IN ('invoice_sent', 'payment_pending', 'paid') THEN
        -- bk-076 (AA-1037): the customer invoice is retired; agency money lives in booking.agency_invoice.
        RAISE EXCEPTION 'trip case %: no money status since the B2C retirement (agency invoices are separate)', NEW.code
            USING ERRCODE = 'check_violation';
    ELSIF NEW.status = 'new_inquiry' AND OLD.status = 'cancelled' AND v_live > 0 THEN
        RAISE EXCEPTION 'trip case %: cancel its % live supplier booking(s) before reopening it', NEW.code, v_live
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

-- ── 5. The two day counts (Pricing > Policy, section operations) ───────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9400010', 'supplier_reconfirm_days', 1, '7'::jsonb, 'days', DATE '2026-01-01',
     'PR-33 step 9: every supplier booking of the trip is reconfirmed at most 7 days before travel (T-7).',
     'seed:bk-094'),
    ('00000000-0000-4000-8000-0000b9400020', 'open_lines_alert_days', 1, '14'::jsonb, 'days', DATE '2026-01-01',
     'S302 gap analysis 2.3: staff are told every day about open lines of a trip starting within 14 days.',
     'seed:bk-094')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-094' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S279 (thresholds rule: seeded defaults, editable on Pricing > Policy); PR-33 steps 8 and 9'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-094' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 6. Post-check and registration ──────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(DISTINCT p.param_key) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('supplier_reconfirm_days', 'open_lines_alert_days');
    IF n <> 2 THEN
        RAISE EXCEPTION 'bk-094: % of the 2 seeded parameters have an approved version 1', n
            USING HINT = 'A key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF to_regclass('booking.v_trip_case_supply_blockers') IS NULL THEN
        RAISE EXCEPTION 'bk-094: booking.v_trip_case_supply_blockers is missing';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.supplier_bookings', 'reconfirmed_at', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-094: role booking must update reconfirmed_at (table UPDATE grant)';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-094', now(), 'AA-1363: pre-travel gates: supplier booking reconfirmation, v_trip_case_supply_blockers, open lines in the supply state, pre_departure / on_trip supply guard, supplier_reconfirm_days and open_lines_alert_days')
ON CONFLICT (version) DO NOTHING;

COMMIT;
