-- Migration crm-101: AA-1398 — a client can be erased while a closed trip of theirs keeps its accounting records; the
-- kept trip keeps the records, not the client.
-- crm-100 keeps a trip that carries an accounting record out of the trash for good (Accounting Law 88/2015 Art. 13(4),
-- 41(5)). crm.erase_subject (crm-038 text) refused a client erase while the client was on any trip that is not deleted
-- (CRM12), so such a client could never be erased within the legal 20 / 30 days (S310 retention review section 7.2;
-- Decree 13/2023 Art. 16, GDPR Art. 17). The accounting law needs the record, not the client's profile, nor the trip's
-- other content.
--
-- Owner: AA-Partner (api/migrations/101_crm_client_erase_closed_trips.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs (Migration Copy Guard). Key crm-101; if main moves, renumber: file name, this header,
-- Guard 0, the registration below, app/db.py REQUIRED_SCHEMA_VERSIONS (code PR) and the tests that name it
-- (git grep '101_' and 'crm-101').
--
-- What:
--   1. crm.client_erase_blocking_trips(traveler) -> uuid[]: the trips that refuse a client erase: every trip that is
--      not deleted, that the client is on, and that is open (inquiry, qualifying, proposal, booked, pre_departure,
--      travelling) or closed (completed, lost, cancelled) with an empty crm.trip_delete_blockers (it can be deleted:
--      the owner deletes it first, so its trip content goes with it as before). A closed trip whose delete block names
--      a record (an accounting record of crm-100, a signature, an AA booking) does not refuse. Invoker rights; no
--      tenant context raises (review fix: it answered "nothing blocks"). EXECUTE: crm_app (the trash asks it before a
--      client goes to the trash).
--   2. crm.client_erase_kept_trips(traveler) -> (trip_id, shared, codes): the closed trips that stay when the client
--      is erased (the trips of item 1's query whose delete block is not empty), whether another traveller is still on
--      the trip (shared), and the delete block codes (the receipt names them). Invoker; no tenant context raises.
--   3. crm.document_is_accounting_voucher(document) -> boolean: an invoice PDF on a trip with a numbered invoice, or a
--      supplier confirmation filed on a booking line that a supplier bill line bills. SECURITY DEFINER (the margin-role
--      policies hide supplier bill lines from an assistant and a job context), explicit app.tenant_id.
--   4. crm.client_erase_document_ids(traveler) -> uuid[]: the documents a client erase deletes (their S3 objects go
--      with them, app/lifecycle/erase.py asks the same function): the client's own documents, except an accounting
--      voucher on a kept trip (kept, its traveller link cleared); on a kept trip with no other traveller (sole) every
--      trip-level document (traveller NULL) except an accounting voucher; on a kept trip with other travellers
--      (shared) the documents rendered from the party (proposal_pdf, confirmation_pdf, voucher, traveller NULL).
--   5. crm.erase_subject: the crm-038 text with these changes.
--      a. Every live scope sets app.erase_scope = the scope with app.erasing (crm-100's guard lets only the tenant
--         scope of an offboarding agency delete an accounting record).
--      b. Traveller scope: the client's trips are locked FOR UPDATE before the CRM12 check (review fix: a lost trip
--         reopened to inquiry while the erase ran), CRM12 asks item 1. Ship gap guard (review fix): a kept trip is
--         erased only when the caller sets app.erase_kept_trips = 'on' (transaction-local; only app/lifecycle/erase.py
--         of the AA-1398 code PR sets it, after it lists the documents by item 4 and seals the bill-to of item 7).
--         Without it the crm-038 refusal stands: any trip of the client that is not deleted refuses (CRM12).
--      c. Traveller scope, the kept trips of item 2 (review fix, blocker: the trip-scoped content that names the
--         client stayed): on a SOLE kept trip the trip-scope steps run minus the accounting and evidence tables:
--         metric events, signature requests, codes, portal access, the proposals' links, accepted names and bodies
--         (proposal.body_enc := NULL; the proposal row, its price and its builder rows stay: invoices, schedule rows
--         and cancellation charges name it), the builder days' notes, the trip's form submissions unlinked (as the
--         trip erase does), its client links, call slots, dispatch rows, trip-level conversations and their messages
--         (supplier threads included), voucher details (booking_line_voucher), AI drafts, the ops release (the
--         supplier manifest), trip-level notes, tasks and workflow runs, the documents of item 4, the public booking
--         attempts, and the trip title is reset to a code title ('Trip ' and 8 characters of its id; the title is
--         pii:travel and free text). On a SHARED kept trip only what is rendered from the party list goes: the
--         documents of item 4, the ops release, AI drafts and the voucher details; every other trip-level item
--         stays with the other travellers (the title, notes, tasks, conversations and messages, the other trip
--         documents such as tickets, visa letters or waivers, proposal bodies and day notes, the trip's form
--         submissions, call slots, dispatch rows and workflow runs) and the receipt names each kind
--         (shared_trip_content, shared_content_kept in app/portability/subject.py). Why not
--         refuse on a shared trip: the owner has no way out (a closed kept trip cannot be deleted, and removing a
--         companion from a closed trip is not offered), so the client would never be erased; the generated documents
--         and the manifest are the content that lists every traveller. Stays on every kept trip: the trip row and
--         its stage history, invoices (the bill-to snapshot of item 7 included) and their lines, payments, refund
--         requests, payment schedule rows, cancellation charges, commissions and partner commissions, booking lines
--         with their money, AA requests and supplier bill lines, the accounting vouchers of item 3, and the signed
--         evidence (claim period). Free text kept with them (invoice memo, invoice line description, refund request
--         reason and decision note, cancellation charge reason, commission note) is part of the accounting record
--         and is named on the receipt (app/portability/subject.py) instead of being rewritten: an issued invoice is
--         sealed (CRM31) and a refund's reason is the voucher's explanation.
--      d. The result counts kept_trips, kept_trips_shared and kept_vouchers (keys outside the '<table>_kept'
--         evidence pattern: they are not deleted rows nor signed evidence); the content of kept trips adds to the
--         count of its table, the rewrites count as <table>_scrubbed.
--      Every other scope is the crm-038 text unchanged.
--   6. crm.proposal.body_enc is nullable (5c): NULL = erased with the client of a kept trip; the app shows an empty
--      body.
--   7. crm.invoice.bill_to_name_enc (pii:name, vault-sealed by the app with AAD invoice/bill_to_name_enc/invoice_id):
--      the bill-to name as issued (review fix: the invoice read the lead at view time, so after the erase a numbered
--      invoice showed no buyer). Set once (crm.guard_set_once: at issue, or by the client erase for an invoice issued
--      before this file), only on a numbered invoice; kept by the client erase under the accounting exception
--      (GDPR Art. 17(3)(b), the legal-obligation exception of the personal data law). The S310 review found the
--      Accounting Law's own buyer-name item repealed (Law 56/2024), but invoice content rules sit in Decree 123/2020
--      (as amended) and counsel has not confirmed them: keeping the name the invoice was issued to is the side that
--      holds either way. The CRM holds no buyer address or country in plain form, so the snapshot is the name only.
--   8. crm.ops_release_purge_chk unchanged: a kept trip's release is deleted (crm_owner passes crm.guard_ops_release,
--      as a trip erase's cascade does), not marked purged.
--
-- Behaviour on apply: none for the code running at apply time. The code on main does not set app.erase_kept_trips,
-- so every client erase it runs (an erasure request, a client purged from the trash) is refused on any trip not
-- deleted, exactly as crm-038 did; it never erases a kept trip with the old document list (which would delete a kept
-- voucher's S3 object and leave the trip-level documents' objects behind) nor before the bill-to is sealed. Once the
-- AA-1398 code PR is live, a client erase that crm-038 refused because of a closed trip that cannot be deleted runs
-- and erases that trip's content as above. Nothing is deleted or rewritten by the file. The guard can stay (the
-- caller states it handles kept trips); dropping it is a later contract file, never needed for correctness.
--
-- Class: contract (replaces crm.erase_subject, alters crm.proposal and crm.invoice, adds a constraint and a trigger to
-- crm.invoice; no '-- migrate:' directive). MIG-4: shipped in the migration-only PR with crm-100 (batch crm 100-101),
-- applied on Dev by Infra Migration Apply once every job table is idle, then the code PR (the trash pre-check of a
-- client, the document keys, the receipt, the bill-to snapshot, the empty proposal body). No new table (no DM-7.1
-- row); one new personal-data column (7, pii:name, the invoice's retention).
--
-- Rollback (a NEW forward migration): crm.erase_subject back to the crm-038 text; DROP FUNCTION
-- crm.client_erase_blocking_trips(uuid), crm.client_erase_kept_trips(uuid), crm.client_erase_document_ids(uuid),
-- crm.document_is_accounting_voucher(uuid); DROP TRIGGER invoice_bill_to_once ON crm.invoice; ALTER TABLE crm.invoice
-- DROP CONSTRAINT invoice_bill_to_chk, DROP COLUMN bill_to_name_enc; crm.proposal.body_enc SET NOT NULL only after no
-- row is NULL (an erased body cannot come back).
--
-- Runs as crm_owner (Migration Apply live-owner switch), one BEGIN … COMMIT block, no role DDL. Re-runnable (CREATE OR
-- REPLACE FUNCTION / TRIGGER, IF NOT EXISTS, DROP CONSTRAINT IF EXISTS, ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '5min';

-- ── Guard 0: runs as the owner, crm-100 landed, the key is free ──────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-101: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-100') THEN
        RAISE EXCEPTION 'crm-101: crm-100 (the accounting delete block) lands first';
    END IF;
    IF to_regprocedure('crm.erase_subject(text,uuid,uuid,boolean)') IS NULL
       OR to_regprocedure('crm.guard_set_once()') IS NULL THEN
        RAISE EXCEPTION 'crm-101: crm.erase_subject (crm-038) or crm.guard_set_once (crm-016) is missing';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-101' AND description NOT LIKE 'CRM client erase on closed trips:%') THEN
        RAISE EXCEPTION 'crm-101: the key crm-101 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The trips that refuse a client erase ──────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.client_erase_blocking_trips(p_traveler uuid) RETURNS uuid[]
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
BEGIN
    IF v_tenant IS NULL OR p_traveler IS NULL THEN
        RAISE EXCEPTION 'crm: client_erase_blocking_trips needs app.tenant_id and a client'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN (SELECT coalesce(array_agg(DISTINCT t.trip_id ORDER BY t.trip_id), '{}'::uuid[])
              FROM crm.trip_traveler tt
              JOIN crm.trip t ON t.tenant_id = tt.tenant_id AND t.trip_id = tt.trip_id
             WHERE tt.tenant_id = v_tenant AND tt.traveler_id = p_traveler AND t.deleted_at IS NULL
               AND (t.stage NOT IN ('completed', 'lost', 'cancelled')
                    OR cardinality(crm.trip_delete_blockers(t.trip_id)) = 0));
END;
$$;
REVOKE ALL ON FUNCTION crm.client_erase_blocking_trips(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.client_erase_blocking_trips(uuid) TO crm_app;
COMMENT ON FUNCTION crm.client_erase_blocking_trips(uuid) IS 'AA-1398 (crm-101): the trips that refuse the erase of this client (CRM12): not deleted, the client on it, and open (inquiry .. travelling) or closed with an empty crm.trip_delete_blockers (delete it first). A closed trip that keeps a record (accounting, signature, AA booking) stays without the client (crm.client_erase_kept_trips). Invoker rights; no tenant context raises.';

-- ── 2. The closed trips that stay when the client is erased ──────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.client_erase_kept_trips(p_traveler uuid)
    RETURNS TABLE (trip_id uuid, shared boolean, codes text[])
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
BEGIN
    IF v_tenant IS NULL OR p_traveler IS NULL THEN
        RAISE EXCEPTION 'crm: client_erase_kept_trips needs app.tenant_id and a client'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN QUERY
        SELECT k.trip_id, k.shared, k.codes
          FROM (SELECT t.trip_id,
                       EXISTS (SELECT 1 FROM crm.trip_traveler o
                                WHERE o.tenant_id = v_tenant AND o.trip_id = t.trip_id
                                  AND o.traveler_id <> p_traveler) AS shared,
                       crm.trip_delete_blockers(t.trip_id) AS codes
                  FROM crm.trip t
                 WHERE t.tenant_id = v_tenant AND t.deleted_at IS NULL
                   AND t.stage IN ('completed', 'lost', 'cancelled')
                   AND t.trip_id IN (SELECT tt.trip_id FROM crm.trip_traveler tt
                                      WHERE tt.tenant_id = v_tenant AND tt.traveler_id = p_traveler)) k
         WHERE cardinality(k.codes) > 0
         ORDER BY k.trip_id;
END;
$$;
REVOKE ALL ON FUNCTION crm.client_erase_kept_trips(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.client_erase_kept_trips(uuid) TO crm_app;
COMMENT ON FUNCTION crm.client_erase_kept_trips(uuid) IS 'AA-1398 (crm-101): the closed trips of this client that stay when the client is erased (crm.trip_delete_blockers not empty), whether another traveller is still on the trip (shared) and the delete block codes. crm.erase_subject scope traveler erases their content (sole) or what is rendered from the party (shared); the erasure receipt names them. Invoker rights; no tenant context raises.';

-- ── 3. An accounting voucher among the documents ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.document_is_accounting_voucher(p_document uuid) RETURNS boolean
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
BEGIN
    IF v_tenant IS NULL OR p_document IS NULL THEN
        RAISE EXCEPTION 'crm: document_is_accounting_voucher needs app.tenant_id and a document'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN EXISTS (
        SELECT 1 FROM crm.document d
         WHERE d.tenant_id = v_tenant AND d.document_id = p_document AND d.trip_id IS NOT NULL
           AND ((d.kind = 'invoice_pdf'
                 AND EXISTS (SELECT 1 FROM crm.invoice i
                              WHERE i.tenant_id = v_tenant AND i.trip_id = d.trip_id AND i.number IS NOT NULL))
                OR (d.kind = 'supplier_confirmation' AND d.booking_line_id IS NOT NULL
                    AND EXISTS (SELECT 1 FROM crm.supplier_bill_line l
                                 WHERE l.tenant_id = v_tenant AND l.booking_line_id = d.booking_line_id))));
END;
$$;
REVOKE ALL ON FUNCTION crm.document_is_accounting_voucher(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.document_is_accounting_voucher(uuid) TO crm_app;
COMMENT ON FUNCTION crm.document_is_accounting_voucher(uuid) IS 'AA-1398 (crm-101): true for an accounting voucher among the documents: an invoice PDF on a trip with a numbered invoice, or a supplier confirmation filed on a booking line a supplier bill line bills. The trash refuses it and a client erase keeps it (crm.client_erase_document_ids). SECURITY DEFINER (the margin-role policies hide supplier bill lines), explicit app.tenant_id; no tenant context raises.';

-- ── 4. The documents a client erase deletes ──────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.client_erase_document_ids(p_traveler uuid) RETURNS uuid[]
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
    v_kept uuid[];
    v_sole uuid[];
    v_shared uuid[];
BEGIN
    IF v_tenant IS NULL OR p_traveler IS NULL THEN
        RAISE EXCEPTION 'crm: client_erase_document_ids needs app.tenant_id and a client'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT coalesce(array_agg(k.trip_id), '{}'), coalesce(array_agg(k.trip_id) FILTER (WHERE NOT k.shared), '{}'),
           coalesce(array_agg(k.trip_id) FILTER (WHERE k.shared), '{}')
      INTO v_kept, v_sole, v_shared
      FROM crm.client_erase_kept_trips(p_traveler) k;
    RETURN (SELECT coalesce(array_agg(d.document_id ORDER BY d.document_id), '{}'::uuid[])
              FROM crm.document d
             WHERE d.tenant_id = v_tenant
               AND ((d.traveler_id = p_traveler
                     AND NOT (d.trip_id = ANY (v_kept) AND crm.document_is_accounting_voucher(d.document_id)))
                    OR (d.trip_id = ANY (v_sole) AND d.traveler_id IS NULL
                        AND NOT crm.document_is_accounting_voucher(d.document_id))
                    OR (d.trip_id = ANY (v_shared) AND d.traveler_id IS NULL
                        AND d.kind IN ('proposal_pdf', 'confirmation_pdf', 'voucher'))));
END;
$$;
REVOKE ALL ON FUNCTION crm.client_erase_document_ids(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.client_erase_document_ids(uuid) TO crm_app;
COMMENT ON FUNCTION crm.client_erase_document_ids(uuid) IS 'AA-1398 (crm-101): the documents the erase of this client deletes (app/lifecycle/erase.py deletes their S3 objects): their own documents except an accounting voucher on a kept trip; the trip-level documents of a kept trip they are the only traveller of, except an accounting voucher; the party documents (proposal_pdf, confirmation_pdf, voucher) of a kept trip shared with other travellers. Invoker rights; no tenant context raises.';

-- ── 6. A proposal body erased with the client of a kept trip ─────────────────────────────────────
ALTER TABLE crm.proposal ALTER COLUMN body_enc DROP NOT NULL;
COMMENT ON COLUMN crm.proposal.body_enc IS 'pii:free_text; the proposal text the agent wrote, AES-256-GCM under the tenant vault DEK (AAD tenant, proposal, body_enc, row id). NULL (AA-1398, crm-101): erased with the client of a closed trip kept for its records; the app shows an empty body.';

-- ── 7. The bill-to name as issued ────────────────────────────────────────────────────────────────
ALTER TABLE crm.invoice ADD COLUMN IF NOT EXISTS bill_to_name_enc bytea;
ALTER TABLE crm.invoice DROP CONSTRAINT IF EXISTS invoice_bill_to_chk;
ALTER TABLE crm.invoice ADD CONSTRAINT invoice_bill_to_chk
    CHECK (bill_to_name_enc IS NULL OR (octet_length(bill_to_name_enc) >= 30 AND number IS NOT NULL));
CREATE OR REPLACE TRIGGER invoice_bill_to_once BEFORE UPDATE ON crm.invoice
    FOR EACH ROW EXECUTE FUNCTION crm.guard_set_once('bill_to_name_enc');
COMMENT ON COLUMN crm.invoice.bill_to_name_enc IS 'pii:name; AA-1398 (crm-101): the bill-to name of a numbered invoice as issued (the trip lead''s display name), AES-256-GCM under the tenant vault DEK (AAD tenant, invoice, bill_to_name_enc, row id); set once (at issue, or by the client erase for an invoice issued before crm-101). The printable invoice and its PDF read it before the live lead. Kept with the invoice (accounting record, legal obligation exception); leaves with the agency.';

-- ── 5. crm.erase_subject: the crm-038 text, the traveller scope keeps closed trips without the client
CREATE OR REPLACE FUNCTION crm.erase_subject(p_scope text, p_subject uuid, p_profile_token uuid DEFAULT NULL,
                                             p_dry_run boolean DEFAULT true) RETURNS jsonb
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant uuid := NULLIF(current_setting('app.tenant_id', true), '')::uuid;
    v_actor text := COALESCE(current_setting('app.actor', true), '');
    v_counts jsonb := '{}'::jsonb;
    v_blockers text[];
    v_status text;
    v_has_token boolean;
    v_kept uuid[] := '{}';
    v_sole uuid[] := '{}';
    v_shared uuid[] := '{}';
    v_trip uuid;
    v_n bigint;
    v_step text[];
    v_left text[] := '{}';
    r record;
    -- Tables an agency erase keeps: the agency row (status offboarded), the destroyed key rows, the audit and its
    -- export registry and chain (crm-007: they leave with the partition drops / the archive), the erasure receipts,
    -- the lifecycle counts and the holds (ids and codes only), and (crm-026, AA-967) the portability export records
    -- and the data-request log (ids, codes, hashes and dates only; the offboarding code deletes the export objects).
    c_keep CONSTANT text[] := ARRAY['tenant', 'tenant_key', 'audit_event', 'audit_export_tenant',
                                    'audit_export_manifest', 'erasure_request', 'lifecycle_run', 'legal_hold',
                                    'export_job', 'data_request'];
BEGIN
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'crm: erase_subject needs app.tenant_id' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_dry_run IS NULL OR p_subject IS NULL THEN
        RAISE EXCEPTION 'crm: erase_subject needs a subject and dry_run true or false'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_scope NOT IN ('trip', 'traveler', 'task', 'note', 'document', 'relation', 'booking_line', 'agency_supplier',
                       'conversation', 'tenant') THEN
        RAISE EXCEPTION 'crm: erase_subject scope % is unknown', p_scope USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Hold rule 4g: serialise with hold placement. SHARE conflicts with the ROW EXCLUSIVE of an INSERT / UPDATE on
    -- crm.legal_hold: a hold placed now waits until this transaction ends; a hold being placed makes this wait, then
    -- the check below (a new snapshot: this function is VOLATILE) sees it.
    LOCK TABLE crm.legal_hold IN SHARE MODE;

    -- The subject must exist in this agency (FORCE RLS: crm_owner sees app.tenant_id's rows only).
    IF p_scope = 'trip' THEN
        -- FOR UPDATE: a row that would reference the subject (FOR KEY SHARE of its foreign key) waits until this erase
        -- ends, so nothing is attached to it between the hold check and the deletes (the hold guard triggers catch
        -- any other change).
        PERFORM 1 FROM crm.trip WHERE trip_id = p_subject FOR UPDATE;
    ELSIF p_scope = 'traveler' THEN
        SELECT profile_token_enc IS NOT NULL INTO v_has_token FROM crm.traveler WHERE traveler_id = p_subject
           FOR UPDATE;
        IF FOUND THEN
            -- crm-101: the client's trips are locked before the CRM12 check (a stage move locks its trip FOR UPDATE:
            -- a lost trip reopened to inquiry or an undo out of completed waits for this erase, or this erase sees it).
            PERFORM 1 FROM crm.trip t
             WHERE t.trip_id IN (SELECT tt.trip_id FROM crm.trip_traveler tt WHERE tt.traveler_id = p_subject)
             ORDER BY t.trip_id
               FOR UPDATE;
            FOUND := true;
        END IF;
    ELSIF p_scope = 'task' THEN
        PERFORM 1 FROM crm.task WHERE task_id = p_subject;
    ELSIF p_scope = 'note' THEN
        PERFORM 1 FROM crm.note WHERE note_id = p_subject;
    ELSIF p_scope = 'document' THEN
        PERFORM 1 FROM crm.document WHERE document_id = p_subject;
    ELSIF p_scope = 'relation' THEN
        PERFORM 1 FROM crm.traveler_relation WHERE relation_id = p_subject;
    ELSIF p_scope = 'booking_line' THEN
        PERFORM 1 FROM crm.booking_line WHERE booking_line_id = p_subject FOR UPDATE;
    ELSIF p_scope = 'agency_supplier' THEN
        SELECT kind INTO v_status FROM crm.agency_supplier WHERE agency_supplier_id = p_subject FOR UPDATE;
    ELSIF p_scope = 'conversation' THEN
        PERFORM 1 FROM crm.conversation WHERE conversation_id = p_subject FOR UPDATE;
    ELSE
        IF p_subject <> v_tenant THEN
            RAISE EXCEPTION 'crm: subject_not_found (a tenant erase names the agency of app.tenant_id)'
                USING ERRCODE = 'CRM13';
        END IF;
        SELECT status INTO v_status FROM crm.tenant WHERE tenant_id = v_tenant;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'crm: subject_not_found (% %)', p_scope, p_subject USING ERRCODE = 'CRM13';
    END IF;

    -- Hold rule 4e: any held row among those this erase would delete or update refuses it, dry run included.
    IF crm.erase_held(p_scope, p_subject, p_profile_token) THEN
        RAISE EXCEPTION 'crm: legal_hold (an active legal hold reaches a row the erase of % % would change)',
            p_scope, p_subject USING ERRCODE = 'CRM10';
    END IF;

    IF p_scope = 'trip' THEN
        v_blockers := crm.trip_delete_blockers(p_subject);
        IF cardinality(v_blockers) > 0 THEN
            RAISE EXCEPTION 'crm: delete_blocked %', array_to_string(v_blockers, ',') USING ERRCODE = 'CRM11';
        END IF;
    ELSIF p_scope = 'traveler' THEN
        -- crm-101 (AA-1398): only an open trip, or a closed trip that can still be deleted, refuses. A closed trip
        -- that keeps a record (crm.trip_delete_blockers: an accounting record, a signature, an AA booking) stays
        -- without the client: their own rows on it go below, the trip and its records stay.
        -- Ship gap guard (review fix): only a caller that sets app.erase_kept_trips = 'on' (app/lifecycle/erase.py of
        -- the AA-1398 code PR, which lists the kept vouchers and seals the bill-to first) gets that; any other caller
        -- (the code running between this apply and that deploy) keeps the crm-038 refusal of any trip not deleted.
        IF cardinality(crm.client_erase_blocking_trips(p_subject)) > 0
           OR (COALESCE(current_setting('app.erase_kept_trips', true), '') <> 'on'
               AND EXISTS (SELECT 1 FROM crm.trip_traveler tt JOIN crm.trip t ON t.trip_id = tt.trip_id
                            WHERE tt.traveler_id = p_subject AND t.deleted_at IS NULL)) THEN
            RAISE EXCEPTION 'crm: traveler_on_trip (an open trip, or a closed trip that can be deleted: delete it first)'
                USING ERRCODE = 'CRM12';
        END IF;
        IF v_has_token AND p_profile_token IS NULL THEN
            RAISE EXCEPTION 'crm: profile_token_required' USING ERRCODE = 'CRM15';
        END IF;
        -- Consistency guard (the database cannot open the encrypted pointer; the caller decrypted it from this row,
        -- bound by its AAD): every party row of the token is the F2 twin of one of the traveller's own party rows
        -- (same trip, same role).
        IF p_profile_token IS NOT NULL AND EXISTS (
            SELECT 1 FROM crm.trip_party p
             WHERE p.traveler_token = p_profile_token
               AND NOT EXISTS (SELECT 1 FROM crm.trip_traveler tt
                                WHERE tt.trip_id = p.trip_id AND tt.traveler_id = p_subject AND tt.role = p.role)) THEN
            RAISE EXCEPTION 'crm: profile_token_mismatch' USING ERRCODE = 'CRM15';
        END IF;
    ELSIF p_scope = 'agency_supplier' THEN
        -- crm-014: the built-in Adventure Asia row leaves only with the agency; a supplier lines still name stays.
        IF v_status = 'aa' THEN
            RAISE EXCEPTION 'crm: aa_supplier_builtin (the Adventure Asia row leaves with the agency only)'
                USING ERRCODE = 'CRM22';
        END IF;
        IF EXISTS (SELECT 1 FROM crm.booking_line l WHERE l.agency_supplier_id = p_subject) THEN
            RAISE EXCEPTION 'crm: supplier_in_use (booking lines name this supplier)' USING ERRCODE = 'CRM27';
        END IF;
    ELSIF p_scope = 'tenant' AND NOT p_dry_run AND v_status <> 'offboarding' THEN
        -- A dry run (the counts the owner sees before confirming) works on an active agency.
        RAISE EXCEPTION 'crm: tenant_not_offboarding (status %)', v_status USING ERRCODE = 'CRM14';
    END IF;

    IF NOT p_dry_run THEN
        PERFORM set_config('app.erasing', 'on', true);
        -- crm-101: which erase runs (crm-100 crm.guard_accounting_erase lets only scope tenant of an offboarding
        -- agency delete an accounting record).
        PERFORM set_config('app.erase_scope', p_scope, true);
    END IF;

    IF p_scope = 'trip' THEN
        -- crm-012: the trip's submissions let go of the trip and of its links first, then the links and slots go.
        -- crm-014: the trip's line money, then its lines. crm-015: the messages of its conversations, then those.
        -- crm-016: signatures, codes, portal access, payments, schedule rows and proposals before the links.
        -- crm-017: the trip's AA requests (the outage queue) before its lines.
        -- crm-019: the builder rows (picks, rules, options, blocks, days) before the proposals.
        -- crm-021: the trip's metric events (they name its proposals) first.
        -- crm-022: the version's prep packs before the proposals.
        -- crm-023: the dispatch attempts of the trip's dispatch rows before those rows.
        -- crm-024: the refund requests (they name payments) before the payments, the invoice lines and invoices after
        -- them (payments name invoices) and before the schedule rows and proposals.
        -- crm-025: the signed evidence (terms_acceptance, signature_event) has no key on the trip and stays (DM-7
        -- claim-period exception); the receipt counts it (*_kept). crm.lifecycle_purge_expired deletes it later.
        -- crm-038: the trip's workflow runs after its tasks (a task names the run that opened it).
        v_counts := jsonb_build_object(
            'terms_acceptance_kept', (SELECT count(*) FROM crm.terms_acceptance WHERE trip_id = p_subject),
            'signature_event_kept', (SELECT count(*) FROM crm.signature_event WHERE trip_id = p_subject));
        FOREACH v_step SLICE 1 IN ARRAY ARRAY[
            ['metric_event', 'trip_id = $1', ''],
            ['signature_request', 'trip_id = $1', ''],
            ['otp_challenge', 'trip_id = $1', ''],
            ['traveler_access', 'trip_id = $1', ''],
            ['refund_request', 'trip_id = $1', ''],
            ['payment', 'trip_id = $1', ''],
            ['invoice_line', 'trip_id = $1', ''],
            ['invoice', 'trip_id = $1', ''],
            ['payment_schedule', 'trip_id = $1', ''],
            ['selection', 'trip_id = $1', ''],
            ['option_rule', 'trip_id = $1', ''],
            ['option', 'trip_id = $1', ''],
            ['option_block', 'trip_id = $1', ''],
            ['proposal_day', 'trip_id = $1', ''],
            ['prep_pack_selection', 'trip_id = $1', ''],
            ['proposal', 'trip_id = $1', ''],
            ['form_submission', 'trip_id = $1', 'trip_id = NULL, client_link_id = NULL'],
            ['client_link', 'trip_id = $1', ''],
            ['meeting_slot', 'trip_id = $1', ''],
            ['dispatch_attempt', 'dispatch_id IN (SELECT q.dispatch_id FROM crm.dispatch_queue q '
                                 'WHERE q.trip_id = $1)', ''],
            ['dispatch_queue', 'trip_id = $1', ''],
            ['message', 'conversation_id IN (SELECT c.conversation_id FROM crm.conversation c WHERE c.trip_id = $1)', ''],
            ['conversation', 'trip_id = $1', ''],
            ['trip_commitment', 'trip_id = $1', ''],
            ['aa_request', 'trip_id = $1', ''],
            ['booking_line_money', 'booking_line_id IN (SELECT l.booking_line_id FROM crm.booking_line l '
                                   'WHERE l.trip_id = $1)', ''],
            ['booking_line', 'trip_id = $1', ''],
            ['document', 'trip_id = $1', ''],
            ['note', 'trip_id = $1', ''],
            ['task', 'trip_id = $1', ''],
            ['workflow_run', 'trip_id = $1', ''],
            ['trip_stage_history', 'trip_id = $1', ''],
            ['trip_party', 'trip_id = $1', ''],
            ['trip_traveler', 'trip_id = $1', ''],
            ['trip', 'trip_id = $1', '']
        ] LOOP
            v_counts := v_counts || jsonb_build_object(
                v_step[1] || CASE WHEN v_step[3] <> '' THEN '_unlinked' ELSE '' END,
                crm.erase_rows(v_step[1], v_step[2], p_subject, NULL, p_dry_run, NULLIF(v_step[3], '')));
        END LOOP;
    ELSIF p_scope = 'traveler' THEN
        -- crm-012: their call slots (also those their submissions booked) before the submissions, their links after.
        -- crm-015: the messages of their conversations, then those. crm-016: the name they typed to accept a proposal
        -- (the proposal's link names them; before their links go), their signatures, codes and portal access.
        -- crm-023: the dispatch attempts of their dispatch rows before those rows.
        -- crm-025: also the signatures they signed as a guardian (their access signed them); the signed evidence
        -- (terms_acceptance, signature_event) stays (DM-7 claim-period exception) and the receipt counts it.
        -- crm-038: the client's own tasks (special dates) and workflow runs, the tasks first.
        -- crm-101: the closed trips that keep a record stay (crm.client_erase_kept_trips). The client's own rows go
        -- here (a proposal of a kept trip loses their link with the link row; an accounting voucher of theirs on a
        -- kept trip stays, its traveller link cleared); then each kept trip's content goes below (sole: its trip-level
        -- content; shared: what is rendered from the party).
        SELECT coalesce(array_agg(k.trip_id), '{}'), coalesce(array_agg(k.trip_id) FILTER (WHERE NOT k.shared), '{}'),
               coalesce(array_agg(k.trip_id) FILTER (WHERE k.shared), '{}')
          INTO v_kept, v_sole, v_shared
          FROM crm.client_erase_kept_trips(p_subject) k;
        v_counts := jsonb_build_object(
            'terms_acceptance_kept', (SELECT count(*) FROM crm.terms_acceptance WHERE traveler_id = p_subject),
            'signature_event_kept', (SELECT count(*) FROM crm.signature_event
                                      WHERE traveler_id = p_subject OR signer_traveler_id = p_subject),
            'kept_trips', cardinality(v_kept),
            'kept_trips_shared', cardinality(v_shared),
            'kept_vouchers', (SELECT count(*) FROM crm.document d
                               WHERE d.trip_id = ANY (v_kept) AND crm.document_is_accounting_voucher(d.document_id)));
        -- crm-101: an accounting voucher of theirs on a kept trip stays: its traveller link is cleared first, so the
        -- document step below (traveler_id = $1) never reaches it. The trip-level documents of the kept trips that
        -- the erase removes (traveller NULL) go here, while the client's trip rows still name the kept trips. Together
        -- the two are the list of crm.client_erase_document_ids, which app/lifecycle/erase.py deletes the S3 objects
        -- of; the step list below stays the crm-038 list (app/portability/tables.py exports the same rows).
        v_counts := v_counts || jsonb_build_object('document_unlinked',
            crm.erase_rows('document', 'traveler_id = $1 AND document_id NOT IN '
                                       '(SELECT unnest(crm.client_erase_document_ids($1)))',
                           p_subject, NULL, p_dry_run, 'traveler_id = NULL'));
        v_n := crm.erase_rows('document', 'traveler_id IS NULL AND document_id IN '
                                          '(SELECT unnest(crm.client_erase_document_ids($1)))',
                              p_subject, NULL, p_dry_run);
        FOREACH v_step SLICE 1 IN ARRAY ARRAY[
            ['proposal', 'accepted_name_enc IS NOT NULL AND link_id IN (SELECT l.link_id FROM crm.client_link l '
                         'WHERE l.traveler_id = $1)', 'accepted_name_enc = NULL, accepted_name_erased_at = now()'],
            ['signature_request', 'traveler_id = $1 OR signer_traveler_id = $1', ''],
            ['otp_challenge', 'traveler_id = $1', ''],
            ['traveler_access', 'traveler_id = $1', ''],
            ['meeting_slot', 'traveler_id = $1 OR form_submission_id IN (SELECT s.submission_id '
                             'FROM crm.form_submission s WHERE s.traveler_id = $1)', ''],
            ['dispatch_attempt', 'dispatch_id IN (SELECT q.dispatch_id FROM crm.dispatch_queue q '
                                 'WHERE q.traveler_id = $1)', ''],
            ['dispatch_queue', 'traveler_id = $1', ''],
            ['message', 'conversation_id IN (SELECT c.conversation_id FROM crm.conversation c '
                        'WHERE c.traveler_id = $1)', ''],
            ['conversation', 'traveler_id = $1', ''],
            ['traveler_health', 'traveler_id = $1', ''],
            ['document', 'traveler_id = $1', ''],
            ['note', 'traveler_id = $1', ''],
            ['task', 'traveler_id = $1', ''],
            ['workflow_run', 'traveler_id = $1', ''],
            ['traveler_relation', 'from_traveler_id = $1 OR to_traveler_id = $1', ''],
            ['trip_traveler', 'traveler_id = $1', ''],
            ['trip_party', 'traveler_token = $2', ''],
            ['profile_history', 'traveler_token = $2', ''],
            ['traveler_profile', 'traveler_token = $2', ''],
            ['consent', 'traveler_id = $1', ''],
            ['form_submission', 'traveler_id = $1', ''],
            ['client_link', 'traveler_id = $1', ''],
            ['traveler', 'referrer_traveler_id = $1', 'referrer_traveler_id = NULL'],
            ['traveler', 'traveler_id = $1', '']
        ] LOOP
            -- crm-101: the steps are the crm-038 list (app/portability/tables.py exports the same rows). A proposal of
            -- a kept trip stays: its accepted name goes here, and the client_link step lets go of the client's link
            -- (crm-016 proposal_link_fk ON DELETE SET NULL; link_id is outside the proposal seals).
            v_counts := v_counts || jsonb_build_object(
                v_step[1] || CASE WHEN v_step[3] = '' THEN '' WHEN v_step[1] = 'proposal' THEN '_acceptance_name_erased'
                                  ELSE '_referrer_unlinked' END,
                crm.erase_rows(v_step[1], v_step[2], p_subject, p_profile_token, p_dry_run, NULLIF(v_step[3], '')));
        END LOOP;
        -- crm-101: 'document' counts every document the erase deletes (the trip-level ones above too). A dry run
        -- clears no voucher link, so its document step also counted the kept vouchers of the client (document_unlinked).
        v_counts := v_counts || jsonb_build_object('document', (v_counts->>'document')::bigint + v_n
            - CASE WHEN p_dry_run THEN (v_counts->>'document_unlinked')::bigint ELSE 0 END);
        -- crm-101: a kept trip the client was the only traveller of: the trip-scope steps minus the accounting
        -- records (invoices, lines, payments, refund requests, schedule rows, cancellation charges, commissions,
        -- booking lines and their money, AA requests, supplier bill lines), the signed evidence and the trip's stage
        -- history. Rows that name another client (traveller set) are theirs and stay. The proposal row stays (invoices,
        -- schedule rows and charges name it): its accepted name, link and body go.
        FOREACH v_trip IN ARRAY v_sole LOOP
            FOREACH v_step SLICE 1 IN ARRAY ARRAY[
                ['metric_event', 'trip_id = $1', '', 'metric_event'],
                ['proposal', 'trip_id = $1 AND accepted_name_enc IS NOT NULL',
                 'accepted_name_enc = NULL, accepted_name_erased_at = now()', 'proposal_acceptance_name_erased'],
                ['proposal', 'trip_id = $1 AND link_id IS NOT NULL', 'link_id = NULL', 'proposal_link_unlinked'],
                ['proposal', 'trip_id = $1 AND body_enc IS NOT NULL', 'body_enc = NULL', 'proposal_body_scrubbed'],
                ['proposal_day', 'trip_id = $1 AND notes_enc IS NOT NULL', 'notes_enc = NULL', 'proposal_day_scrubbed'],
                ['traveler_access', 'trip_id = $1 AND link_id IN (SELECT l.link_id FROM crm.client_link l '
                                    'WHERE l.trip_id = $1 AND l.traveler_id IS NULL)', 'link_id = NULL',
                 'traveler_access_unlinked'],
                ['form_submission', 'trip_id = $1', 'trip_id = NULL, client_link_id = NULL', 'form_submission_unlinked'],
                ['client_link', 'trip_id = $1 AND traveler_id IS NULL', '', 'client_link'],
                ['meeting_slot', 'trip_id = $1 AND traveler_id IS NULL', '', 'meeting_slot'],
                ['dispatch_attempt', 'dispatch_id IN (SELECT q.dispatch_id FROM crm.dispatch_queue q '
                                     'WHERE q.trip_id = $1 AND q.traveler_id IS NULL)', '', 'dispatch_attempt'],
                ['dispatch_queue', 'trip_id = $1 AND traveler_id IS NULL', '', 'dispatch_queue'],
                ['message', 'conversation_id IN (SELECT c.conversation_id FROM crm.conversation c '
                            'WHERE c.trip_id = $1 AND c.traveler_id IS NULL)', '', 'message'],
                ['conversation', 'trip_id = $1 AND traveler_id IS NULL', '', 'conversation'],
                ['booking_line_voucher', 'trip_id = $1', '', 'booking_line_voucher'],
                ['ai_draft', 'trip_id = $1', '', 'ai_draft'],
                ['ops_release', 'trip_id = $1', '', 'ops_release'],
                ['note', 'trip_id = $1 AND traveler_id IS NULL', '', 'note'],
                ['task', 'trip_id = $1 AND traveler_id IS NULL', '', 'task'],
                ['workflow_run', 'trip_id = $1 AND traveler_id IS NULL AND workflow_run_id NOT IN '
                                 '(SELECT k.workflow_run_id FROM crm.task k WHERE k.workflow_run_id IS NOT NULL)', '',
                 'workflow_run'],
                ['public_booking_attempt', 'trip_id = $1', '', 'public_booking_attempt'],
                ['trip', 'trip_id = $1',
                 'title = ''Trip '' || upper(left(replace(trip_id::text, ''-'', ''''), 8)), import_ref_bidx = NULL',
                 'trip_scrubbed']
            ] LOOP
                v_n := crm.erase_rows(v_step[1], v_step[2], v_trip, NULL, p_dry_run, NULLIF(v_step[3], ''));
                v_counts := v_counts || jsonb_build_object(v_step[4], coalesce((v_counts->>v_step[4])::bigint, 0) + v_n);
            END LOOP;
        END LOOP;
        -- crm-101: a kept trip with other travellers: what is rendered from the party list goes (the party documents
        -- went with crm.client_erase_document_ids above): the supplier manifest (ops release), the AI drafts and the
        -- voucher details (pick-up, drop-off, time, PNR, note). Every other trip-level item stays with the other
        -- travellers; the receipt names each kind (shared_trip_content, shared_content_kept).
        FOREACH v_trip IN ARRAY v_shared LOOP
            FOREACH v_step SLICE 1 IN ARRAY ARRAY[
                ['booking_line_voucher', 'trip_id = $1 AND num_nonnulls(pickup_enc, dropoff_enc, service_time, '
                                         'pnr_enc, note_enc) > 0',
                 'pickup_enc = NULL, dropoff_enc = NULL, service_time = NULL, pnr_enc = NULL, note_enc = NULL',
                 'booking_line_voucher_scrubbed'],
                ['ai_draft', 'trip_id = $1', '', 'ai_draft'],
                ['ops_release', 'trip_id = $1', '', 'ops_release']
            ] LOOP
                v_n := crm.erase_rows(v_step[1], v_step[2], v_trip, NULL, p_dry_run, NULLIF(v_step[3], ''));
                v_counts := v_counts || jsonb_build_object(v_step[4], coalesce((v_counts->>v_step[4])::bigint, 0) + v_n);
            END LOOP;
        END LOOP;
    ELSIF p_scope IN ('task', 'note', 'document') THEN
        v_counts := jsonb_build_object(p_scope,
            crm.erase_rows(p_scope, p_scope || '_id = $1', p_subject, NULL, p_dry_run));
    ELSIF p_scope = 'relation' THEN
        v_counts := jsonb_build_object('traveler_relation',
            crm.erase_rows('traveler_relation', 'relation_id = $1', p_subject, NULL, p_dry_run));
    ELSIF p_scope = 'booking_line' THEN
        -- crm-014: the trash purge of a planning line: its money, then the line. crm-017: its AA requests first (an
        -- agency line has none; an AA line never reaches the trash, the guard refuses it).
        v_counts := jsonb_build_object(
            'aa_request', crm.erase_rows('aa_request', 'booking_line_id = $1', p_subject, NULL, p_dry_run),
            'booking_line_money', crm.erase_rows('booking_line_money', 'booking_line_id = $1', p_subject, NULL, p_dry_run),
            'booking_line', crm.erase_rows('booking_line', 'booking_line_id = $1', p_subject, NULL, p_dry_run));
    ELSIF p_scope = 'agency_supplier' THEN
        v_counts := jsonb_build_object('agency_supplier',
            crm.erase_rows('agency_supplier', 'agency_supplier_id = $1', p_subject, NULL, p_dry_run));
    ELSIF p_scope = 'conversation' THEN
        -- crm-015: the trash purge of a conversation (an Unmatched one the agent deleted): its messages, then it. Kept
        -- attachments are documents of the trip / traveller and stay with them.
        v_counts := jsonb_build_object(
            'message', crm.erase_rows('message', 'conversation_id = $1', p_subject, NULL, p_dry_run),
            'conversation', crm.erase_rows('conversation', 'conversation_id = $1', p_subject, NULL, p_dry_run));
    ELSE
        -- The whole agency. Memberships are deleted as a platform action (crm-008 guard_member_write lets only an
        -- unscoped or platform context delete a member); the caller's actor is restored afterwards.
        PERFORM set_config('app.actor', 'platform:crm_offboarding', true);
        -- crm-013: the agency's CIS membership feed records (ids and codes) go first.
        -- crm-014: line money, lines and suppliers before the trips; the FX overrides before the members (set_by).
        -- crm-015: messages and conversations before the trips and travellers; saved replies, imports, the forward-in
        -- address and the mailboxes before the credentials and the members.
        -- crm-016: signatures, codes, portal access, payments, schedule rows, proposals and agreement versions first.
        -- crm-017: the Booking feed records and cursor, then the AA requests before the lines.
        -- crm-019: the builder rows before the proposals. crm-021: the metric events before the proposals and members.
        -- crm-022: the prep packs before the proposals; the message templates with the agency's mail settings.
        -- crm-023: the dispatch attempts before the dispatch rows.
        -- crm-024: refund requests, payments, invoice lines, invoices before the schedule rows; the payment methods and
        -- the invoice number sequence with the agency's settings.
        -- crm-025: the signed evidence (terms_acceptance, signature_event) leaves with the agency, before the
        -- signatures and the agreement versions.
        -- crm-027: the AA incident flags with the Booking feed records; the calendar feeds before the members.
        -- crm-033: the support sessions, then the grants (a grant names its owner) before the members.
        -- crm-038: the workflow runs after the tasks, then the rules (a run names its rule).
        FOREACH v_step SLICE 1 IN ARRAY ARRAY[
            ['membership_inbox', ''], ['inbox_events', ''], ['booking_feed_state', ''], ['incident_flag', ''],
            ['metric_event', ''],
            ['terms_acceptance', ''], ['signature_event', ''], ['signature_request', ''], ['otp_challenge', ''], ['traveler_access', ''],
            ['refund_request', ''], ['payment', ''], ['invoice_line', ''], ['invoice', ''],
            ['payment_schedule', ''], ['selection', ''], ['option_rule', ''], ['option', ''], ['option_block', ''],
            ['proposal_day', ''], ['prep_pack_selection', ''], ['proposal', ''], ['agreement_doc', ''],
            ['dispatch_attempt', ''], ['dispatch_queue', ''], ['message', ''], ['conversation', ''],
            ['trip_commitment', ''], ['aa_request', ''], ['booking_line_money', ''], ['booking_line', ''],
            ['agency_supplier', ''], ['document', ''], ['traveler_health', ''],
            ['note', ''], ['task', ''], ['workflow_run', ''], ['workflow_rule', ''], ['trip_stage_history', ''], ['trip_party', ''], ['trip_traveler', ''],
            ['traveler_relation', ''], ['consent', ''], ['meeting_slot', ''], ['form_submission', ''],
            ['client_link', ''], ['profile_history', ''],
            ['traveler_profile', ''], ['placeholder_map', 'optional'], ['llm_call', ''], ['trip', ''],
            ['traveler', 'unlink'], ['traveler', ''], ['intake_form', ''], ['form_definition', ''],
            ['saved_reply', ''], ['message_template', ''], ['mail_import', ''], ['ingest_address', ''], ['channel_account', ''],
            ['integration_credential', ''], ['fx_rate_override', ''], ['calendar_feed', ''],
            ['support_session', ''], ['support_grant', ''],
            ['payment_provider_account', ''], ['invoice_sequence', ''], ['tenant_settings', ''],
            ['member_invitation', 'optional'], ['owner_recovery_request', 'optional'],
            ['tenant_entitlement', 'optional'], ['member', '']
        ] LOOP
            CONTINUE WHEN v_step[2] = 'optional' AND to_regclass('crm.' || v_step[1]) IS NULL;
            IF v_step[2] = 'unlink' THEN
                v_counts := v_counts || jsonb_build_object('traveler_referrer_unlinked',
                    crm.erase_rows('traveler', 'referrer_traveler_id IS NOT NULL', p_subject, NULL, p_dry_run,
                                   'referrer_traveler_id = NULL'));
            ELSE
                v_counts := v_counts || jsonb_build_object(v_step[1],
                    crm.erase_rows(v_step[1], 'true', p_subject, NULL, p_dry_run));
            END IF;
        END LOOP;
        PERFORM set_config('app.actor', v_actor, true);
        -- Nothing of the agency may be left in a tenant table outside the keep list: a table added later that this
        -- function does not know fails the erase (rolled back) instead of keeping personal data silently.
        IF NOT p_dry_run THEN
            FOR r IN SELECT c.relname::text AS name
                       FROM pg_catalog.pg_class c
                       JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
                      WHERE c.relnamespace = 'crm'::regnamespace AND c.relkind IN ('r', 'p') AND NOT c.relispartition
                        AND c.relname <> ALL (c_keep) AND c.relname NOT LIKE 'audit_event%'
                      ORDER BY 1 LOOP
                IF NOT (SELECT relforcerowsecurity FROM pg_catalog.pg_class WHERE oid = ('crm.' || quote_ident(r.name))::regclass) THEN
                    v_left := v_left || r.name;  -- without FORCE RLS the owner would see every agency: refuse
                ELSE
                    EXECUTE format('SELECT EXISTS (SELECT 1 FROM crm.%I)', r.name) INTO v_has_token;
                    IF v_has_token THEN
                        v_left := v_left || r.name;
                    END IF;
                END IF;
            END LOOP;
            IF cardinality(v_left) > 0 THEN
                RAISE EXCEPTION 'crm: erase_incomplete (rows left in %)', array_to_string(v_left, ', ')
                    USING ERRCODE = 'CRM16';
            END IF;
        END IF;
    END IF;

    IF NOT p_dry_run THEN
        PERFORM set_config('app.erasing', '', true);
        PERFORM set_config('app.erase_scope', '', true);
    END IF;
    RETURN jsonb_build_object('scope', p_scope, 'dry_run', p_dry_run, 'counts', v_counts);
END;
$$;
REVOKE ALL ON FUNCTION crm.erase_subject(text, uuid, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION crm.erase_subject(text, uuid, uuid, boolean) TO crm_eraser;

COMMENT ON FUNCTION crm.erase_subject(text, uuid, uuid, boolean) IS 'AA-942 (crm-010, design §4.10, Fix B16), extended by AA-943 (crm-012) to client_link and meeting_slot, by AA-978 (crm-013) to membership_inbox (agency scope), by AA-944 (crm-014) to the ledger (trip and agency scopes: booking_line_money, booking_line; agency scope: agency_supplier, fx_rate_override; new scopes booking_line and agency_supplier for the trash purge), by AA-945 (crm-015) to mail (trip, traveller and agency scopes: message, conversation; agency scope: saved_reply, mail_import, ingest_address, channel_account; new scope conversation for the trash purge), by AA-946 (crm-016) to the lifecycle tables (trip and agency scopes: signature_request, otp_challenge, traveler_access, payment, payment_schedule, proposal; traveller scope: signature_request, otp_challenge, traveler_access, and the typed acceptance name of the proposals their links carried (accepted_name_enc := NULL); agency scope: agreement_doc) by AA-947 (crm-017) to the AA lines (trip, booking_line and agency scopes: aa_request; agency scope: inbox_events, booking_feed_state) by AA-949 (crm-019) to the proposal builder (trip and agency scopes: selection, option_rule, option, option_block, proposal_day) by AA-950 (crm-021) to crm.metric_event (trip and agency scopes) by AA-951 (crm-022) to crm.prep_pack_selection (trip and agency scopes) and crm.message_template (agency scope) by AA-993 G4b (crm-023) to crm.dispatch_attempt (trip, traveller and agency scopes, before crm.dispatch_queue) and by AA-952 (crm-024) to the invoices and payments (trip and agency scopes: crm.refund_request before crm.payment, crm.invoice_line and crm.invoice after it and before crm.payment_schedule; agency scope: crm.payment_provider_account, crm.invoice_sequence) and by AA-955 (crm-025) to the signed evidence (agency scope: crm.terms_acceptance, crm.signature_event; trip and traveller scopes KEEP them, DM-7 claim-period exception, and count them as terms_acceptance_kept / signature_event_kept; traveller scope also erases the signatures the traveller signed as a guardian) and by AA-967 (crm-026) to the keep list of the agency scope (crm.export_job, crm.data_request: receipts without personal data) and by AA-961 (crm-027) to the agency scope (crm.incident_flag, crm.calendar_feed) and by AA-971 (crm-033) to the agency scope (crm.support_session, then crm.support_grant) and by AA-959 (crm-038) to the workflow tables (trip scope: crm.workflow_run after crm.task; traveller scope: crm.task and crm.workflow_run of the client; agency scope: crm.workflow_run then crm.workflow_rule after crm.task): the only hard-delete path of agency data. Scopes trip, traveler (needs the decrypted F2 profile token), task, note, document, relation, booking_line, agency_supplier, conversation, tenant (status offboarding, except a dry run; every tenant table except the keep list). Used by the trash purge and by erasure / offboarding (which skip the trash). Refuses: CRM10 legal_hold (the hold rule: any held row among those the erase would delete or update, crm.erase_held), CRM11 delete_blocked, CRM12 traveler_on_trip, CRM13 subject_not_found, CRM14 tenant_not_offboarding, CRM15 profile token, CRM16 erase_incomplete, CRM22 the Adventure Asia supplier row, CRM27 a supplier lines name. Never touches audit_event. Takes LOCK TABLE crm.legal_hold IN SHARE MODE first (serialised with hold placement). EXECUTE: crm_eraser only (SET LOCAL ROLE inside the lifecycle context). crm-101 (AA-1398): every live scope sets app.erase_scope (crm-100: only scope tenant of an offboarding agency deletes an accounting record); the traveller scope locks the client''s trips and refuses (CRM12) only while crm.client_erase_blocking_trips names a trip (an open trip, or a closed trip that can still be deleted) when the caller set app.erase_kept_trips = on (app/lifecycle/erase.py), else on any trip not deleted as crm-038; a closed trip that keeps a record (crm.client_erase_kept_trips) stays without the client: on a trip they are the only traveller of, its trip-level content goes (the trip-scope steps minus the accounting records, the vouchers and the signed evidence; the title becomes a code title), on a shared trip what is rendered from the party goes (party documents, ops release, AI drafts, voucher details); the result counts kept_trips, kept_trips_shared and kept_vouchers.';

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF to_regprocedure('crm.client_erase_blocking_trips(uuid)') IS NULL
       OR to_regprocedure('crm.client_erase_kept_trips(uuid)') IS NULL
       OR to_regprocedure('crm.client_erase_document_ids(uuid)') IS NULL
       OR to_regprocedure('crm.document_is_accounting_voucher(uuid)') IS NULL
       OR position('client_erase_kept_trips' IN pg_get_functiondef('crm.erase_subject(text,uuid,uuid,boolean)'::regprocedure)) = 0
       OR position('app.erase_scope' IN pg_get_functiondef('crm.erase_subject(text,uuid,uuid,boolean)'::regprocedure)) = 0
       OR (SELECT attnotnull FROM pg_attribute WHERE attrelid = 'crm.proposal'::regclass AND attname = 'body_enc')
       OR NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'crm.invoice'::regclass
                         AND attname = 'bill_to_name_enc' AND NOT attisdropped)
       OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'crm.invoice'::regclass
                         AND tgname = 'invoice_bill_to_once') THEN
        RAISE EXCEPTION 'crm-101: the client erase on closed trips is not complete';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-101', now(), 'CRM client erase on closed trips: a closed trip that keeps a record no longer refuses the client erase (CRM12) and keeps the records, not the client: its content goes, the bill-to name is kept on the invoice (AA-1398)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
