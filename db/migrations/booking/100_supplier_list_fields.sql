-- Migration bk-100: AA-1430 — the real DMC list: supplier fields for the trade-fair list, old DMCs hidden (never
-- deleted) and mapped to the supplier that replaces them.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/100_supplier_list_fields.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: the business owner loads the real DMC list (the 2026 trade-fair sheets). The supplier record has no place for
-- the countries a DMC serves, where the contact came from or how far the talks went, and the old DMCs of the test
-- years must leave the pickers without losing their tours, bookings and bills (tech lead 17/12: hidden, never deleted).
--
-- What (all additive for the running code: new columns are nullable or default to an empty list):
--   1. booking.suppliers, new columns:
--        countries_served  text[] NOT NULL DEFAULT '{}'  ISO-2 codes of the countries the DMC sells (its own country
--                          stays country_code); at most 60.
--        lead_source       text  a code of booking.supplier_profile_option kind lead_source (trade fair, referral,
--                          existing); null = not recorded.
--        lead_source_note  text  e.g. the fair and stand (1-200).
--        contact_stage     text  a code of kind contact_stage (to contact, contacted, in talks, contracted, not
--                          pursued); null = not recorded.
--        specialties       text[] NOT NULL DEFAULT '{}'  short free labels (adventure, cycling, ...); at most 20.
--        contact_channel2  text  a second way to reach the contact (WhatsApp, WeChat, LINE, ...; 1-200). pii:contact.
--        document_url      text  a link to the DMC's documents (profile, brochure); http(s) only.
--        hidden_at / hidden_by / hidden_reason  an old DMC taken out of every picker (its history stays); all or none.
--        merged_into       uuid  the supplier of the new list that replaces a hidden one (FK, never itself); only
--                          on a hidden supplier.
--   2. booking.supplier_profile_option: kinds lead_source and contact_stage (CHECK replaced) and their 8 seed rows.
--   3. booking.v_supply_suppliers (bk-073, contract supply.supplier.v1, read by the CIS content workspace) appends
--      two columns: hidden (boolean) and merged_into (uuid), so the CIS supplier picker can leave hidden suppliers out
--      and follow an old name to its replacement. The seven columns of bk-073 stay first and unchanged (append-only);
--      SELECT stays with booking and cis_app, and cis_app still reads nothing behind the view.
--   4. The DMC list import batches (tech lead 18/12): booking.supplier_import_batches (one row per apply: who, when,
--      the file's sha256 and name, the counts; undone_by / undone_at once "Undo this batch" ran) and
--      booking.supplier_import_changes (one row per supplier change of a batch: created, updated, hidden or
--      re-pointed, with the stored values before and after), so the batch can be undone field by field. Never deleted.
--   5. Two Pricing > Policy parameters, section hotels (supplier contracting), approved by the pricing group: version 1
--      made by the migration ('seed:bk-100'), submitted and approved by another actor:
--        supplier_name_match_pct     85      (%) a DMC list row whose cleaned name is at least this similar to a
--                                            supplier of the same country is a possible duplicate the person
--                                            resolves (link or create new); never merged on its own;
--        supplier_free_mail_domains  [...]   e-mail domains shared by many companies (gmail.com, ...): a contact
--                                            e-mail on one of them never matches two suppliers as one company.
--   6. Register bk-100.
--
-- Class: contract (root ADR 0017 d3): it alters an existing table, replaces a CHECK, inserts config rows, changes a
-- cross-owner contract view and adds two new tables. MIG-4:
-- shipped alone in a migration-only PR, applied on Dev by Infra Migration Apply once every job table is idle (root ADR
-- 0017a), then the AA-1430 code PR raises readiness to bk-100. The running code reads and writes none of it; the CIS
-- reader selects its columns by name, so the two appended view columns change nothing for it until CIS reads them.
-- DM-6.1: contact_channel2 pii:contact; hidden_reason and lead_source_note pii:free_text; the rest conf:commercial.
-- The import change rows hold supplier values (before / after: pii:contact, pii:name); the batch filename is
-- pii:free_text. DM-7.1: the two import tables are kept as long as the suppliers they changed (their retention row in
-- the root data standards, follow-up of the code PR); supplier rows as before.
-- Locks: ACCESS EXCLUSIVE on suppliers (about 70 rows), supplier_profile_option (15 rows) and v_supply_suppliers for
-- the length of this file, plus the policy INSERTs; the import tables are new; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- CREATE INDEX IF NOT EXISTS, ON CONFLICT DO NOTHING, CREATE OR REPLACE VIEW with the same columns. A re-run of bk-073
-- after this file would drop the two view columns, which PostgreSQL refuses: DB Migrate never re-runs a registered
-- file, and the test re-runs drop the view right before bk-073 (tests/integration/conftest.py
-- run_073_dropping_later_view), then this file appends the columns again.
-- Number: bk-100 (bk-099 is the last on main). If it moves, tools/github/mig_number.py renumbers the file name, this
-- header, the seed actor, the registration and the tests that name it (git grep '100_' and 'bk-100').
-- Rollback (DB Migrate run-script as bk_owner, after the code is reverted): DROP TABLE
-- booking.supplier_import_changes, booking.supplier_import_batches; DELETE the seed:bk-100 policy events and versions;
-- DROP the new suppliers columns, CHECKs and index; DELETE the seed:bk-100 option rows; the bk-067 kind CHECK; the
-- view: DROP VIEW booking.v_supply_suppliers, then the bk-073 view text and its two SELECT grants (CREATE OR REPLACE
-- cannot drop columns); DELETE the bk-100 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-100: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.supplier_profile_option') IS NULL THEN
        RAISE EXCEPTION 'bk-100: needs bk-067 (supplier profile options) first';
    END IF;
    IF to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-100: needs the pricing policy (bk-050) first';
    END IF;
    IF to_regclass('booking.v_supply_suppliers') IS NULL THEN
        RAISE EXCEPTION 'bk-100: needs bk-073 (booking.v_supply_suppliers for CIS) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-100' AND description NOT LIKE 'AA-1430:%') THEN
        RAISE EXCEPTION 'bk-100: the key bk-100 is already held by another migration (not AA-1430): renumber one';
    END IF;
