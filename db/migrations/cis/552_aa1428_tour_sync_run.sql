-- migrate: expand
-- Migration 552: AA-1428 (S314; tech lead 16/12/2026: what changes a tour spreads to many apps and agencies, so the
-- system itself must keep it in step and prove it) — the stored runs of the tour sync check, and how each rerun wave
-- was closed.
--
-- Why. When the text of a live tour changes, its atoms, Segments, scores, routes, places, photos, caches and marks must
-- follow. On 16/12/2026 that was proved by hand with 81 read-only queries. The AA-1428 code PR makes them one registry
-- (services/tour_sync/) that a job runs every night, after the pipeline goes quiet and on demand, and a rerun wave can
-- only close after a run that passed. Both need a record.
--
-- What:
--   1. shared.tour_sync_run, one row per finished run:
--        run_id          uuid primary key
--        trigger         schedule (the nightly run) | after_change (the queue drained after a change) | manual
--        job_id          the shared.job row that ran it (no foreign key: jobs are deleted after their own window)
--        requested_by    admin:<admin_users.id> of who asked for it (manual), else NULL
--        started_at, finished_at
--        status          passed   every check that must be zero is zero, and every one of them could run
--                        failed   at least one check that must be zero is not
--                        not_ready   nothing failed, but the pipeline was still working or a check could not run, so
--                                    the run proves nothing
--        queue_open      pipeline jobs queued or running when the run started
--        failing         how many checks failed
--        checks          array, one entry per check: id, severity, state (ok, differs, skipped, error), n, examples
--                        (at most 10 ids), ms. Ids and numbers only, never tour text.
--   2. shared.rerun_wave_close, at most one row per wave (written by POST /admin/waves/{id}/close):
--        wave_id         the wave (removed with it)
--        closed_by       admin:<admin_users.id>
--        run_id          the passing run the close rests on, NULL for an override (no foreign key: runs expire first)
--        override_reason the written reason of an administrator who closed without a passing run
--        failing         the ids and counts that differed at that moment
--      A separate table, not columns of shared.rerun_wave: this file then changes no existing object.
--   3. GRANT cis_app: SELECT, INSERT, DELETE on the runs (the job removes old ones), SELECT, INSERT on the closes (the
--      default privileges of CIS 245 may give more; an expand file cannot revoke, and no code changes a close).
--   4. Register 552.
--
-- PII (DM-6.1). override_reason is free text typed by staff about a wave (10-1000 characters); no customer data is
-- expected there. closed_by / requested_by are actor ids, never an e-mail. No tenant column (platform operations).
--
-- Retention (DM-7.1). shared.tour_sync_run: the window of the setting cis.ops.tour_sync_keep_days (90 days, seeded with
-- its reader in the code PR), deleted by the job kind tour_sync_check itself at the end of a run, the newest run always
-- kept (the pattern of CIS 317). shared.rerun_wave_close: kept with its wave (a few rows a
-- month). Rows in root data standards Part B section 7, in the root PR of this change (merged before the Infra copy).
--
-- Class: expand (root ADR 0017 d3): two new tables with their constraints and indexes, grants to the owner's runtime
-- role, comments on new objects and the registration; no existing object changes, no seed row, no DO block, no REVOKE.
-- Migration-only PR (MIG-4). The settings of the check are the next file, shipped with their readers in the code PR.
--
-- Behaviour on apply: none. Both tables are empty and nothing reads them until the code PR ships.
--
-- Number. 552 on 16/12/2026: CIS main max is 551. If the owner main max + 1 differs at merge, renumber with
-- tools/github/mig_number.py (root).
--
-- Locks. Two CREATE TABLE and their indexes (new objects); one foreign key to shared.rerun_wave (a SHARE ROW EXCLUSIVE
-- lock on that small table for the instant of the CREATE). lock_timeout 5s. One transaction, idempotent.
--
-- Rollback (a new forward migration, after the code PR is reverted): DROP both tables (a destructive file, DRY RUN).
--
-- X1. One BEGIN … COMMIT block, no role switch. Migration Apply runs cis/ files as cis_owner, the owner of schema shared.

BEGIN;

SET LOCAL lock_timeout = '5s';

