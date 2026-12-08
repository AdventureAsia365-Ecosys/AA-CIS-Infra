-- Migration crm-097: the CRM thresholds, targets and windows that were still code constants become CRM settings the
-- tech lead edits on the CIS Platform > Settings page (CRM tab), for every agency or (most of them) for one agency
-- (tech lead S279: every threshold, limit, target, interval and cap is an admin-editable setting, never a code literal;
-- S300 UI audit: CRM batches 2, 3, 5, 7 and 8 found the remaining ones).
--
-- Owner: AA-Partner (api/migrations/097_crm_thresholds_settings.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-097 (renumbered from crm-101 by the session coordinator; crm-096, the mail role
-- mailboxes setting, lands first); if the numbers move, renumber: file name, this header, Guard 0 and the
-- registration below, and the tests that name it (git grep '097_' and 'crm-097').
--
-- What:
--   1. Nineteen crm.setting_definition rows (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guides in app/platform_settings/guides.json; readers shipped in
--      this PR). Each default is the value the code used until now, so nothing changes on apply:
--        area pipeline       crm.pipeline.quiet_days (3), crm.pipeline.stalled_days (14),
--                            crm.pipeline.first_reply_hours (2), crm.pipeline.digest_hour (7);
--        area reports        crm.reports.success_targets (json, the "How the CRM is working for you" targets),
--                            crm.reports.ready_again_months (9);
--        area duty           crm.duty.reveal_reason_threshold (5), crm.duty.reveal_hourly_limit (60, platform only),
--                            crm.duty.window_choices_days (json [1, 7, 14]), crm.duty.window_default_days (7);
--        area limits         crm.limits.price_rules_max (50), crm.limits.inclusion_lines_max (60),
--                            crm.limits.inclusion_library_max (200), crm.limits.visa_documents_max (40);
--        area staff_console  crm.staff_console.board_window_choices_days (json [14, 30, 60, 120]),
--                            crm.staff_console.board_window_default_days (60), crm.staff_console.board_past_days (14),
--                            crm.staff_console.purge_warning_days (7), crm.staff_console.breakglass_default_minutes
--                            (60) (all platform only: the AA staff console is not an agency's).
--   2. Register crm-097.
--
-- Behaviour on apply: none for running code (the readers serve the compiled defaults, the same values, until a value
-- is approved).
--
-- Class: contract (INSERT of config rows into an existing table; no '-- migrate:' directive). Shipped with its readers
-- in the code PR like crm-088, crm-090, crm-092 and crm-095: the readers fall back to the compiled defaults and
-- readiness does not wait for crm-097 (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no
-- crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key IN (the nineteen keys above), as crm_owner.
--
-- Runs as crm_owner (the crm-064 definition guard allows only the owner), one BEGIN … COMMIT block, no role DDL.
-- Re-runnable (ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, the key is free ──────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-097: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-097: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-097' AND description NOT LIKE 'CRM thresholds settings:%') THEN
        RAISE EXCEPTION 'crm-097: the key crm-097 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The threshold settings ────────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.pipeline.quiet_days", "app": "crm", "area": "pipeline", "label": "Pipeline: days before an open trip counts as quiet", "description": "An open trip with no activity (no message, note, task or stage move) for more than this many days is quiet: its pipeline card shows \"Quiet n d\", the trip page says so, and the report \"How the CRM is working for you\" counts the quiet trips that have no open task. An administrator may give one agency its own value. Read by app/stages.py (pipeline board and trip) and app/reports/service.py.", "value_type": "int", "unit": "days", "min_value": 1, "max_value": 60, "allowed_values": null, "default_value": 3, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.pipeline.stalled_days", "app": "crm", "area": "pipeline", "label": "Reports: days in one stage before a trip counts as stalled", "description": "An open trip that has stayed in the same pipeline stage for more than this many days counts as stalled in the agency's Reports (the open-trips table, \"stalled\" and \"stalled and not waiting on anyone\"). The page's help text shows the number. An administrator may give one agency its own value. Read by app/reports/service.py.", "value_type": "int", "unit": "days", "min_value": 2, "max_value": 365, "allowed_values": null, "default_value": 14, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.pipeline.first_reply_hours", "app": "crm", "area": "pipeline", "label": "New inquiry: hours to the reply task's due time", "description": "When an inquiry arrives through the agency's form, the CRM opens a \"Reply to the new inquiry\" task for the trip owner, due this many hours later; once that time passes the task is overdue on Tasks and in the morning e-mail. An administrator may give one agency its own value. Read by app/intake/process.py.", "value_type": "int", "unit": "hours", "min_value": 1, "max_value": 168, "allowed_values": null, "default_value": 2, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.pipeline.digest_hour", "app": "crm", "area": "pipeline", "label": "Morning task e-mail: hour of the day (agency time)", "description": "The hour of the day, in the agency's time zone, when each member gets the morning e-mail with the number of their overdue, today's and upcoming tasks (only when the owner switched the e-mail on). 0 is midnight, 23 is 11 pm. Tasks shows the time. An administrator may give one agency its own hour. Read by app/workflows/tick.py.", "value_type": "int", "unit": "hour", "min_value": 0, "max_value": 23, "allowed_values": null, "default_value": 7, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.reports.success_targets", "app": "crm", "area": "reports", "label": "Reports: targets of \"How the CRM is working for you\"", "description": "The target of each measure in the Reports section \"How the CRM is working for you\": {target: number}, one target per measure. A target missing from the object leaves its measure without one (the page shows the value only). Targets and units: budget_band_share (%, at least), first_reply_median (minutes, at most), quiet_leads (trips, at most), upgrade_rate (%, at least), messages_per_won_lead (messages per booked trip, median, at most), text_quote_minutes (text proposal from start to sent, median minutes, at most), cost_known_share (booked trips whose every line has a known sell and cost, %, at least), deposit_48h_share (%, at least), ops_release_errors (count, at most), overdue_before_departure (count, at most), signed_before_departure_share (%, at least), overdue_claims (expected commissions past their due date, count, at most), ai_drafts_light_edit_share (%, at least). A percentage is 0 to 100, a count or minutes 0 to 10080. An administrator may give one agency its own targets. Read by app/reports/service.py.", "value_type": "json", "unit": null, "min_value": 0, "max_value": 10080, "allowed_values": null, "default_value": {"budget_band_share": 80, "first_reply_median": 120, "quiet_leads": 0, "upgrade_rate": 20, "messages_per_won_lead": 3, "text_quote_minutes": 2, "cost_known_share": 100, "deposit_48h_share": 70, "ops_release_errors": 0, "overdue_before_departure": 0, "signed_before_departure_share": 100, "overdue_claims": 0, "ai_drafts_light_edit_share": 60}, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.reports.ready_again_months", "app": "crm", "area": "reports", "label": "\"Ready to travel again\": months after the last trip", "description": "A client whose last completed trip returned more than this many months ago, with no open trip, gets the system tag \"Ready to travel again\" (the tag coverage and the automations that use it read the same rule). An administrator may give one agency its own value. Read by app/tags/model.py.", "value_type": "int", "unit": "months", "min_value": 1, "max_value": 60, "allowed_values": null, "default_value": 9, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.duty.reveal_reason_threshold", "app": "crm", "area": "duty", "label": "Opening many travellers: count above which a reason is required", "description": "When a member opens the names and contact details of more than this many travellers at once (Travelling now, a departure's supplier list), they must pick a reason, which goes into the agency's access log. Up to this many, the reason is taken as duty of care. A supplier list with dietary or mobility details always needs a reason. 0 asks for a reason every time. An administrator may give one agency its own value. Read by app/duty/service.py and app/travel_ops/departures.py.", "value_type": "int", "unit": "travellers", "min_value": 0, "max_value": 50, "allowed_values": null, "default_value": 5, "scope_kind": "platform+tenant", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.duty.reveal_hourly_limit", "app": "crm", "area": "duty", "label": "Opening travellers: most a member may open in an hour", "description": "How many traveller records or files one member may open in a sliding hour (one-field reveals and bulk opens together). A bulk open that would pass it is refused (429 reveal_rate_limited) before anything is decrypted, and crossing it sends AA operations one alert per member and hour. Travelling now shows the number. Read by app/duty/service.py and app/observability/reveal_meter.py.", "value_type": "int", "unit": "per hour", "min_value": 5, "max_value": 1000, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.duty.window_choices_days", "app": "crm", "area": "duty", "label": "Travelling now: window choices (days)", "description": "The windows a member can pick on Travelling now, in days from today in the agency's time zone, as a JSON list of 1 to 6 whole numbers from 1 to 31 (for example [1, 7, 14]). The default window is added when it is not in the list. An administrator may give one agency its own choices. Read by app/duty/service.py.", "value_type": "json", "unit": null, "min_value": 1, "max_value": 31, "allowed_values": null, "default_value": [1, 7, 14], "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.duty.window_default_days", "app": "crm", "area": "duty", "label": "Travelling now: window shown first (days)", "description": "The window Travelling now opens with, in days from today in the agency's time zone (1 to 31). It is always one of the choices. An administrator may give one agency its own value. Read by app/duty/service.py.", "value_type": "int", "unit": "days", "min_value": 1, "max_value": 31, "allowed_values": null, "default_value": 7, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.limits.price_rules_max", "app": "crm", "area": "limits", "label": "Settings > Pricing: most price rules an agency may keep", "description": "The most markup and price rules one agency may keep on Settings > Pricing; adding one more is refused with the number. Lowering it never deletes rules an agency already has: it only stops new ones. An administrator may give one agency a higher number. Read by app/proposals/pricing.py.", "value_type": "int", "unit": "rules", "min_value": 1, "max_value": 200, "allowed_values": null, "default_value": 50, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.limits.inclusion_lines_max", "app": "crm", "area": "limits", "label": "Proposal: most included / not included lines per version", "description": "The most \"Included\" and \"Not included\" lines one proposal version may carry (picked from the agency's list or typed); saving more is refused with the number. An administrator may give one agency a higher number. Read by app/proposals/inclusions.py.", "value_type": "int", "unit": "lines", "min_value": 1, "max_value": 200, "allowed_values": null, "default_value": 60, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.limits.inclusion_library_max", "app": "crm", "area": "limits", "label": "Settings > Inclusions: most lines in an agency's library", "description": "The most lines one agency may keep in its \"Included\" / \"Not included\" library on Settings > Inclusions (archived lines count); adding one more is refused with the number and asks the owner to delete unused lines. Lowering it never deletes lines: it only stops new ones. An administrator may give one agency a higher number. Read by app/proposals/inclusions.py.", "value_type": "int", "unit": "lines", "min_value": 1, "max_value": 1000, "allowed_values": null, "default_value": 200, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.limits.visa_documents_max", "app": "crm", "area": "limits", "label": "Visa tracker: most documents per visa", "description": "The most documents one visa of the visa tracker may list (from the agency's visa template or added by hand); adding one more is refused with the number. An administrator may give one agency a higher number. Read by app/travel_ops/visas.py.", "value_type": "int", "unit": "documents", "min_value": 1, "max_value": 100, "allowed_values": null, "default_value": 40, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.staff_console.board_window_choices_days", "app": "crm", "area": "staff_console", "label": "Staff console ops board: window choices (days)", "description": "The windows AA operations can pick on the staff console's ops board (traveller details shared for confirmed AA tours), in days ahead, as a JSON list of 1 to 6 whole numbers from 1 to 120 (for example [14, 30, 60, 120]). The default window is added when it is not in the list. Read by app/ops_release/staff.py.", "value_type": "json", "unit": null, "min_value": 1, "max_value": 120, "allowed_values": null, "default_value": [14, 30, 60, 120], "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.staff_console.board_window_default_days", "app": "crm", "area": "staff_console", "label": "Staff console ops board: window shown first (days)", "description": "The window the staff console's ops board opens with, in days ahead (1 to 120). It is always one of the choices. Read by app/ops_release/staff.py.", "value_type": "int", "unit": "days", "min_value": 1, "max_value": 120, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.staff_console.board_past_days", "app": "crm", "area": "staff_console", "label": "Staff console ops board: days back for trips already started and withdrawals", "description": "How many days back the staff console's ops board still lists a shared trip that has already started, and a withdrawal (an agency took the details back), so AA operations see the recent changes. 0 lists only what starts from today. The board says so above the table. Read by app/ops_release/staff.py.", "value_type": "int", "unit": "days", "min_value": 0, "max_value": 90, "allowed_values": null, "default_value": 14, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.staff_console.purge_warning_days", "app": "crm", "area": "staff_console", "label": "Staff console ops board: days before deletion shown as a warning", "description": "On the staff console's ops board, the \"Deleted in\" countdown of a trip turns amber when the shared traveller details will be deleted within this many days, so the ground team finishes with them in time. 0 turns it amber only on the deletion day. Read by app/ops_release/staff.py.", "value_type": "int", "unit": "days", "min_value": 0, "max_value": 90, "allowed_values": null, "default_value": 7, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.staff_console.breakglass_default_minutes", "app": "crm", "area": "staff_console", "label": "Staff console emergency access: minutes filled in", "description": "The length the staff console's emergency access (break-glass) form fills in, in minutes. The person can still pick any length the database allows (15 to 60 minutes). A shorter default keeps emergency sessions short unless someone asks for more. Read by app/support/sessions.py.", "value_type": "int", "unit": "minutes", "min_value": 15, "max_value": 60, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM crm.setting_definition
         WHERE key IN ('crm.pipeline.quiet_days', 'crm.pipeline.stalled_days', 'crm.pipeline.first_reply_hours',
                       'crm.pipeline.digest_hour', 'crm.reports.success_targets', 'crm.reports.ready_again_months',
                       'crm.duty.reveal_reason_threshold', 'crm.duty.reveal_hourly_limit',
                       'crm.duty.window_choices_days', 'crm.duty.window_default_days', 'crm.limits.price_rules_max',
                       'crm.limits.inclusion_lines_max', 'crm.limits.inclusion_library_max',
                       'crm.limits.visa_documents_max',
                       'crm.staff_console.board_window_choices_days', 'crm.staff_console.board_window_default_days',
                       'crm.staff_console.board_past_days', 'crm.staff_console.purge_warning_days',
                       'crm.staff_console.breakglass_default_minutes')) <> 19 THEN
        RAISE EXCEPTION 'crm-097: the threshold settings are not all defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-097', now(), 'CRM thresholds settings: pipeline quiet / stalled days, first reply hours, digest hour, report targets, ready-again months, traveller reveal threshold / hourly limit / windows, list caps (price rules, inclusion lines and library, visa documents), staff console windows and break-glass default')
ON CONFLICT (version) DO NOTHING;

COMMIT;
