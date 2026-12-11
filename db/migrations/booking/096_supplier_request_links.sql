-- Migration bk-096: AA-1411 (S311; the automation proposal of 11/12/2026, wave 2) — one friendly link for the DMC to
-- confirm, decline or give a new price for a supplier request, with no sign-in.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/096_supplier_request_links.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: today a DMC answers a supplier request by e-mail and the desk types the answer in (confirmed, new price,
-- declined): slow, and answers get missed. The tech lead wants it light for the DMC (no sign-in, no OTP, no terms):
-- every request e-mail and reminder carries a link to a small page with three buttons. The safety runs in the
-- background: a random token per e-mail, stored only as its SHA-256 hash; it opens that one request and nothing else;
-- it ends when the request closes or after an admin-set number of days. An answer through the link takes exactly the
-- desk's path (app.b2b.supplier_requests.answer), and the DMC (or the desk) may change the answer while nothing was
-- booked on it yet: the latest answer wins, the audit log keeps every one.
--
-- What:
--   1. booking.supplier_request_links (new): one row per supplier request e-mail (mail_no 0 = the request, n = the
--      n-th reminder): the token's SHA-256 hash (hex, never the token), when it ends (expires_at), when it was first
--      opened and when it last answered, and how many answers it gave. A mail job retried before it reached the DMC
--      replaces its own row's hash (one row per request and mail). No personal data (ids, a hash, times, a count).
--   2. booking.supplier_requests: answer_price_hold_hours (how long the DMC holds a new net it gave through the
--      answer, 1-720 h, asked on the page when its contract states no price hold; root ADR 0024 decision 12) and
--      answer_note (the DMC's or the desk's short note with the answer, 1-500 characters). CHECK
--      supplier_requests_answer_extra_chk: the hold hours only on a new net (or a request cancelled after one), no
--      note on an open request.
--   3. booking.supplier_requests_guard() replaced: an answered request (confirmed, confirmed_new_net, declined) may
--      be answered again (any of the three), with a later answered_at; a cancelled request's answer stays fixed, and
--      every other rule of bk-081 stays (starts open, never back to open, what was asked is fixed, the reminder count
--      never goes down, an answered request is not reminded). The app allows the change only while no confirmed
--      booking holds a quote of the request (and a new net already passed on to the agency cannot go back to the
--      price as asked): app.b2b.supplier_requests.change_refusal.
--   4. Three Pricing > Policy parameters, section operations, approved by an administrator (admin group):
--        supplier_request_link_answers     true  the e-mails carry the link and the link takes answers (off: the
--                                                e-mail asks for a reply as before and every link page says to reply)
--        supplier_request_link_valid_days  14    days a link works after its e-mail went out (it ends sooner when
--                                                the request closes)
--        supplier_request_link_per_minute  20    how many times one link may open or answer its page in a minute (per
--                                                API task; links that do not exist share one such allowance)
--      Each a version 1 made by the migration ('seed:bk-096'), submitted and approved by another actor.
--   5. Register bk-096.
--
-- Class: contract (root ADR 0017 d3): a column pair, a CHECK and a trigger function on an existing table, config rows,
-- and a new table in the same file. MIG-4: shipped alone in a migration-only PR, applied on Dev by Infra Migration
-- Apply once every job table is idle (root ADR 0017a), then the AA-1411 code PR raises readiness to bk-096.
-- Before the code PR: the running code never reads the new table, columns or parameters (app.pricing.policy_values
-- ignores a key the code does not know), and it still refuses a second answer itself (409 supplier_request_closed),
-- so the looser guard changes nothing it does.
-- DM-6.1: no personal data (the note is a supplier's commercial remark: no traveller is named in what is asked, the
-- page shows codes, dates, counts and a net). DM-7.1: the links table has its retention row in the root data
-- standards (kept with its supplier request).
-- Locks: ACCESS EXCLUSIVE on booking.supplier_requests, briefly (two nullable columns, a CHECK validated on a few
-- hundred rows, the function swap); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP ... IF EXISTS + ADD, CREATE OR REPLACE
-- FUNCTION, ON CONFLICT DO NOTHING, repeatable grants.
-- Number: bk-096 (bk-095 is the last on main). If it moves, renumber: file name, this header, the guard, the policy
-- ids (...b960000...), the registration, app/db.py and the tests that name it (git grep '096_' and 'bk-096').
-- Rollback (DB Migrate run-script as bk_owner, after the code is reverted): DROP TABLE booking.supplier_request_links;
-- restore the bk-081 body of booking.supplier_requests_guard(); DROP CONSTRAINT supplier_requests_answer_extra_chk and
-- the two columns; DELETE the seed:bk-096 policy events and versions; DELETE the bk-096 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-096: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.supplier_requests') IS NULL OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-096: needs bk-081 (supplier requests) and the pricing policy tables first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-096' AND description NOT LIKE 'AA-1411:%') THEN
        RAISE EXCEPTION 'bk-096: the key bk-096 is already held by another migration (not AA-1411): renumber one';
    END IF;