END $$;

-- ── 1. Supplier fields of the real DMC list ──────────────────────────────────────────────────────────────────────

ALTER TABLE booking.suppliers
    ADD COLUMN IF NOT EXISTS countries_served text[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS lead_source text,
    ADD COLUMN IF NOT EXISTS lead_source_note text,
    ADD COLUMN IF NOT EXISTS contact_stage text,
    ADD COLUMN IF NOT EXISTS specialties text[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS contact_channel2 text,
    ADD COLUMN IF NOT EXISTS document_url text,
    ADD COLUMN IF NOT EXISTS hidden_at timestamptz,
    ADD COLUMN IF NOT EXISTS hidden_by text,
    ADD COLUMN IF NOT EXISTS hidden_reason text,
    ADD COLUMN IF NOT EXISTS merged_into uuid;

ALTER TABLE booking.suppliers DROP CONSTRAINT IF EXISTS suppliers_merged_into_fk;
ALTER TABLE booking.suppliers ADD CONSTRAINT suppliers_merged_into_fk
    FOREIGN KEY (merged_into) REFERENCES booking.suppliers (id) ON DELETE RESTRICT;

-- Shapes only; the API checks the codes against booking.supplier_profile_option and the countries against
-- booking.countries.
ALTER TABLE booking.suppliers DROP CONSTRAINT IF EXISTS suppliers_list_fields_chk;
ALTER TABLE booking.suppliers ADD CONSTRAINT suppliers_list_fields_chk CHECK (
    cardinality(countries_served) <= 60
    AND array_position(countries_served, NULL) IS NULL
    AND array_to_string(countries_served, ',') ~ '^([A-Z]{2}(,[A-Z]{2})*)?$'
    AND (lead_source IS NULL OR lead_source ~ '^[a-z][a-z0-9_]{1,39}$')
    AND (contact_stage IS NULL OR contact_stage ~ '^[a-z][a-z0-9_]{1,39}$')
    AND (lead_source_note IS NULL OR char_length(btrim(lead_source_note)) BETWEEN 1 AND 200)
    AND cardinality(specialties) <= 20
    AND array_position(specialties, NULL) IS NULL
    AND (contact_channel2 IS NULL OR char_length(btrim(contact_channel2)) BETWEEN 1 AND 200)
    AND (document_url IS NULL OR (document_url ~* '^https?://[^\s]+$' AND char_length(document_url) <= 2000)));

ALTER TABLE booking.suppliers DROP CONSTRAINT IF EXISTS suppliers_hidden_chk;
ALTER TABLE booking.suppliers ADD CONSTRAINT suppliers_hidden_chk CHECK (
    (hidden_at IS NULL) = (hidden_by IS NULL)
    AND (hidden_at IS NULL) = (hidden_reason IS NULL)
    AND (hidden_by IS NULL OR char_length(hidden_by) BETWEEN 1 AND 128)
    AND (hidden_reason IS NULL OR char_length(btrim(hidden_reason)) BETWEEN 1 AND 300)
    AND (merged_into IS NULL OR (hidden_at IS NOT NULL AND merged_into <> id)));

-- Step 11 picks the DMCs serving a country.
CREATE INDEX IF NOT EXISTS suppliers_countries_served_idx ON booking.suppliers USING gin (countries_served);

COMMENT ON COLUMN booking.suppliers.countries_served IS
    'conf:commercial; bk-100 (AA-1430): ISO-2 codes of the countries the supplier sells; a DMC often serves several; its own country is country_code.';
COMMENT ON COLUMN booking.suppliers.lead_source IS
    'conf:commercial; bk-100 (AA-1430): where the contact came from, a code of booking.supplier_profile_option kind lead_source; null = not recorded.';
COMMENT ON COLUMN booking.suppliers.lead_source_note IS
    'pii:free_text; bk-100 (AA-1430): a note on the source: the fair, the stand, who referred.';
COMMENT ON COLUMN booking.suppliers.contact_stage IS
    'conf:commercial; bk-100 (AA-1430): how far the talks went, a code of booking.supplier_profile_option kind contact_stage; null = not recorded.';
COMMENT ON COLUMN booking.suppliers.specialties IS
    'conf:commercial; bk-100 (AA-1430): short labels of what the supplier is good at, at most 20.';
COMMENT ON COLUMN booking.suppliers.contact_channel2 IS
    'pii:contact; bk-100 (AA-1430): a second way to reach the main contact, a messaging app and handle.';
COMMENT ON COLUMN booking.suppliers.document_url IS
    'conf:commercial; bk-100 (AA-1430): a link to the supplier''s documents, company profile or brochure.';
COMMENT ON COLUMN booking.suppliers.hidden_at IS
    'bk-100 (AA-1430): set when an old supplier is hidden: it leaves every picker, its tours, bookings, bills and audit history stay. Never deleted (tech lead 17/12).';
COMMENT ON COLUMN booking.suppliers.hidden_reason IS
    'pii:free_text; bk-100 (AA-1430): why the supplier was hidden.';
COMMENT ON COLUMN booking.suppliers.merged_into IS
    'bk-100 (AA-1430): the supplier of the new list that replaces this hidden one (old name -> new); only on a hidden supplier, never itself.';

-- ── 2. The new choices, as data an administrator edits ───────────────────────────────────────────────────────────

ALTER TABLE booking.supplier_profile_option DROP CONSTRAINT IF EXISTS supplier_profile_option_kind_chk;
ALTER TABLE booking.supplier_profile_option ADD CONSTRAINT supplier_profile_option_kind_chk CHECK (
    kind IN ('contact_role', 'terms_basis', 'terms_method', 'lead_source', 'contact_stage'));

INSERT INTO booking.supplier_profile_option (id, kind, code, label_en, label_vi, position, created_by, updated_by)
VALUES
    ('00000000-0000-4000-8000-0000b1430101', 'lead_source', 'trade_fair', 'Trade fair', 'Hội chợ', 10,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430102', 'lead_source', 'referral', 'Referral', 'Giới thiệu', 20,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430103', 'lead_source', 'existing', 'Existing partner', 'Đối tác cũ', 30,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430111', 'contact_stage', 'to_contact', 'To contact', 'Cần liên hệ', 10,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430112', 'contact_stage', 'contacted', 'Contacted', 'Đã liên hệ', 20,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430113', 'contact_stage', 'in_talks', 'In talks', 'Đang trao đổi', 30,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430114', 'contact_stage', 'contracted', 'Contract signed', 'Đã ký hợp đồng', 40,
     'seed:bk-100', 'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430115', 'contact_stage', 'not_pursued', 'Not pursued', 'Không theo đuổi', 50,
     'seed:bk-100', 'seed:bk-100')
ON CONFLICT DO NOTHING;

-- ── 3. Hidden suppliers in the supplier list for CIS (supply.supplier.v1, columns appended) ──────────────────────

CREATE OR REPLACE VIEW booking.v_supply_suppliers WITH (security_barrier = true) AS
SELECT s.id,
       s.code,
       s.company_name,
       s.categories,
       s.country_code::text AS country_code,
       s.status,
       s.updated_at,
       s.hidden_at IS NOT NULL AS hidden,
       s.merged_into
  FROM booking.suppliers s;

COMMENT ON VIEW booking.v_supply_suppliers IS
    'bk-073 (AA-1148), contract supply.supplier.v1: the identity of every AA supplier (id, code, company name, '
    'categories, country, status, updated_at) for the CIS content workspace, which stores the id as a soft key '
    '(raw_tours.supplier_id); bk-100 (AA-1430) appended hidden (an old supplier out of every picker, its links stay) '
    'and merged_into (the supplier that replaces a hidden one). Never a contact, note, legal / tax / payment detail, '
    'bank account or price. SELECT to cis_app. Columns append-only.';

REVOKE INSERT, UPDATE, DELETE ON booking.v_supply_suppliers FROM booking;
GRANT SELECT ON booking.v_supply_suppliers TO booking;
GRANT SELECT ON booking.v_supply_suppliers TO cis_app;

-- ── 4. The DMC list import batches (undo field by field) ─────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.supplier_import_batches (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    file_sha256 TEXT NOT NULL,
    filename    TEXT,
    counts      JSONB NOT NULL,
    created_by  TEXT NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    undone_by   TEXT,
    undone_at   TIMESTAMPTZ,
    CONSTRAINT supplier_import_batches_sha_chk CHECK (file_sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT supplier_import_batches_text_chk CHECK (
        (filename IS NULL OR char_length(btrim(filename)) BETWEEN 1 AND 200)
        AND char_length(btrim(created_by)) BETWEEN 1 AND 128
        AND (undone_by IS NULL OR char_length(btrim(undone_by)) BETWEEN 1 AND 128)),
    CONSTRAINT supplier_import_batches_counts_chk CHECK (
        jsonb_typeof(counts) = 'object' AND length(counts::text) <= 2000),
    CONSTRAINT supplier_import_batches_undone_chk CHECK ((undone_at IS NULL) = (undone_by IS NULL))
);

CREATE INDEX IF NOT EXISTS supplier_import_batches_created_idx ON booking.supplier_import_batches (created_at DESC);

CREATE TABLE IF NOT EXISTS booking.supplier_import_changes (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    batch_id    UUID NOT NULL REFERENCES booking.supplier_import_batches (id) ON DELETE RESTRICT,
    seq         INTEGER NOT NULL,
    supplier_id UUID NOT NULL REFERENCES booking.suppliers (id) ON DELETE RESTRICT,
    sheet_row   INTEGER,
    kind        TEXT NOT NULL,
    before      JSONB,
    after       JSONB NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT supplier_import_changes_seq_uq UNIQUE (batch_id, seq),
    CONSTRAINT supplier_import_changes_kind_chk CHECK (kind IN ('created', 'updated', 'hidden', 'repointed')),
    CONSTRAINT supplier_import_changes_shape_chk CHECK (
        seq >= 1
        AND (sheet_row IS NULL OR sheet_row >= 2)
        AND jsonb_typeof(after) = 'object'
        AND (before IS NULL OR jsonb_typeof(before) = 'object')
        AND (kind = 'created') = (before IS NULL))
);

CREATE INDEX IF NOT EXISTS supplier_import_changes_supplier_idx ON booking.supplier_import_changes (supplier_id);

COMMENT ON TABLE booking.supplier_import_batches IS
    'bk-100 (AA-1430, tech lead 18/12): one row per apply of a DMC list: who, when, the file sha256 and name, the counts; undone_by / undone_at once Undo this batch ran. Kept as long as the suppliers it changed; never deleted.';
COMMENT ON COLUMN booking.supplier_import_batches.filename IS
    'pii:free_text; bk-100 (AA-1430): the uploaded file name as given.';
COMMENT ON COLUMN booking.supplier_import_batches.counts IS
    'conf:commercial; bk-100 (AA-1430): the row counts of the run (new, matched, unchanged, possible duplicates, conflicting, invalid, hidden) and what apply did.';
COMMENT ON TABLE booking.supplier_import_changes IS
    'bk-100 (AA-1430): one row per supplier change of a DMC list import batch (created, updated, hidden, re-pointed) with the stored values before and after, so the batch can be undone field by field. Never deleted.';
COMMENT ON COLUMN booking.supplier_import_changes.before IS
    'pii:contact; also pii:name; bk-100 (AA-1430): the changed supplier columns as stored before the import (null for a created supplier).';
COMMENT ON COLUMN booking.supplier_import_changes.after IS
    'pii:contact; also pii:name; bk-100 (AA-1430): the changed supplier columns as the import wrote them.';

-- ── 5. The match settings of the DMC list import, version 1 ──────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b1430210', 'supplier_name_match_pct', 1, '85'::jsonb, '%', DATE '2026-01-01',
     'AA-1430 (tech lead 18/12): a DMC list row this similar to a supplier name of the same country is a possible duplicate the person resolves.',
     'seed:bk-100'),
    ('00000000-0000-4000-8000-0000b1430220', 'supplier_free_mail_domains', 1,
     '["126.com", "163.com", "aol.com", "daum.net", "gmail.com", "gmx.com", "gmx.de", "googlemail.com", "hotmail.com", "icloud.com", "live.com", "mail.com", "mail.ru", "me.com", "msn.com", "naver.com", "outlook.com", "proton.me", "protonmail.com", "qq.com", "yahoo.co.uk", "yahoo.com", "yahoo.com.vn", "yandex.com", "yandex.ru", "ymail.com", "zoho.com"]'::jsonb,
     NULL, DATE '2026-01-01',
     'AA-1430 (tech lead 18/12): e-mail domains many companies share; a contact e-mail on one never matches a DMC list row to a supplier.',
     'seed:bk-100')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-100' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead 18/12 (DMC list duplicate detection: seeded default, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-100' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── Grants ───────────────────────────────────────────────────────────────────────────────────────────────────────

-- The table grants of bk-008 (suppliers: SELECT, INSERT, UPDATE) cover the new columns; supplier_profile_option keeps
-- its bk-067 grants (no DELETE, code and kind never updated). The import tables: insert and read; a batch only gains
-- its undo mark; never deleted.

REVOKE ALL ON booking.supplier_import_batches FROM booking;
GRANT SELECT, INSERT ON booking.supplier_import_batches TO booking;
GRANT UPDATE (undone_by, undone_at) ON booking.supplier_import_batches TO booking;
REVOKE ALL ON booking.supplier_import_changes FROM booking;
GRANT SELECT, INSERT ON booking.supplier_import_changes TO booking;

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n FROM pg_constraint c
     WHERE c.conrelid = 'booking.suppliers'::regclass AND c.convalidated
       AND c.conname IN ('suppliers_list_fields_chk', 'suppliers_hidden_chk', 'suppliers_merged_into_fk');
    IF n <> 3 THEN
        RAISE EXCEPTION 'bk-100: % of the 3 new supplier constraints exist and are validated', n;
    END IF;
    SELECT count(*) INTO n FROM booking.supplier_profile_option WHERE created_by = 'seed:bk-100';
    IF n <> 8 THEN
        RAISE EXCEPTION 'bk-100: % of the 8 seeded supplier profile options exist', n;
    END IF;
    IF NOT has_column_privilege('booking', 'booking.suppliers', 'hidden_at', 'UPDATE')
       OR NOT has_column_privilege('booking', 'booking.suppliers', 'countries_served', 'INSERT')
       OR has_table_privilege('booking', 'booking.suppliers', 'DELETE')
       OR has_table_privilege('booking', 'booking.supplier_profile_option', 'DELETE') THEN
        RAISE EXCEPTION 'bk-100: role booking writes the new supplier columns and never deletes a supplier or a choice';
    END IF;
    IF (SELECT array_agg(column_name::text ORDER BY ordinal_position) FROM information_schema.columns
         WHERE table_schema = 'booking' AND table_name = 'v_supply_suppliers')
       IS DISTINCT FROM ARRAY['id', 'code', 'company_name', 'categories', 'country_code', 'status', 'updated_at',
                              'hidden', 'merged_into'] THEN
        RAISE EXCEPTION 'bk-100: booking.v_supply_suppliers is not the seven bk-073 columns plus hidden, merged_into';
    END IF;
    SELECT count(DISTINCT p.param_key) INTO n
      FROM booking.pricing_policy p
      JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
     WHERE p.version_no = 1 AND p.param_key IN ('supplier_name_match_pct', 'supplier_free_mail_domains');
    IF n <> 2 THEN
        RAISE EXCEPTION 'bk-100: % of the 2 seeded parameters have an approved version 1', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF NOT has_table_privilege('booking', 'booking.supplier_import_changes', 'INSERT')
       OR has_table_privilege('booking', 'booking.supplier_import_changes', 'UPDATE')
       OR has_table_privilege('booking', 'booking.supplier_import_changes', 'DELETE')
       OR has_table_privilege('booking', 'booking.supplier_import_batches', 'DELETE')
       OR has_column_privilege('booking', 'booking.supplier_import_batches', 'counts', 'UPDATE')
       OR NOT has_column_privilege('booking', 'booking.supplier_import_batches', 'undone_at', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-100: role booking inserts import batches and changes, marks a batch undone, never deletes';
    END IF;
    IF NOT has_table_privilege('cis_app', 'booking.v_supply_suppliers', 'SELECT')
       OR has_table_privilege('cis_app', 'booking.v_supply_suppliers', 'UPDATE')
       OR has_table_privilege('cis_app', 'booking.suppliers', 'SELECT') THEN
        RAISE EXCEPTION 'bk-100: cis_app reads booking.v_supply_suppliers, never writes it and never reads behind it';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-100', now(), 'AA-1430: supplier countries_served, lead_source (+ note), contact_stage, specialties, contact_channel2, document_url, hidden_at/by/reason, merged_into, profile option kinds lead_source and contact_stage, v_supply_suppliers columns hidden and merged_into, supplier_import_batches and supplier_import_changes, parameters supplier_name_match_pct and supplier_free_mail_domains')
ON CONFLICT (version) DO NOTHING;

COMMIT;
