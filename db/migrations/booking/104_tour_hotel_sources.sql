-- Migration bk-104: AA-1448 — hotels like DMCs: AA can assign an independent hotel to a night of a tour, and AA
-- chooses, per tour and per agency, whether agencies see the DMC's hotel, AA's hotel or both as price options.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: the business owner asked (18/12/2026) that hotels are handled like DMCs (AA-1447): several hotel sources per
-- tour night (the hotel the DMC's price names, or an independent hotel AA assigns that fits the tour), and AA decides
-- what agencies see. The agency API never names a hotel supplier (root ADR 0024 d13): an option is an opaque
-- reference.
--
-- What:
--   1. booking.trip_plans.hotel_display ('dmc' | 'aa' | 'both', NOT NULL DEFAULT 'dmc'): the tour's choice. 'dmc' =
--      agencies see the tour priced with the DMC's hotels only (nothing changes for any tour).
--   2. booking.trip_plan_hotel_assignments: the independent hotel AA assigns to one night of a tour (night_no = the
--      tour day whose night it is, as trip_plan_components.day_no), with the room type that prices it. Current state,
--      one row per tour and night; the code checks the fit (the night is in the itinerary, the hotel is at that
--      night's destination and of the class of the DMC hotel it replaces, the DMC price lists that hotel separately)
--      and audits every change in booking.audit_logs (who, when, before / after). The tour sync drops a row whose
--      night left the itinerary (audited).
--   3. booking.partner_hotel_display: one agency's override, for one tour (trip_plan_id) or every tour (NULL): its own
--      hotel_display. A tour row beats the every-tour row, which beats the tour's choice.
--   4. Register bk-104.
--
-- Class: contract (root ADR 0017 d3: a column on an existing table and two new tables). MIG-4: shipped alone in a
-- migration-only PR, applied on Dev, then the AA-1448 code PR raises readiness to it. The running code selects no new
-- column (every trip plan query names its columns) and reads no new table, so nothing changes until the code PR.
-- DM-6.1: no personal data (codes, ids, a staff note of at most 500 characters, the staff id of the writer).
-- DM-7.1: two new tables, booking.trip_plan_hotel_assignments and booking.partner_hotel_display: their retention rows
-- are in the root data-management standard (02-data-management.md, same wave).
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.trip_plans (ADD COLUMN with a constant default is catalog only in
-- PostgreSQL 15; the CHECK validates about a thousand rows); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- ON CONFLICT DO NOTHING.
-- Number: 104 is the placeholder tools/github/mig_number.py numbers at ship (owner main max + 1).
-- Undo (a later bk- file, after the code is reverted): DROP TABLE booking.partner_hotel_display,
-- booking.trip_plan_hotel_assignments, ALTER TABLE booking.trip_plans DROP COLUMN hotel_display, DELETE the
-- bk-104 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-104: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.trip_plans') IS NULL OR to_regclass('booking.b2b_partners') IS NULL
       OR to_regclass('booking.hotels') IS NULL OR to_regclass('booking.hotel_room_types') IS NULL THEN
        RAISE EXCEPTION 'bk-104: needs bk-003, bk-008 and bk-019 first';
    END IF;
END $$;

-- ── 1. The tour's choice ─────────────────────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.trip_plans ADD COLUMN IF NOT EXISTS hotel_display TEXT NOT NULL DEFAULT 'dmc';
ALTER TABLE booking.trip_plans DROP CONSTRAINT IF EXISTS trip_plans_hotel_display_chk;
ALTER TABLE booking.trip_plans
    ADD CONSTRAINT trip_plans_hotel_display_chk CHECK (hotel_display IN ('dmc', 'aa', 'both'));
COMMENT ON COLUMN booking.trip_plans.hotel_display IS
    'conf:commercial; bk-104 (AA-1448): dmc = agencies see the tour priced with the DMC''s hotels, aa = with the '
    'hotels AA assigned (booking.trip_plan_hotel_assignments), both = the two as price options. An agency override '
    '(booking.partner_hotel_display) beats it.';

-- ── 2. The independent hotels AA assigns ─────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.trip_plan_hotel_assignments (
    id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    trip_plan_id  UUID NOT NULL REFERENCES booking.trip_plans (id),
    night_no      SMALLINT NOT NULL,
    hotel_id      UUID NOT NULL REFERENCES booking.hotels (id),
    room_type_id  UUID NOT NULL REFERENCES booking.hotel_room_types (id),
    note          TEXT,
    assigned_by   TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT trip_plan_hotel_assignments_night_chk CHECK (night_no BETWEEN 1 AND 365),
    CONSTRAINT trip_plan_hotel_assignments_note_chk CHECK (note IS NULL OR length(note) <= 500),
    CONSTRAINT trip_plan_hotel_assignments_by_chk CHECK (length(btrim(assigned_by)) BETWEEN 1 AND 128)
);
CREATE UNIQUE INDEX IF NOT EXISTS trip_plan_hotel_assignments_uq
    ON booking.trip_plan_hotel_assignments (trip_plan_id, night_no);
CREATE INDEX IF NOT EXISTS trip_plan_hotel_assignments_hotel_idx
    ON booking.trip_plan_hotel_assignments (hotel_id);
COMMENT ON TABLE booking.trip_plan_hotel_assignments IS
    'bk-104 (AA-1448): the independent hotel AA assigns to one night of a tour instead of the DMC''s hotel, with '
    'the room type that prices it. Current state (one row per tour and night); the code checks the fit and audits '
    'every change (trip_plan.hotel_assigned / .hotel_unassigned / .hotel_assignment_dropped). Read by '
    'app.catalog.tour_hotels and app.b2b.hotel_choice.';
COMMENT ON COLUMN booking.trip_plan_hotel_assignments.night_no IS
    'bk-104: the tour day whose night it is (as trip_plan_components.day_no); in the itinerary while below the '
    'tour''s duration in days.';
COMMENT ON COLUMN booking.trip_plan_hotel_assignments.hotel_id IS
    'conf:commercial; bk-104: the hotel AA assigns (never shown to an agency).';
COMMENT ON COLUMN booking.trip_plan_hotel_assignments.room_type_id IS
    'conf:commercial; bk-104: the room type of that hotel that prices the night.';
COMMENT ON COLUMN booking.trip_plan_hotel_assignments.note IS
    'conf:commercial; bk-104: why the assignment (staff note).';
COMMENT ON COLUMN booking.trip_plan_hotel_assignments.assigned_by IS
    'bk-104: staff cis_user_id of the last writer.';

GRANT SELECT, INSERT, UPDATE, DELETE ON booking.trip_plan_hotel_assignments TO booking;

-- ── 3. One agency's override ─────────────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.partner_hotel_display (
    id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    partner_id     UUID NOT NULL REFERENCES booking.b2b_partners (id),
    trip_plan_id   UUID REFERENCES booking.trip_plans (id),
    hotel_display  TEXT NOT NULL,
    note           TEXT,
    updated_by     TEXT NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT partner_hotel_display_mode_chk CHECK (hotel_display IN ('dmc', 'aa', 'both')),
    CONSTRAINT partner_hotel_display_note_chk CHECK (note IS NULL OR length(note) <= 500),
    CONSTRAINT partner_hotel_display_by_chk CHECK (length(btrim(updated_by)) BETWEEN 1 AND 128)
);
CREATE UNIQUE INDEX IF NOT EXISTS partner_hotel_display_uq
    ON booking.partner_hotel_display (partner_id, trip_plan_id) NULLS NOT DISTINCT;
CREATE INDEX IF NOT EXISTS partner_hotel_display_plan_idx
    ON booking.partner_hotel_display (trip_plan_id) WHERE trip_plan_id IS NOT NULL;
COMMENT ON TABLE booking.partner_hotel_display IS
    'bk-104 (AA-1448): one B2B partner''s override of which hotels price the tours it sees, for one tour '
    '(trip_plan_id) or for every tour (NULL). A tour row beats the every-tour row, which beats '
    'booking.trip_plans.hotel_display. Current state (one row per partner and tour); every change is audited '
    '(partner_hotel_display.set / .removed). Read by app.b2b.hotel_choice.';
COMMENT ON COLUMN booking.partner_hotel_display.hotel_display IS
    'conf:commercial; bk-104: dmc = the DMC''s hotels, aa = the hotels AA assigned, both = the two as options.';
COMMENT ON COLUMN booking.partner_hotel_display.note IS 'conf:commercial; bk-104: why the change (staff note).';
COMMENT ON COLUMN booking.partner_hotel_display.updated_by IS 'bk-104: staff cis_user_id of the last writer.';

GRANT SELECT, INSERT, UPDATE, DELETE ON booking.partner_hotel_display TO booking;

-- ── 4. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM booking.trip_plans
               WHERE hotel_display IS NULL OR hotel_display NOT IN ('dmc', 'aa', 'both')) THEN
        RAISE EXCEPTION 'bk-104: a trip plan has no valid hotel_display';
    END IF;
    IF to_regclass('booking.trip_plan_hotel_assignments') IS NULL
       OR to_regclass('booking.partner_hotel_display') IS NULL THEN
        RAISE EXCEPTION 'bk-104: a new table was not created';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-104', now(),
        'AA-1448: hotels like DMCs (trip_plans.hotel_display, trip_plan_hotel_assignments, partner_hotel_display)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
