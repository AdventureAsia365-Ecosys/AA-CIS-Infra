-- Migration bk-088: AA-1383 (S306; owner meeting of 04/12/2026, decision D4a; root ADR 0024) — a supplier request
-- ends with its agency hold: three more reasons a request is cancelled.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/088_supplier_request_hold_end.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: the B2B pipeline rehearsal of 06/12/2026 found that an agency hold released (the agency let it go), expired or
-- whose booking was cancelled left its supplier requests open: the DMC kept getting reminders at 12 h and 20 h and
-- the staff an overdue alert for a request nobody needed any more. The code PR that follows this file cancels the
-- hold's live requests when the hold ends and records why. bk-081 allows only three reasons on a cancelled request
-- (superseded, quote_expired, staff_withdrawn), none of which is true for these.
--
-- What:
--   1. CHECK booking.supplier_requests.supplier_requests_cancel_chk replaced: cancel_reason may also be
--      hold_released (the agency released its hold), hold_expired (the hold ran out) or booking_cancelled (the
--      agency cancelled the booking the hold became). Everything else of the CHECK is unchanged.
--
-- Class: contract (root ADR 0017 d3: a replaced CHECK on an existing table). Migration-only PR first (MIG-4); the code
-- PR raises readiness to bk-088. The running code writes none of the new reasons, and the wider CHECK still holds
-- every row it writes, so nothing changes until the code PR.
-- DM-6.1: no personal data (a reason code). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.supplier_requests (the replaced CHECK validates a few dozen rows on
-- Dev). lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): DROP CONSTRAINT IF EXISTS + ADD.
-- Number: the next free key on main after bk-087 (the DMC commercial rules of the same wave). If it moves, renumber:
-- file name, this header, the guard, the post-check, the registration, the tests that name it and CONTEXT.md
-- (git grep '088_' and 'bk-088').
-- Undo (a later bk- file run as bk_owner, after the code is reverted): set the requests cancelled for one of the three
-- new reasons to staff_withdrawn (the guard trigger allows a reason change on a cancelled row), then restore the
-- bk-081 CHECK.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-088: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_requests') IS NULL THEN
        RAISE EXCEPTION 'bk-088: needs bk-081 (supplier requests) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-088' AND description NOT LIKE 'AA-1383:%') THEN
        RAISE EXCEPTION 'bk-088: the key bk-088 is already held by another migration (not AA-1383): renumber one';
    END IF;
END $$;

-- ── 1. Three more cancel reasons ─────────────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_requests DROP CONSTRAINT IF EXISTS supplier_requests_cancel_chk;
ALTER TABLE booking.supplier_requests ADD CONSTRAINT supplier_requests_cancel_chk CHECK (
    (status = 'cancelled') = (cancelled_at IS NOT NULL AND cancelled_by IS NOT NULL AND cancel_reason IS NOT NULL)
    AND (cancel_reason IS NULL OR cancel_reason IN ('superseded', 'quote_expired', 'staff_withdrawn', 'hold_released',
                                                    'hold_expired', 'booking_cancelled'))
    AND (cancelled_by IS NULL OR length(cancelled_by) BETWEEN 1 AND 128));

COMMENT ON COLUMN booking.supplier_requests.cancel_reason IS
    'bk-081 + bk-088 (AA-1383): why a request was cancelled: superseded (a newer quote of the same agency request no longer asks it), quote_expired, staff_withdrawn (B2B desk), hold_released (the agency released its hold), hold_expired (the hold ran out), booking_cancelled (the agency cancelled the booking). Null unless cancelled.';

-- ── 2. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                    WHERE conname = 'supplier_requests_cancel_chk'
                      AND conrelid = 'booking.supplier_requests'::regclass
                      AND pg_get_constraintdef(oid) LIKE '%hold_released%'
                      AND pg_get_constraintdef(oid) LIKE '%booking_cancelled%') THEN
        RAISE EXCEPTION 'bk-088: supplier_requests_cancel_chk does not allow the hold end reasons';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-088', now(), 'AA-1383: supplier_requests.cancel_reason hold_released, hold_expired, booking_cancelled (a request ends with its agency hold)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
