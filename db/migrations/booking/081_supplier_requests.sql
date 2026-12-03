-- Migration bk-081: AA-1357 (S303; Jira PR-33 rule R2, pipeline steps 1-3, gap analysis §2.2 slice 1) — supplier
-- requests before the agency quotes: when the CRM asks for an AA line, Booking asks every supplier of the quote for a
-- confirmation (one request per supplier, consecutive hotel nights merged) with a due time and repeated reminders.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/081_supplier_requests.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: supplier bookings are created only after AA confirms the agency (AA-682), so no supplier confirms the price or
-- that the tour can run before the agency quotes its client (PR-33 R2). The supplier booking state machine stays as it
-- is (it books what was sold); this file adds the step before the sale.
--
-- What:
--   1. booking.supplier_requests (SR-000123): what AA asked one supplier for one agency request (partner +
--      proposal_ref): sent time, due time (pricing policy supplier_request_answer_hours, the value used is kept),
--      reminder schedule and count, the e-mail delivery, and one answer: confirmed (the supplier's ref), confirmed at a
--      new net (ref + the new net and currency) or declined (a code); or cancelled (superseded by a newer quote of the
--      same request, the quote expired, or withdrawn by staff). One live request per (partner, proposal_ref,
--      supplier, fingerprint of the items), so a re-quote that asks the same supplier for the same thing reuses it.
--   2. booking.supplier_request_items: the items of a request as one quote priced them (a hotel stay with its
--      consecutive nights merged, a service on a day), each naming the quote line it serves (line_ref = the agency's
--      line). A request reused by a later quote gets that quote's items too, so every quote can say, per line, where
--      its suppliers stand.
--   3. booking.v_supplier_request_lines: per quote line, the requests that cover it counted by status and the line's
--      supplier state (waiting | confirmed | price_changed | declined | not_requested) with the latest due time of the
--      open ones. The B2B quote answer, the event feed and the next slice's confirm gate (AA-1358) read it.
--   4. booking.outbox: event type line.supplier_status (stream b2b, the agency, line_ref) with the new nullable
--      columns supplier_state, supplier_due_at and quote_id (codes, a time and the quote id only, no personal data);
--      CHECKs replaced. quote_id names the quote the state belongs to, so the agency skips an event about a quote it
--      has since replaced (a requote that superseded the request).
--   5. Four pricing policy parameters, version 1 approved (Pricing > Policy, section operations, pricing group):
--      supplier_request_answer_hours 24, supplier_request_first_reminder_hours 12,
--      supplier_request_reminder_every_hours 8 (reminders at 12 h, 20 h, 28 h, ...) and
--      supplier_request_max_reminders 6. Defaults: the gap analysis question 3 (24 h, reminders after 12 h and 20 h).
--
-- Class: contract (root ADR 0017 d3: ADD COLUMN and replaced CHECKs on booking.outbox, config rows into
-- booking.pricing_policy). Migration-only PR first (MIG-4); the code PR raises readiness to bk-081. The running code
-- never names the new tables or columns, writes no outbox row of the new type, and app.pricing.policy_values ignores a
-- key the code does not know, so nothing changes until the code PR.
-- DM-6.1: supplier_requests.sent_to is the supplier's booking e-mail (pii:contact, like supplier_orders.sent_to); nets
-- conf:commercial; no agency or traveller name anywhere (DM-6.8), no free text. The agency is only partner_id.
-- DM-7.1: two new tables, rows in root docs/architecture/data-standards/02-data-management.md (AA-1357 root PR, merged
-- before the Infra copy).
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.outbox (nullable ADD COLUMNs, no rewrite; the replaced CHECKs validate
-- about a hundred rows); SHARE ROW EXCLUSIVE on b2b_partners, suppliers, b2b_quotes, hotel_room_types and services for
-- the new FKs. lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD, CREATE OR
-- REPLACE FUNCTION / VIEW / TRIGGER, ON CONFLICT DO NOTHING, repeatable grants.
-- Number: reserved for AA-1357 by the S303 coordinator (bk-080 on main). If it moves, renumber: file name, this header,
-- the guard, the ids (…b81…), the post-check, the registration, the tests that name it and CONTEXT.md
-- (git grep '081_' and 'bk-081').
-- Undo (a later bk- file, after the code is reverted): DELETE the outbox rows of type line.supplier_status, restore
-- the bk-048 / bk-047 outbox CHECKs, DROP COLUMN supplier_state / supplier_due_at / quote_id; DROP VIEW
-- booking.v_supplier_request_lines, DROP TABLE booking.supplier_request_items, booking.supplier_requests and the
-- sequence; DELETE the seed:bk-081 policy events and versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-081: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.b2b_quote_line_parts') IS NULL OR to_regclass('booking.outbox') IS NULL
       OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-081: needs bk-022 (outbox), bk-050 (pricing policy) and bk-065 (quote line parts) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-081' AND description NOT LIKE 'AA-1357:%') THEN
        RAISE EXCEPTION 'bk-081: the key bk-081 is already held by another migration (not AA-1357): renumber one';
    END IF;
END $$;

-- ── 1. Supplier requests ─────────────────────────────────────────────────────────────────────────────────────────

CREATE SEQUENCE IF NOT EXISTS booking.supplier_request_code_seq;

CREATE TABLE IF NOT EXISTS booking.supplier_requests (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code                TEXT NOT NULL DEFAULT ('SR-' || lpad(nextval('booking.supplier_request_code_seq')::text, 6, '0')),
    partner_id          UUID NOT NULL REFERENCES booking.b2b_partners (id),
    proposal_ref        TEXT NOT NULL,
    supplier_id         UUID NOT NULL REFERENCES booking.suppliers (id),
    fingerprint         CHAR(64) NOT NULL,
    first_quote_id      UUID NOT NULL REFERENCES booking.b2b_quotes (id),
    status              TEXT NOT NULL DEFAULT 'open',
    sent_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    due_at              TIMESTAMPTZ NOT NULL,
    answer_hours        SMALLINT NOT NULL,
    next_reminder_at    TIMESTAMPTZ,
    reminder_count      SMALLINT NOT NULL DEFAULT 0,
    last_reminded_at    TIMESTAMPTZ,
    overdue_notified_at TIMESTAMPTZ,
    mail_status         TEXT NOT NULL DEFAULT 'queued',
    sent_to             TEXT,
    redirected          BOOLEAN NOT NULL DEFAULT false,
    last_mail_ref       TEXT,
    mail_error          TEXT,
    answered_at         TIMESTAMPTZ,
    answered_by         TEXT,
    supplier_ref        TEXT,
    new_net_amount      NUMERIC(16, 2),
    new_net_currency    CHAR(3),
    decline_code        TEXT,
    cancelled_at        TIMESTAMPTZ,
    cancelled_by        TEXT,
    cancel_reason       TEXT,
    created_by          TEXT NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT supplier_requests_code_chk CHECK (code ~ '^SR-[0-9]{6,}$'),
    CONSTRAINT supplier_requests_ref_chk CHECK (length(proposal_ref) BETWEEN 1 AND 64 AND fingerprint ~ '^[a-f0-9]{64}$'),
    CONSTRAINT supplier_requests_status_chk CHECK (
        status IN ('open', 'confirmed', 'confirmed_new_net', 'declined', 'cancelled')),
    CONSTRAINT supplier_requests_due_chk CHECK (due_at > sent_at AND answer_hours BETWEEN 1 AND 720),
    CONSTRAINT supplier_requests_reminder_chk CHECK (reminder_count BETWEEN 0 AND 100
        AND (reminder_count = 0) = (last_reminded_at IS NULL)
        AND (status = 'open' OR next_reminder_at IS NULL)),
    CONSTRAINT supplier_requests_mail_chk CHECK (
        mail_status IN ('queued', 'sent', 'failed', 'no_email')
        AND (sent_to IS NULL OR (length(sent_to) <= 254 AND sent_to LIKE '%_@_%'))
        AND (last_mail_ref IS NULL OR length(last_mail_ref) BETWEEN 1 AND 200)
        AND (mail_error IS NULL OR length(mail_error) BETWEEN 1 AND 500)),
    CONSTRAINT supplier_requests_answer_chk CHECK (
        (status <> 'open' OR num_nonnulls(answered_at, answered_by, supplier_ref, new_net_amount, decline_code) = 0)
        AND (status NOT IN ('confirmed', 'confirmed_new_net', 'declined')
             OR (answered_at IS NOT NULL AND answered_by IS NOT NULL))
        AND ((answered_at IS NULL) = (answered_by IS NULL))
        AND (status NOT IN ('confirmed', 'confirmed_new_net') OR supplier_ref IS NOT NULL)
        AND (status <> 'confirmed_new_net' OR new_net_amount IS NOT NULL)
        AND (new_net_amount IS NULL OR status IN ('confirmed_new_net', 'cancelled'))
        AND ((new_net_amount IS NULL) = (new_net_currency IS NULL))
        AND (new_net_amount IS NULL OR new_net_amount >= 0)
        AND (new_net_currency IS NULL OR new_net_currency ~ '^[A-Z]{3}$')
        AND ((status = 'declined') = (decline_code IS NOT NULL))
        AND (decline_code IS NULL OR decline_code IN ('sold_out', 'supplier_unavailable', 'other'))
        AND (supplier_ref IS NULL OR length(btrim(supplier_ref)) BETWEEN 1 AND 100)
        AND (answered_by IS NULL OR length(answered_by) BETWEEN 1 AND 128)),
    CONSTRAINT supplier_requests_cancel_chk CHECK (
        (status = 'cancelled') = (cancelled_at IS NOT NULL AND cancelled_by IS NOT NULL AND cancel_reason IS NOT NULL)
        AND (cancel_reason IS NULL OR cancel_reason IN ('superseded', 'quote_expired', 'staff_withdrawn'))
        AND (cancelled_by IS NULL OR length(cancelled_by) BETWEEN 1 AND 128)),
    CONSTRAINT supplier_requests_actor_chk CHECK (length(created_by) BETWEEN 1 AND 128)
);

CREATE UNIQUE INDEX IF NOT EXISTS supplier_requests_code_uq ON booking.supplier_requests (code);
-- One live request per agency request, supplier and asked items: a re-quote asking the same reuses it.
CREATE UNIQUE INDEX IF NOT EXISTS supplier_requests_live_uq ON booking.supplier_requests
    (partner_id, proposal_ref, supplier_id, fingerprint) WHERE status IN ('open', 'confirmed', 'confirmed_new_net');
CREATE INDEX IF NOT EXISTS supplier_requests_ref_idx ON booking.supplier_requests (partner_id, proposal_ref, status);
CREATE INDEX IF NOT EXISTS supplier_requests_supplier_idx ON booking.supplier_requests (supplier_id, sent_at DESC);
CREATE INDEX IF NOT EXISTS supplier_requests_status_idx ON booking.supplier_requests (status, due_at);
-- The reminder tick: open requests whose next reminder or due time has come (cheap EXISTS each maintenance pass).
CREATE INDEX IF NOT EXISTS supplier_requests_remind_idx ON booking.supplier_requests (next_reminder_at)
    WHERE status = 'open' AND next_reminder_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS supplier_requests_overdue_idx ON booking.supplier_requests (due_at)
    WHERE status = 'open' AND overdue_notified_at IS NULL;

COMMENT ON TABLE booking.supplier_requests IS
    'bk-081 (AA-1357, PR-33 R2): AA asks one supplier to confirm what one agency request (partner + proposal_ref) needs from it, before the agency quotes its client (SR-000123). open -> confirmed (supplier ref) | confirmed_new_net (ref + new net) | declined (code); open / confirmed / confirmed_new_net -> cancelled (superseded by a newer quote, quote_expired, staff_withdrawn). Due time from pricing policy supplier_request_answer_hours (answer_hours keeps the value used); reminders by staff notification and supplier e-mail (bk_supplier_request_reminders, bk_supplier_request_mail). No agency or traveller name (DM-6.8).';
COMMENT ON COLUMN booking.supplier_requests.fingerprint IS
    'sha256 hex of the supplier and its items as asked (kind, room type or service, date, nights, quantity, pax, rooms): a re-quote asking the same reuses the live request.';
COMMENT ON COLUMN booking.supplier_requests.sent_to IS
    'pii:contact; the supplier''s booking e-mail the request went to (outside prod the mail goes to the staff inbox, redirected = true).';
COMMENT ON COLUMN booking.supplier_requests.new_net_amount IS 'conf:commercial; the net the supplier confirmed (confirmed_new_net).';
COMMENT ON COLUMN booking.supplier_requests.new_net_currency IS 'conf:commercial; currency of new_net_amount.';
COMMENT ON COLUMN booking.supplier_requests.supplier_ref IS 'the supplier''s own confirmation reference.';

CREATE OR REPLACE TRIGGER supplier_requests_set_updated_at
    BEFORE UPDATE ON booking.supplier_requests
    FOR EACH ROW EXECUTE FUNCTION booking.set_updated_at();

-- The life of a request: it starts open; an answer is given once (open -> confirmed | confirmed_new_net | declined);
-- an answered or open request may be cancelled; nothing moves back. What was asked and the answer are fixed.
CREATE OR REPLACE FUNCTION booking.supplier_requests_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $$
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
    IF OLD.status <> NEW.status THEN
        IF NOT (OLD.status = 'open' AND NEW.status IN ('confirmed', 'confirmed_new_net', 'declined', 'cancelled')
                OR OLD.status IN ('confirmed', 'confirmed_new_net') AND NEW.status = 'cancelled') THEN
            RAISE EXCEPTION 'a supplier request cannot move from % to %', OLD.status, NEW.status
                USING ERRCODE = 'check_violation';
        END IF;
    ELSIF OLD.status <> 'open' AND (NEW.reminder_count <> OLD.reminder_count
                                    OR NEW.next_reminder_at IS DISTINCT FROM OLD.next_reminder_at) THEN
        RAISE EXCEPTION 'an answered or cancelled supplier request is not reminded' USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status <> 'open' AND (NEW.answered_at IS DISTINCT FROM OLD.answered_at
                                 OR NEW.answered_by IS DISTINCT FROM OLD.answered_by
                                 OR NEW.supplier_ref IS DISTINCT FROM OLD.supplier_ref
                                 OR NEW.new_net_amount IS DISTINCT FROM OLD.new_net_amount
                                 OR NEW.new_net_currency IS DISTINCT FROM OLD.new_net_currency
                                 OR NEW.decline_code IS DISTINCT FROM OLD.decline_code) THEN
        RAISE EXCEPTION 'the answer of a supplier request is fixed' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$$;
COMMENT ON FUNCTION booking.supplier_requests_guard() IS
    'bk-081 (AA-1357): a supplier request starts open, is answered once, may then be cancelled (not when declined), never moves back; what it asked and its answer are fixed.';

DROP TRIGGER IF EXISTS supplier_requests_guard ON booking.supplier_requests;
CREATE TRIGGER supplier_requests_guard
    BEFORE INSERT OR UPDATE ON booking.supplier_requests
    FOR EACH ROW EXECUTE FUNCTION booking.supplier_requests_guard();

-- ── 2. The items of a request, per quote ─────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.supplier_request_items (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    supplier_request_id UUID NOT NULL REFERENCES booking.supplier_requests (id),
    quote_id            UUID NOT NULL REFERENCES booking.b2b_quotes (id),
    line_no             SMALLINT NOT NULL,
    line_ref            TEXT NOT NULL,
    item_no             SMALLINT NOT NULL,
    part_nos            SMALLINT[] NOT NULL DEFAULT '{}',
    hotel_room_type_id  UUID REFERENCES booking.hotel_room_types (id),
    service_id          UUID REFERENCES booking.services (id),
    service_date        DATE NOT NULL,
    nights              SMALLINT NOT NULL,
    quantity            SMALLINT NOT NULL,
    pax                 SMALLINT NOT NULL,
    rooms               JSONB,
    net_amount          NUMERIC(16, 2),
    net_currency        CHAR(3),
    description         TEXT NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT supplier_request_items_line_chk CHECK (
        line_no BETWEEN 1 AND 200 AND length(line_ref) BETWEEN 1 AND 64 AND item_no BETWEEN 1 AND 500
        AND cardinality(part_nos) <= 366),
    CONSTRAINT supplier_request_items_target_chk CHECK (num_nonnulls(hotel_room_type_id, service_id) = 1),
    CONSTRAINT supplier_request_items_size_chk CHECK (
        nights BETWEEN 1 AND 60 AND quantity BETWEEN 1 AND 999 AND pax BETWEEN 1 AND 120),
    CONSTRAINT supplier_request_items_rooms_chk CHECK (
        rooms IS NULL OR (jsonb_typeof(rooms) = 'array' AND jsonb_array_length(rooms) BETWEEN 1 AND 30)),
    CONSTRAINT supplier_request_items_net_chk CHECK (
        (net_amount IS NULL) = (net_currency IS NULL) AND (net_amount IS NULL OR net_amount >= 0)
        AND (net_currency IS NULL OR net_currency ~ '^[A-Z]{3}$')),
    CONSTRAINT supplier_request_items_text_chk CHECK (length(description) BETWEEN 1 AND 500)
);

CREATE UNIQUE INDEX IF NOT EXISTS supplier_request_items_no_uq ON booking.supplier_request_items
    (supplier_request_id, quote_id, item_no);
CREATE INDEX IF NOT EXISTS supplier_request_items_quote_idx ON booking.supplier_request_items (quote_id, line_no);

COMMENT ON TABLE booking.supplier_request_items IS
    'bk-081 (AA-1357): the items of a supplier request as one quote priced them (a hotel stay with its consecutive nights merged, or a service on a day), each serving one quote line (line_ref = the agency''s line). part_nos = the booking.b2b_quote_line_parts merged into it (empty for a hotel room or service line). A request reused by a later quote gets that quote''s items too. Append-only.';
COMMENT ON COLUMN booking.supplier_request_items.net_amount IS 'conf:commercial; the net as priced (what the supplier is asked to confirm).';
COMMENT ON COLUMN booking.supplier_request_items.net_currency IS 'conf:commercial; currency of net_amount.';

-- ── 3. The supplier state of each quote line ─────────────────────────────────────────────────────────────────────

CREATE OR REPLACE VIEW booking.v_supplier_request_lines WITH (security_barrier) AS
SELECT i.quote_id, i.line_no, i.line_ref,
       count(DISTINCT r.id) FILTER (WHERE r.status = 'open')::int AS open_requests,
       count(DISTINCT r.id) FILTER (WHERE r.status = 'confirmed')::int AS confirmed_requests,
       count(DISTINCT r.id) FILTER (WHERE r.status = 'confirmed_new_net')::int AS new_net_requests,
       count(DISTINCT r.id) FILTER (WHERE r.status = 'declined')::int AS declined_requests,
       count(DISTINCT r.id) FILTER (WHERE r.status = 'cancelled')::int AS cancelled_requests,
       max(r.due_at) FILTER (WHERE r.status = 'open') AS due_at,
       CASE
           WHEN count(*) FILTER (WHERE r.status = 'declined') > 0 THEN 'declined'
           WHEN count(*) FILTER (WHERE r.status = 'open') > 0 THEN 'waiting'
           WHEN count(*) FILTER (WHERE r.status = 'confirmed_new_net') > 0 THEN 'price_changed'
           WHEN count(*) FILTER (WHERE r.status = 'confirmed') > 0 THEN 'confirmed'
           ELSE 'not_requested'
       END AS supplier_state
FROM booking.supplier_request_items i
JOIN booking.supplier_requests r ON r.id = i.supplier_request_id
GROUP BY i.quote_id, i.line_no, i.line_ref;

COMMENT ON VIEW booking.v_supplier_request_lines IS
    'bk-081 (AA-1357): per quote line, its supplier requests counted by status and the line''s supplier state: declined (any declined) > waiting (any open; due_at = the latest due time of the open ones) > price_changed (any confirmed at a new net) > confirmed > not_requested (every request cancelled). A line with no row asks no supplier (available by contract, or nothing to ask). The confirm gate of AA-1358 reads it.';

-- ── 4. Outbox: line.supplier_status ──────────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.outbox
    ADD COLUMN IF NOT EXISTS supplier_state TEXT,
    ADD COLUMN IF NOT EXISTS supplier_due_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS quote_id UUID;

COMMENT ON COLUMN booking.outbox.supplier_state IS
    'bk-081 (AA-1357): line.supplier_status, the line''s supplier state (waiting, confirmed, price_changed, declined, not_requested).';
COMMENT ON COLUMN booking.outbox.supplier_due_at IS
    'bk-081 (AA-1357): line.supplier_status, the latest due time of the line''s open supplier requests (waiting only).';
COMMENT ON COLUMN booking.outbox.quote_id IS
    'bk-081 (AA-1357): line.supplier_status, the B2B quote the state belongs to (the newest quote that carries the request). No FK: an event outlives the quote it names.';

ALTER TABLE booking.outbox DROP CONSTRAINT IF EXISTS outbox_event_type_chk;
ALTER TABLE booking.outbox ADD CONSTRAINT outbox_event_type_chk CHECK (event_type IN (
    'hold.expired', 'hold.extended', 'line.confirmed', 'line.declined', 'booking.cancelled',
    'booking.created_by_aa', 'booking.line_reduced', 'booking.fee_changed',
    'departure.guaranteed', 'departure.cancelled', 'departure.incident', 'departure.incident_cleared',
    'departure.at_risk', 'allotment.released', 'departure.updated', 'departure.fee_charged',
    'line.supplier_status',
    'supply.upsert', 'supply.deactivate'));

ALTER TABLE booking.outbox DROP CONSTRAINT IF EXISTS outbox_line_chk;
ALTER TABLE booking.outbox ADD CONSTRAINT outbox_line_chk CHECK (
    (event_type IN ('line.confirmed', 'line.declined', 'booking.line_reduced', 'line.supplier_status'))
        = (line_ref IS NOT NULL)
    AND (line_ref IS NULL OR length(line_ref) BETWEEN 1 AND 64));

ALTER TABLE booking.outbox DROP CONSTRAINT IF EXISTS outbox_supplier_chk;
ALTER TABLE booking.outbox ADD CONSTRAINT outbox_supplier_chk CHECK (
    ((event_type = 'line.supplier_status') = (supplier_state IS NOT NULL))
    AND (supplier_state IS NULL
         OR supplier_state IN ('waiting', 'confirmed', 'price_changed', 'declined', 'not_requested'))
    AND (supplier_due_at IS NULL OR supplier_state IS NOT DISTINCT FROM 'waiting')
    AND ((event_type = 'line.supplier_status') = (quote_id IS NOT NULL)));

-- ── 5. The policy parameters, version 1 ──────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b8100010', 'supplier_request_answer_hours', 1, '24'::jsonb, 'hours',
     DATE '2026-01-01', 'PR-33 R2: a supplier answers an AA request within 24 hours (gap analysis question 3).',
     'seed:bk-081'),
    ('00000000-0000-4000-8000-0000b8100020', 'supplier_request_first_reminder_hours', 1, '12'::jsonb, 'hours',
     DATE '2026-01-01', 'PR-33 R2: the first reminder 12 hours after the request (gap analysis question 3).',
     'seed:bk-081'),
    ('00000000-0000-4000-8000-0000b8100030', 'supplier_request_reminder_every_hours', 1, '8'::jsonb, 'hours',
     DATE '2026-01-01', 'PR-33 R2: then every 8 hours (reminders at 12 h and 20 h, then after the due time).',
     'seed:bk-081'),
    ('00000000-0000-4000-8000-0000b8100040', 'supplier_request_max_reminders', 1, '6'::jsonb, NULL,
     DATE '2026-01-01', 'PR-33 R2: at most 6 reminders per supplier request.', 'seed:bk-081')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-081' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S302 (PR-33 gap analysis question 3 default)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-081' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 6. Grants ────────────────────────────────────────────────────────────────────────────────────────────────────

