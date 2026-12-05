-- Migration bk-085: AA-1383 (S305; owner meeting of 04/12/2026, decision D4a = A + C) — supplier requests for tours
-- priced by hand and the reminder cadence "reply within 24 h, reminders at hour 12 and hour 20, then an overdue
-- alert".
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/085_supplier_request_tours.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: a tour priced by hand from a price list version (AA-1189 D3) has no component parts, so the supplier requests
-- of bk-081 asked nobody for it: its operating DMC (booking.trip_plans.supplier_id, the plan's ground operator, bk-032)
-- never heard of the booking before the agency quoted its client. D4a: "send the request automatically to every DMC
-- involved". A request item could only name a hotel room type or a service (CHECK supplier_request_items_target_chk),
-- never a whole tour. And the reminders of bk-081 ran on a fixed interval past the due time (12 h, 20 h, 28 h, ...);
-- D4a option C fixes two reminders before the due time and then one overdue alert, so the second reminder becomes its
-- own policy value.
--
-- What:
--   1. booking.supplier_request_items.trip_plan_id (nullable, FK booking.trip_plans): the tour a hand-priced tour line
--      asks its operating DMC for. CHECK supplier_request_items_target_chk replaced: exactly one of
--      hotel_room_type_id, service_id, trip_plan_id.
--   2. Pricing policy parameter supplier_request_second_reminder_hours, version 1 approved, value 20 (hours after the
--      request is sent; Pricing > Policy, section operations, pricing group, maker-checker like the other three
--      supplier request timings of bk-081: 24 h to answer, the first reminder at 12 h). No automatic reminder falls on
--      or after the due time any more (the code), so with the seeded values a supplier gets reminders at 12 h and 20 h
--      and the staff the overdue alert at 24 h.
--
-- Class: contract (root ADR 0017 d3: ADD COLUMN and a replaced CHECK on an existing table, a config row into
-- booking.pricing_policy). Migration-only PR first (MIG-4); the code PR raises readiness to bk-085. The running code
-- never names the new column, every row it writes names a room type or a service (the replaced CHECK still holds),
-- and app.pricing.policy_values ignores a key the code does not know, so nothing changes until the code PR.
-- DM-6.1: no personal data (an id and an hour count). The supplier request never carries traveller identity: the
-- items keep group size, dates and services only (DM-6.8; the AA-1383 guard tests pin it).
-- DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.supplier_request_items (nullable ADD COLUMN, no rewrite; the replaced
-- CHECK validates a few rows); SHARE ROW EXCLUSIVE on booking.trip_plans for the new FK. lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- ON CONFLICT DO NOTHING.
-- Number: the next free key on main after bk-084 (AA-1361, S305 coordinator). If it moves, renumber: file name, this
-- header, the guard, the ids (...b85...), the post-check, the registration, the tests that name it and CONTEXT.md
-- (git grep '085_' and 'bk-085').
-- Undo (a later bk- file run as bk_owner, after the code is reverted): cancel the open requests whose items name a
-- trip_plan_id, DELETE those items (role booking may not: the items are append-only), restore the bk-081 CHECK, DROP
-- COLUMN trip_plan_id; a new version of the policy parameter is not needed (unread once the code is reverted).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-085: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_request_items') IS NULL OR to_regclass('booking.trip_plans') IS NULL
       OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-085: needs bk-032 (trip_plans.supplier_id), bk-050 (pricing policy) and bk-081 (supplier requests) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-085' AND description NOT LIKE 'AA-1383:%') THEN
        RAISE EXCEPTION 'bk-085: the key bk-085 is already held by another migration (not AA-1383): renumber one';
    END IF;
END $$;

-- ── 1. A request item may name a tour ────────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_request_items
    ADD COLUMN IF NOT EXISTS trip_plan_id UUID REFERENCES booking.trip_plans (id);

COMMENT ON COLUMN booking.supplier_request_items.trip_plan_id IS
    'bk-085 (AA-1383, D4a): the tour a line priced by hand from a price list version asks its operating DMC (booking.trip_plans.supplier_id) for; null on a hotel room or service item. Exactly one of hotel_room_type_id, service_id, trip_plan_id.';

ALTER TABLE booking.supplier_request_items DROP CONSTRAINT IF EXISTS supplier_request_items_target_chk;
ALTER TABLE booking.supplier_request_items ADD CONSTRAINT supplier_request_items_target_chk
    CHECK (num_nonnulls(hotel_room_type_id, service_id, trip_plan_id) = 1);

CREATE INDEX IF NOT EXISTS supplier_request_items_plan_idx ON booking.supplier_request_items (trip_plan_id)
    WHERE trip_plan_id IS NOT NULL;

-- ── 2. The second reminder, version 1 ────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b8500010', 'supplier_request_second_reminder_hours', 1, '20'::jsonb, 'hours',
     DATE '2026-01-01',
     'D4a option C: the second reminder 20 hours after the request, then the overdue alert at the due time.',
     'seed:bk-085')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-085' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'business owner meeting of 04/12/2026 (D4a = A + C: reminders at 12 h and 20 h, then overdue)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-085' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 3. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key = 'supplier_request_second_reminder_hours';
    IF n <> 1 THEN
        RAISE EXCEPTION 'bk-085: % approved version 1 rows of supplier_request_second_reminder_hours (1 expected)', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                    WHERE conname = 'supplier_request_items_target_chk'
                      AND conrelid = 'booking.supplier_request_items'::regclass
                      AND pg_get_constraintdef(oid) LIKE '%trip_plan_id%') THEN
        RAISE EXCEPTION 'bk-085: supplier_request_items_target_chk does not allow a trip_plan_id item';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-085', now(), 'AA-1383: supplier_request_items.trip_plan_id (a hand-priced tour asks its operating DMC), policy supplier_request_second_reminder_hours (20)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