END $$;

-- ── 1. The links ─────────────────────────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.supplier_request_links (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    supplier_request_id UUID NOT NULL REFERENCES booking.supplier_requests (id) ON DELETE CASCADE,
    mail_no             SMALLINT NOT NULL,
    token_hash          CHAR(64) NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at          TIMESTAMPTZ NOT NULL,
    opened_at           TIMESTAMPTZ,
    answered_at         TIMESTAMPTZ,
    answer_count        SMALLINT NOT NULL DEFAULT 0,
    CONSTRAINT supplier_request_links_mail_chk CHECK (mail_no BETWEEN 0 AND 100),
    CONSTRAINT supplier_request_links_hash_chk CHECK (token_hash ~ '^[a-f0-9]{64}$'),
    CONSTRAINT supplier_request_links_expiry_chk CHECK (expires_at > created_at),
    CONSTRAINT supplier_request_links_answers_chk CHECK (
        answer_count BETWEEN 0 AND 1000 AND (answer_count = 0) = (answered_at IS NULL))
);

CREATE UNIQUE INDEX IF NOT EXISTS supplier_request_links_hash_uq ON booking.supplier_request_links (token_hash);
CREATE UNIQUE INDEX IF NOT EXISTS supplier_request_links_mail_uq ON booking.supplier_request_links
    (supplier_request_id, mail_no);

COMMENT ON TABLE booking.supplier_request_links IS
    'bk-096 (AA-1411): the answer links of the supplier request e-mails (mail_no 0 = the request, n = reminder n). Only the SHA-256 of the token is stored; a link opens its one request, works until expires_at or until the request closes, and answers through app.b2b.supplier_requests.answer (audit actor supplier:link). No personal data.';
COMMENT ON COLUMN booking.supplier_request_links.token_hash IS
    'SHA-256 (hex) of the random token in the e-mailed link; the token itself is never stored.';

-- ── 2. What the answer carries besides its outcome ───────────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_requests ADD COLUMN IF NOT EXISTS answer_price_hold_hours SMALLINT;
ALTER TABLE booking.supplier_requests ADD COLUMN IF NOT EXISTS answer_note TEXT;
ALTER TABLE booking.supplier_requests DROP CONSTRAINT IF EXISTS supplier_requests_answer_extra_chk;
ALTER TABLE booking.supplier_requests ADD CONSTRAINT supplier_requests_answer_extra_chk CHECK (
    (answer_price_hold_hours IS NULL
     OR (answer_price_hold_hours BETWEEN 1 AND 720 AND status IN ('confirmed_new_net', 'cancelled')))
    AND (answer_note IS NULL OR (length(btrim(answer_note)) BETWEEN 1 AND 500 AND status <> 'open')));

COMMENT ON COLUMN booking.supplier_requests.answer_price_hold_hours IS
    'conf:commercial; bk-096 (AA-1411): hours the DMC holds the new net it answered (asked when its contract, frozen in terms_basis, states no price hold); counted from answered_at like a contract price hold (root ADR 0024 decision 12).';
COMMENT ON COLUMN booking.supplier_requests.answer_note IS
    'conf:commercial; bk-096 (AA-1411): the short note given with the latest answer (the DMC on the link page, or the desk).';

-- ── 3. The guard: an answer may change while the request is answered ───────────────────────────────────────────

