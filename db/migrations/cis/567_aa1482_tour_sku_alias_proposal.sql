-- migrate: expand
-- Migration 567: AA-1482 (S322; business owner rule of 24/12/2026: a tour SKU is CC-AAA-YYNNN from 12/2026) — the
-- old SKUs a tour keeps answering to, and the dry run that proposes each live tour's new SKU.
--
-- Why. A tour's SKU moves from CC-XXX-NNN to CC-AAA-YYNNN. The photo folders and the staff sheets still carry the old
-- code until they are renamed, so the old code must keep naming the same tour. And the new code can only be worked out
-- for some tours: the rest need a person, with the reason written down.
--
-- What:
--   1. silver_aa_internal.tour_sku_alias, one row per old SKU and tour:
--        sku_key     the old SKU as it is compared (spaces collapsed, upper case); primary key with group_key: two tours
--                    that shared one SKU each keep it, so it stays ambiguous and no reader gives it to one of them
--        group_key   the tour: COALESCE(source_group_id, tour_id) of raw_tours, so it survives a new version
--        created_by, created_at
--   2. silver_aa_internal.tour_sku_proposal, one row per live tour, replaced whole by each run of the job kind
--      tour_sku_proposal (a dry run: it never writes raw_tours.sku):
--        group_key     the tour (as above); primary key
--        tour_id       the live version read
--        current_sku   the SKU it had when read (NULL: none)
--        proposed_sku  the new SKU, only when state is proposed
--        state         proposed | undecided (a person decides) | current (already in the new format)
--        reason        why it is undecided (a stable code), only when state is undecided
--        detail        what was read: the day-1 places, codes, where each code comes from, the tours it clashes with
--        job_id        the shared.job row of the run (no foreign key: jobs are deleted after their own window)
--        computed_at
--   3. GRANT cis_app: SELECT, INSERT on the aliases; SELECT, INSERT, DELETE on the proposals.
--   4. Register 567.
--
-- PII (DM-6.1): none. SKUs, place names and tour ids; created_by is an actor id, never an e-mail.
--
-- Retention (DM-7.1). tour_sku_alias: kept while the tour exists (a few hundred short rows). tour_sku_proposal: only
-- the newest run (each run replaces every row). Rows in root data standards Part B section 7, in the root PR of this
-- change (merged before the Infra copy).
--
-- Class: expand (root ADR 0017 d3): two new tables with their constraints and indexes, grants to the owner's runtime
-- role, comments on new objects and the registration; no existing object changes, no seed row, no DO block, no REVOKE.
-- Expand file: ships with the code that reads it (ADR 0017). The settings of the SKU format ship in the same PR (568).
--
-- Behaviour on apply: none. Both tables are empty and only the code of this PR reads them.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. Two CREATE TABLE and one index (new objects), no foreign key. lock_timeout 5s. One transaction, idempotent.
--
-- Rollback (a new forward migration, after the code is reverted): DROP both tables (a destructive file, DRY RUN).

BEGIN;

SET LOCAL lock_timeout = '5s';

CREATE TABLE IF NOT EXISTS silver_aa_internal.tour_sku_alias (
    sku_key     text         NOT NULL,
    group_key   uuid         NOT NULL,
    created_by  text         NOT NULL,
    created_at  timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT tour_sku_alias_pkey PRIMARY KEY (sku_key, group_key),
    CONSTRAINT tour_sku_alias_key_chk CHECK (sku_key = upper(btrim(sku_key)) AND char_length(sku_key) BETWEEN 3 AND 200),
    CONSTRAINT tour_sku_alias_created_by_chk CHECK (char_length(created_by) BETWEEN 1 AND 128)
);

CREATE INDEX IF NOT EXISTS tour_sku_alias_group_idx ON silver_aa_internal.tour_sku_alias (group_key);

COMMENT ON TABLE silver_aa_internal.tour_sku_alias IS
    'AA-1482 (CIS 567): the old SKUs a tour still answers to after it took a new-format SKU, so photo folders and '
    'sheets with the old code keep matching. An old SKU of two tours names neither. Kept while the tour exists (DM-7.1).';
COMMENT ON COLUMN silver_aa_internal.tour_sku_alias.group_key IS
    'AA-1482 (567): COALESCE(source_group_id, tour_id) of silver_aa_internal.raw_tours: the tour, not one version.';

CREATE TABLE IF NOT EXISTS silver_aa_internal.tour_sku_proposal (
    group_key     uuid         NOT NULL,
    tour_id       uuid         NOT NULL,
    current_sku   text,
    proposed_sku  text,
    state         text         NOT NULL,
    reason        text,
    detail        jsonb        NOT NULL DEFAULT '{}'::jsonb,
    job_id        uuid,
    computed_at   timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT tour_sku_proposal_pkey PRIMARY KEY (group_key),
    CONSTRAINT tour_sku_proposal_state_chk CHECK (state IN ('proposed', 'undecided', 'current')),
    CONSTRAINT tour_sku_proposal_sku_chk CHECK ((state = 'proposed') = (proposed_sku IS NOT NULL)),
    CONSTRAINT tour_sku_proposal_reason_chk CHECK ((state = 'undecided') = (reason IS NOT NULL)),
    CONSTRAINT tour_sku_proposal_detail_chk CHECK (jsonb_typeof(detail) = 'object')
);

CREATE UNIQUE INDEX IF NOT EXISTS tour_sku_proposal_sku_uidx
    ON silver_aa_internal.tour_sku_proposal (proposed_sku) WHERE proposed_sku IS NOT NULL;

COMMENT ON TABLE silver_aa_internal.tour_sku_proposal IS
    'AA-1482 (CIS 567): the newest dry run of the new-format SKUs, one row per live tour, replaced whole by the job '
    'kind tour_sku_proposal. A proposal only: raw_tours.sku is never written from here by the job (DM-7.1).';
COMMENT ON COLUMN silver_aa_internal.tour_sku_proposal.reason IS
    'AA-1482 (567): why a person must decide this tour (a code of services/content_workspace/sku_proposal.py).';

GRANT SELECT, INSERT ON silver_aa_internal.tour_sku_alias TO cis_app;
GRANT SELECT, INSERT, DELETE ON silver_aa_internal.tour_sku_proposal TO cis_app;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('567', now(), 'AA-1482: silver_aa_internal.tour_sku_alias (the old SKUs a tour still answers to) and '
                      'silver_aa_internal.tour_sku_proposal (the newest dry run of the new-format SKUs)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