CREATE TABLE IF NOT EXISTS shared.tour_sync_run (
    run_id        uuid         NOT NULL DEFAULT gen_random_uuid(),
    trigger       text         NOT NULL,
    job_id        uuid,
    requested_by  text,
    started_at    timestamptz  NOT NULL,
    finished_at   timestamptz  NOT NULL DEFAULT now(),
    status        text         NOT NULL,
    queue_open    integer      NOT NULL DEFAULT 0,
    failing       integer      NOT NULL DEFAULT 0,
    checks        jsonb        NOT NULL DEFAULT '[]'::jsonb,
    CONSTRAINT tour_sync_run_pkey PRIMARY KEY (run_id),
    CONSTRAINT tour_sync_run_trigger_chk CHECK (trigger IN ('schedule', 'after_change', 'manual')),
    CONSTRAINT tour_sync_run_requested_by_chk CHECK (requested_by IS NULL OR char_length(requested_by) BETWEEN 1 AND 128),
    CONSTRAINT tour_sync_run_status_chk CHECK (status IN ('passed', 'failed', 'not_ready')),
    CONSTRAINT tour_sync_run_counts_chk CHECK (queue_open >= 0 AND failing >= 0),
    CONSTRAINT tour_sync_run_result_chk CHECK ((status = 'failed') = (failing > 0)
                                               AND (status <> 'passed' OR queue_open = 0)),
    CONSTRAINT tour_sync_run_time_chk CHECK (finished_at >= started_at),
    CONSTRAINT tour_sync_run_checks_chk CHECK (jsonb_typeof(checks) = 'array' AND octet_length(checks::text) <= 262144)
);

CREATE INDEX IF NOT EXISTS tour_sync_run_started_idx ON shared.tour_sync_run (started_at DESC);

COMMENT ON TABLE shared.tour_sync_run IS
    'AA-1428 (CIS 552): the finished runs of the tour sync check (job kind tour_sync_check, services/tour_sync/): '
    'whether everything derived from the live tours matches the text they serve. Ids and counts only. Deleted after '
    'cis.ops.tour_sync_keep_days by the job itself; the newest run is always kept (DM-7.1).';
COMMENT ON COLUMN shared.tour_sync_run.status IS
    'AA-1428 (552): passed (every must-be-zero check ran and is zero, with the queue empty) | failed (at least one is '
    'not zero) | not_ready (nothing failed, but the pipeline was working or a check could not run).';
COMMENT ON COLUMN shared.tour_sync_run.checks IS
    'AA-1428 (552): [{id, severity, state (ok | differs | skipped | error), n, examples, ms}], one entry per check.';

CREATE TABLE IF NOT EXISTS shared.rerun_wave_close (
    wave_id          uuid         NOT NULL,
    closed_at        timestamptz  NOT NULL DEFAULT now(),
    closed_by        text         NOT NULL,
    run_id           uuid,
    override_reason  text,
    failing          jsonb        NOT NULL DEFAULT '[]'::jsonb,
    CONSTRAINT rerun_wave_close_pkey PRIMARY KEY (wave_id),
    CONSTRAINT rerun_wave_close_wave_fk FOREIGN KEY (wave_id) REFERENCES shared.rerun_wave (id) ON DELETE CASCADE,
    CONSTRAINT rerun_wave_close_closed_by_chk CHECK (char_length(closed_by) BETWEEN 1 AND 128),
    CONSTRAINT rerun_wave_close_reason_chk CHECK (override_reason IS NULL
                                                  OR char_length(btrim(override_reason)) BETWEEN 10 AND 1000),
    CONSTRAINT rerun_wave_close_basis_chk CHECK ((run_id IS NULL) <> (override_reason IS NULL)),
    CONSTRAINT rerun_wave_close_failing_chk CHECK (jsonb_typeof(failing) = 'array')
);

COMMENT ON TABLE shared.rerun_wave_close IS
    'AA-1428 (CIS 552): how each rerun wave was closed: on a passing tour sync run (run_id) or by an administrator with '
    'a written reason (override_reason) and the checks that differed then (failing). Kept with its wave (DM-7.1).';
COMMENT ON COLUMN shared.rerun_wave_close.closed_by IS
    'AA-1428 (552): admin:<admin_users.id> of the person who closed the wave. Never an e-mail.';

GRANT SELECT, INSERT, DELETE ON shared.tour_sync_run TO cis_app;
GRANT SELECT, INSERT ON shared.rerun_wave_close TO cis_app;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('552', now(), 'AA-1428: shared.tour_sync_run (the runs of the tour sync check) and shared.rerun_wave_close (how '
                      'a rerun wave was closed)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