GRANT USAGE, SELECT ON SEQUENCE booking.supplier_request_code_seq TO booking;
GRANT SELECT, INSERT, UPDATE ON booking.supplier_requests TO booking;
REVOKE DELETE, TRUNCATE ON booking.supplier_requests FROM booking;
GRANT SELECT, INSERT ON booking.supplier_request_items TO booking;
REVOKE UPDATE, DELETE, TRUNCATE ON booking.supplier_request_items FROM booking;
GRANT SELECT ON booking.v_supplier_request_lines TO booking;
REVOKE INSERT, UPDATE, DELETE ON booking.v_supplier_request_lines FROM booking;
GRANT EXECUTE ON FUNCTION booking.supplier_requests_guard() TO booking;
-- outbox: column-level INSERT (bk-022) for the three columns line.supplier_status writes.
GRANT INSERT (supplier_state, supplier_due_at, quote_id) ON booking.outbox TO booking;

-- ── 7. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('supplier_request_answer_hours', 'supplier_request_first_reminder_hours',
                                               'supplier_request_reminder_every_hours', 'supplier_request_max_reminders');
    IF n <> 4 THEN
        RAISE EXCEPTION 'bk-081: % approved version 1 rows of the supplier request parameters (4 expected)', n
            USING HINT = 'A key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-081', now(), 'AA-1357: supplier_requests (SR-) + supplier_request_items + v_supplier_request_lines, outbox line.supplier_status (supplier_state, supplier_due_at, quote_id), four supplier request policy parameters')
ON CONFLICT (version) DO NOTHING;

COMMIT;