CREATE OR REPLACE FUNCTION booking.supplier_requests_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
DECLARE
    answered constant text[] := ARRAY['confirmed', 'confirmed_new_net', 'declined'];
    reanswer boolean;
    changed boolean;
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'open' OR NEW.reminder_count <> 0 THEN
            RAISE EXCEPTION 'a supplier request starts open with no reminder' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.code IS DISTINCT FROM OLD.code OR NEW.partner_id IS DISTINCT FROM OLD.partner_id
       OR NEW.proposal_ref IS DISTINCT FROM OLD.proposal_ref OR NEW.supplier_id IS DISTINCT FROM OLD.supplier_id
       OR NEW.fingerprint IS DISTINCT FROM OLD.fingerprint OR NEW.first_quote_id IS DISTINCT FROM OLD.first_quote_id
       OR NEW.sent_at IS DISTINCT FROM OLD.sent_at OR NEW.due_at IS DISTINCT FROM OLD.due_at
       OR NEW.answer_hours IS DISTINCT FROM OLD.answer_hours OR NEW.created_by IS DISTINCT FROM OLD.created_by THEN
        RAISE EXCEPTION 'what a supplier request asked is fixed' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.reminder_count < OLD.reminder_count THEN
        RAISE EXCEPTION 'a supplier request reminder count never goes down' USING ERRCODE = 'check_violation';
    END IF;
    reanswer := OLD.status = ANY (answered) AND NEW.status = ANY (answered);
    IF OLD.status <> NEW.status THEN
        IF NOT (OLD.status = 'open' AND NEW.status IN ('confirmed', 'confirmed_new_net', 'declined', 'cancelled')
                OR OLD.status IN ('confirmed', 'confirmed_new_net') AND NEW.status = 'cancelled'
                OR reanswer) THEN
            RAISE EXCEPTION 'a supplier request cannot move from % to %', OLD.status, NEW.status
                USING ERRCODE = 'check_violation';
        END IF;
    ELSIF OLD.status <> 'open' AND (NEW.reminder_count <> OLD.reminder_count
                                    OR NEW.next_reminder_at IS DISTINCT FROM OLD.next_reminder_at) THEN
        RAISE EXCEPTION 'an answered or cancelled supplier request is not reminded' USING ERRCODE = 'check_violation';
    END IF;
    changed := NEW.answered_at IS DISTINCT FROM OLD.answered_at
               OR NEW.answered_by IS DISTINCT FROM OLD.answered_by
               OR NEW.supplier_ref IS DISTINCT FROM OLD.supplier_ref
               OR NEW.new_net_amount IS DISTINCT FROM OLD.new_net_amount
               OR NEW.new_net_currency IS DISTINCT FROM OLD.new_net_currency
               OR NEW.decline_code IS DISTINCT FROM OLD.decline_code
               OR NEW.answer_price_hold_hours IS DISTINCT FROM OLD.answer_price_hold_hours
               OR NEW.answer_note IS DISTINCT FROM OLD.answer_note;
    IF OLD.status <> 'open' AND changed AND NOT reanswer THEN
        RAISE EXCEPTION 'the answer of a supplier request is fixed' USING ERRCODE = 'check_violation';
    END IF;
    IF reanswer AND changed AND NOT (NEW.answered_at > OLD.answered_at) THEN
        RAISE EXCEPTION 'a changed supplier answer is later than the one it replaces' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$$;
COMMENT ON FUNCTION booking.supplier_requests_guard() IS
    'bk-081 (AA-1357), bk-096 (AA-1411): a supplier request starts open, is answered, may be answered again (the latest answer wins, later in time), may be cancelled from open or confirmed (not when declined), never moves back to open; what it asked is fixed, a cancelled request''s answer too.';

-- ── 4. The three parameters, version 1 ───────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9600000', 'supplier_request_link_answers', 1, 'true'::jsonb, NULL,
     DATE '2026-01-01',
     'Tech lead S311: the DMC answers a supplier request through one friendly link (on by default).',
     'seed:bk-096'),
    ('00000000-0000-4000-8000-0000b9600010', 'supplier_request_link_valid_days', 1, '14'::jsonb, 'days',
     DATE '2026-01-01',
     'Tech lead S311: a link works for an admin-set number of days after its e-mail (14), or until the request closes.',
     'seed:bk-096'),
    ('00000000-0000-4000-8000-0000b9600020', 'supplier_request_link_per_minute', 1, '20'::jsonb, NULL,
     DATE '2026-01-01',
     'Tech lead S279 thresholds rule: the link page is rate-limited per link (20 a minute; unknown links share one).',
     'seed:bk-096')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-096' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S311 (DMC answer link: seeded defaults, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-096' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── Grants (per object) ──────────────────────────────────────────────────────────────────────────────────────────

REVOKE ALL ON booking.supplier_request_links FROM booking;
GRANT SELECT, INSERT ON booking.supplier_request_links TO booking;
GRANT UPDATE (token_hash, created_at, expires_at, opened_at, answered_at, answer_count)
    ON booking.supplier_request_links TO booking;

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(DISTINCT p.param_key) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('supplier_request_link_answers', 'supplier_request_link_valid_days',
                                               'supplier_request_link_per_minute');
    IF n <> 3 THEN
        RAISE EXCEPTION 'bk-096: % of the 3 seeded parameters have an approved version 1', n
            USING HINT = 'A key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.supplier_request_links', 'answer_count', 'UPDATE')
       OR has_column_privilege('booking', 'booking.supplier_request_links', 'supplier_request_id', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-096: role booking updates only the token and use columns of supplier_request_links';
    END IF;
    IF has_table_privilege('booking', 'booking.supplier_request_links', 'DELETE') THEN
        RAISE EXCEPTION 'bk-096: role booking never deletes a supplier request link';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-096', now(), 'AA-1411: supplier_request_links (hashed answer links of the supplier request e-mails), supplier_requests.answer_price_hold_hours + answer_note, the guard lets an answered request be answered again, three link parameters')
ON CONFLICT (version) DO NOTHING;

COMMIT;
