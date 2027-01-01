"""AA-1496 step 1 (S330, data standards C4.3), read-only: why two reads are slow on Dev. It measures; it changes nothing.

  A. the agency tariff's matrix read, ROWS_SQL of AA-Booking backend/app/b2b/tariff_rows.py (main 5f9e736c), verbatim, as
     role `booking`: mean 64.6, 154.9, 232.0 ms over three weekly reviews. $1 = today (UTC, as the callers), $2 = NULL
     (the whole tariff) and one served tour, $3 = MAX_ROWS + 1 = 3001 (tariff.build: no caller passes another limit).
  B. the reports cohort, COHORT_SQL of AA-Partner api/app/reports/queries.py (main c3b31492), rendered verbatim, as role
     `crm_app` with the settings tenant_tx() makes (app.tenant_id, app.member_role, app.actor: crm.* has FORCE RLS), for
     the agency with the most trips (`top`) and the one with the median trip count (`median`: the lower median of the
     active agencies that have a trip), windows of 30 and 365 local days ending today, owner NULL, $5 = FORWARD_STAGES.

Per statement, argument set and mode (custom / generic plan, each with the server's jit and with jit off; a pooled asyncpg
connection keeps its prepared statements, so it can get either plan): PREPARE, one EXPLAIN ANALYZE of its EXECUTE, then
REPEATS timed EXECUTEs. Lines:

  SCRIPT timing   EXPLAIN execution and planning time, JIT time, rows; the median of the timed runs (with the round trip
                  from the migrator task); blocks per call = the pg_stat_statements difference over the timed runs
                  (`stat_calls` differs from REPEATS when the app ran the same statement meanwhile: read blocks with care)
  SCRIPT cte      time and rows of each WITH part, everything below it included
  SCRIPT plan     the top nodes by self time (a CTE's own time is counted in the CTE, not in its scan)
  SCRIPT pgss     what pg_stat_statements held BEFORE this run, per role and statement text; `SCRIPT pgss_current` names the
                  variant that is today's statement. The runs of this script count in those totals afterwards.
  SCRIPT rows     the row counts that matter; SCRIPT table = size, dead tuples, last analyze of every table read.
                  `trips_scanned` (every registered agency, trash included) far below `trips_est` (the planner's estimate
                  for crm.trip) means agencies were missed: do not trust `top` and `median` then

Controls:
  1. inside A: `a_plans` (the plans part alone) and `a_plans_tours` (plans + one catalog.v_tour lookup per plan). The
     difference is the time of the catalog.v_tour lookups alone.
  2. inside B: `b_undo_list` (the NOT IN list alone) and `b_without_undo` (the whole statement without the NOT IN line);
     `b_scan_trip` / `b_scan_history` (a count of each table through its policy) and `b_policy` against `b_policy_base`
     (the policy expression evaluated once per row of the two tables over generate_series, and the same series without
     it). `b_policy` minus `b_policy_base` is the cost of the RLS policy expression alone.

Why EXPLAIN goes through conn.prepare(...).explain(analyze=True): the run-script PII guard (AA-969) plans every statement
first and cannot plan an EXPLAIN, so the older scripts' `fetchval("EXPLAIN (ANALYZE, BUFFERS) EXECUTE ...")` is refused
today. prepare() checks the EXECUTE itself. asyncpg's explain() has no BUFFERS, hence the blocks from pg_stat_statements.

Prints counts, timings, plan node types and table / index names only: no agency name, no person, no tour text, no source
id, no tenant id; a caught database error shows its class and SQLSTATE. A role the master may not SET ROLE to prints
`SCRIPT refuse` and its statement is skipped. Time budget BUDGET_S (`SCRIPT truncated ...`). Always returns 0.

Dispatch: DB Migrate, mode=run-script, script=db/scripts/aa1496_slow_read_plans.py. Read the output:
`gh api repos/AdventureAsia365-Ecosys/AA-CIS-Infra/actions/jobs/<id>/logs | grep -o 'SCRIPT .*'`.
Local: `python3 aa1496_slow_read_plans.py <DSN>` (a throwaway database; see db/tests/test_aa1496_slow_read_plans_pg.py).
"""

import asyncio
import datetime as dt
import statistics
import sys
import time
import uuid

READ_ONLY = True

REPEATS = 5
BUDGET_S = 15 * 60
MIN_LEFT_S = 30
TOP_NODES = 8
ROLE_BOOKING = "booking"
ROLE_CRM = "crm_app"
DEFAULT_TZ = "Asia/Ho_Chi_Minh"  # AA-Partner app.reports.service.DEFAULT_TZ
ROWS_LIMIT = 3001  # AA-Booking tariff.MAX_ROWS (3000) + 1
WINDOW_DAYS = (30, 365)
FORWARD_STAGES = ("inquiry", "qualifying", "proposal", "booked", "pre_departure", "travelling", "completed")

# ── A: AA-Booking backend/app/b2b/tariff_rows.py ROWS_SQL, verbatim ──────────────────────────────────────────────────
ROWS_SQL = """
WITH plans AS MATERIALIZED (
    SELECT p.id, p.source_id FROM booking.trip_plans p
     WHERE p.sellable AND p.source_system = 'cis' AND ($2::text IS NULL OR p.source_id = $2)
       AND EXISTS (SELECT 1 FROM booking.trip_plan_prices pr
                    WHERE pr.trip_plan_id = p.id AND pr.channel = 'b2b' AND pr.valid_to >= $1)
), tours AS MATERIALIZED (
    SELECT k.id, k.source_id, t.title, t.country, t.duration_days
      FROM plans k
     CROSS JOIN LATERAL (SELECT t.title, t.country, t.duration_days FROM catalog.v_tour t
                          WHERE t.source_system = 'cis' AND t.source_id = k.source_id LIMIT 1) t
), page AS MATERIALIZED (
    SELECT DISTINCT ON (t.source_id, pr.valid_from, pr.valid_to, pr.pax_min, pr.pax_max)
           t.id, t.source_id, t.title, t.country, t.duration_days, pr.season, pr.peak, pr.valid_from, pr.valid_to,
           pr.pax_min, pr.pax_max, pr.rrp_amount, pr.currency, pr.computed, pr.overridden
      FROM tours t
      JOIN booking.trip_plan_prices pr ON pr.trip_plan_id = t.id AND pr.channel = 'b2b' AND pr.valid_to >= $1
     ORDER BY t.source_id, pr.valid_from, pr.valid_to, pr.pax_min, pr.pax_max, (pr.currency = 'USD') DESC,
              pr.currency
     LIMIT $3
)
SELECT r.id::text AS plan_id, r.source_id, r.title, r.country, r.duration_days,
       (SELECT count(*) FROM booking.trip_plan_components c WHERE c.trip_plan_id = r.id) AS components,
       r.season, r.peak, r.valid_from, r.valid_to, r.pax_min, r.pax_max,
       r.rrp_amount, r.currency::text AS rrp_currency, r.computed, r.overridden
FROM page r
ORDER BY r.source_id, r.valid_from, r.valid_to, r.pax_min, r.pax_max
"""
ROWS_TYPES = "date, text, bigint"

# ── B: AA-Partner api/app/reports/queries.py COHORT_SQL, rendered (in_window("t.created_at"), OWNER), verbatim ───────
COHORT_SQL = """
WITH cohort AS MATERIALIZED (
    SELECT t.trip_id, t.stage, t.owner_member_id, coalesce(t.lead_source, '') AS lead_source,
           (t.budget_band IS NOT NULL AND t.budget_band <> 'not_sure') AS has_budget
      FROM crm.trip t
     WHERE t.deleted_at IS NULL AND t.created_at >= ($1::date::timestamp AT TIME ZONE $3) AND t.created_at < ($2::date::timestamp AT TIME ZONE $3) AND ($4::uuid IS NULL OR t.owner_member_id = $4)
), reached AS MATERIALIZED (
    SELECT h.trip_id, max(array_position($5::text[], h.to_stage)) AS max_rank
      FROM crm.trip_stage_history h
     WHERE h.trip_id = ANY (ARRAY(SELECT k.trip_id FROM cohort k))
       AND h.history_id NOT IN (SELECT u.undo_of FROM crm.trip_stage_history u WHERE u.undo_of IS NOT NULL)
     GROUP BY h.trip_id
)
SELECT c.stage, c.owner_member_id, c.lead_source, c.has_budget,
       greatest(coalesce(array_position($5::text[], c.stage), 0), coalesce(r.max_rank, 0)) AS max_rank,
       count(*)::int AS n
  FROM cohort c
  LEFT JOIN reached r ON r.trip_id = c.trip_id
 GROUP BY 1, 2, 3, 4, 5
"""
COHORT_TYPES = "date, date, text, uuid, text[]"

UNDO_LINE = ("       AND h.history_id NOT IN (SELECT u.undo_of FROM crm.trip_stage_history u "
             "WHERE u.undo_of IS NOT NULL)\n")

# ── Controls ────────────────────────────────────────────────────────────────────────────────────────────────────────
A_PLANS_SQL = ROWS_SQL.split("), tours AS MATERIALIZED (", 1)[0] + ")\nSELECT count(*) AS n FROM plans"
A_PLANS_TOURS_SQL = ROWS_SQL.split("), page AS MATERIALIZED (", 1)[0] + ")\nSELECT count(*) AS n FROM tours"
B_UNDO_LIST_SQL = "SELECT u.undo_of FROM crm.trip_stage_history u WHERE u.undo_of IS NOT NULL"
B_WITHOUT_UNDO_SQL = COHORT_SQL.replace(UNDO_LINE, "")
B_SCAN_TRIP_SQL = "SELECT count(*) AS n FROM crm.trip"
B_SCAN_HISTORY_SQL = "SELECT count(*) AS n FROM crm.trip_stage_history"
# The tenant_isolation expression. The left side names the series' column, or the planner would evaluate it only once.
_SERIES_TENANT = "(CASE WHEN g.i > 0 THEN '00000000-0000-0000-0000-000000000000'::uuid END)"
B_POLICY_SQL = f"""SELECT count(*) AS n FROM generate_series(1, $1) AS g(i)
 WHERE {_SERIES_TENANT} = (NULLIF(current_setting('app.tenant_id'::text, true), ''::text))::uuid"""
B_POLICY_BASE_SQL = f"SELECT count(*) AS n FROM generate_series(1, $1) AS g(i) WHERE {_SERIES_TENANT} IS NULL"

# (label, plan_cache_mode, jit): jit None = the server's setting, which both apps use.
MODES = (
    ("custom", "force_custom_plan", None),
    ("generic", "force_generic_plan", None),
    ("custom_nojit", "force_custom_plan", "off"),
    ("generic_nojit", "force_generic_plan", "off"),
)
CONTROL_MODES = (MODES[0], MODES[2])

SETTINGS = ("server_version", "jit", "jit_above_cost", "jit_inline_above_cost", "jit_optimize_above_cost", "plan_cache_mode",
            "work_mem", "hash_mem_multiplier", "shared_buffers", "effective_cache_size", "random_page_cost",
            "default_statistics_target", "track_io_timing")

PGSS_SQL = """
    SELECT s.queryid, r.rolname, s.calls, round(s.mean_exec_time::numeric, 1) AS mean_ms,
           round(s.max_exec_time::numeric, 1) AS max_ms, round(s.stddev_exec_time::numeric, 1) AS sd_ms, s.rows,
           s.shared_blks_hit, s.shared_blks_read, s.temp_blks_read, s.temp_blks_written
      FROM pg_stat_statements s
      JOIN pg_roles r ON r.oid = s.userid
     WHERE s.query ILIKE ALL($1::text[]) AND s.query !~* '^\\s*explain'
     ORDER BY s.total_exec_time DESC
     LIMIT 10
"""
# Parts of the statement text that are no constant (pg_stat_statements turns constants into parameters).
PGSS_PATTERNS = {
    "a": ["%AS rrp_currency%", "%booking.trip_plan_prices%", "%catalog.v_tour%"],
    "b": ["%max(array_position(%", "%crm.trip_stage_history%", "%has_budget%"],
}
PGSS_ONE_SQL = """
    SELECT COALESCE(sum(s.calls), 0)::bigint AS calls, COALESCE(sum(s.shared_blks_hit), 0)::bigint AS hit,
           COALESCE(sum(s.shared_blks_read), 0)::bigint AS read,
           COALESCE(sum(s.temp_blks_read), 0)::bigint AS temp_r,
           COALESCE(sum(s.temp_blks_written), 0)::bigint AS temp_w
      FROM pg_stat_statements s JOIN pg_roles r ON r.oid = s.userid
     WHERE s.queryid = $1::bigint AND r.rolname = $2::text
"""

BASE_TABLES = (("booking", "trip_plans"), ("booking", "trip_plan_prices"), ("booking", "trip_plan_components"),
               ("crm", "trip"), ("crm", "trip_stage_history"))
TABLE_SQL = """
    SELECT c.reltuples::bigint AS est_rows, c.relpages, pg_total_relation_size(c.oid) AS total_bytes,
           s.n_live_tup, s.n_dead_tup, s.n_mod_since_analyze, s.last_analyze, s.last_autoanalyze, s.last_autovacuum
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
     WHERE n.nspname = $1::text AND c.relname = $2::text
"""
EST_ROWS_SQL = """
    SELECT COALESCE(sum(GREATEST(c.reltuples, 0)), 0)::bigint FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'crm' AND c.relname IN ('trip', 'trip_stage_history')
"""

A_COUNTS_SQL = """
    SELECT (SELECT count(*) FROM booking.trip_plans) AS plans,
           (SELECT count(*) FROM booking.trip_plans p WHERE p.sellable) AS sellable_plans,
           (SELECT count(*) FROM booking.trip_plans p
             WHERE p.sellable AND EXISTS (SELECT 1 FROM booking.trip_plan_prices pr WHERE pr.trip_plan_id = p.id
                                             AND pr.channel = 'b2b' AND pr.valid_to >= $1::date)) AS priced_sellable_plans,
           (SELECT count(*) FROM booking.trip_plan_prices) AS price_rows,
           (SELECT count(*) FROM booking.trip_plan_prices pr WHERE pr.channel = 'b2b') AS b2b_price_rows,
           (SELECT count(*) FROM booking.trip_plan_prices pr
             WHERE pr.channel = 'b2b' AND pr.valid_to >= $1::date) AS b2b_price_rows_in_force,
           (SELECT count(*) FROM booking.trip_plan_components) AS component_rows
"""

# The agencies' ids come from the CRM's own registry (crm-007: a trigger on crm.tenant fills it, crm_app may call the
# function). crm.tenant itself has FORCE RLS, and shared.tenants lacks the agencies that have no CIS tenant.
TENANTS_SQL = "SELECT a.tenant_id::text AS tenant_id FROM crm.audit_export_agencies() a ORDER BY a.tenant_id"
TRIP_EST_SQL = """
    SELECT c.reltuples::bigint FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'crm' AND c.relname = 'trip'
"""
AGENCY_SQL = """
    SELECT (SELECT t.status FROM crm.tenant t WHERE t.tenant_id = $1::uuid AND t.deleted_at IS NULL) AS status,
           (SELECT count(*) FROM crm.trip t WHERE t.deleted_at IS NULL) AS trips,
           (SELECT count(*) FROM crm.trip) AS trips_with_trash
"""
AGENCY_COUNTS_SQL = """
    SELECT (SELECT count(*) FROM crm.trip) AS trips_with_trash,
           (SELECT count(*) FROM crm.trip_stage_history) AS history_rows,
           (SELECT count(*) FROM crm.trip_stage_history h WHERE h.undo_of IS NOT NULL) AS undo_rows
"""
MEMBER_SQL = """
    SELECT m.member_id::text AS member_id, m.role FROM crm.member m
     WHERE m.status = 'active' AND m.deleted_at IS NULL
     ORDER BY (m.role = 'owner') DESC, m.created_at LIMIT 1
"""
# AA-Partner app.reports.queries.SETTINGS_SQL: the agency's time zone and its local today.
AGENCY_DAY_SQL = """
    SELECT (now() AT TIME ZONE coalesce(s.timezone, $1::text))::date AS today, coalesce(s.timezone, $1::text) AS tz
      FROM (SELECT 1) one
      LEFT JOIN crm.tenant_settings s ON s.deleted_at IS NULL
"""


class Budget:
    def __init__(self, seconds):
        self.t0 = time.monotonic()
        self.seconds = seconds

    def left(self):
        return self.seconds - (time.monotonic() - self.t0)


def out(line):
    print(f"SCRIPT {line}", flush=True)


def _err(e):
    """A database error's class and SQLSTATE: its message can quote a value."""
    return f"{type(e).__name__}:{getattr(e, 'sqlstate', None) or '-'}"


def _lit(value):
    """A value as an EXECUTE argument (EXECUTE takes no bind parameter)."""
    if value is None:
        return "NULL"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, dt.date):
        return f"'{value.isoformat()}'"
    if isinstance(value, (tuple, list)):
        return "ARRAY[" + ", ".join(_lit(v) for v in value) + "]"
    if "\\" in value or "\x00" in value:
        raise ValueError("unexpected character in an argument")
    return "'" + value.replace("'", "''") + "'"


def _inclusive(node):
    return (node.get("Actual Total Time") or 0.0) * (node.get("Actual Loops") or 0)


def _cte_name(node):
    name = node.get("Subplan Name") or ""
    return name[4:] if name.startswith("CTE ") else None


def _walk(node, ctes, tables):
    name = _cte_name(node)
    if name:
        ctes[name] = {"ms": _inclusive(node), "rows": node.get("Actual Rows"), "loops": node.get("Actual Loops")}
    if node.get("Relation Name"):
        tables.add((node.get("Schema") or "-", node["Relation Name"]))
    for child in node.get("Plans", []):
        _walk(child, ctes, tables)


def _self_times(node, cte_left, found):
    """Self time per node. A CTE runs inside the CTE Scan that first reads it, although the plan lists it under another
    node: its time leaves the scans, and is not taken from the node that lists it."""
    spent = sum(_inclusive(c) for c in node.get("Plans", []) if _cte_name(c) is None)
    own = _inclusive(node) - spent
    if node.get("Node Type") == "CTE Scan":
        taken = min(cte_left.get(node.get("CTE Name"), 0.0), max(own, 0.0))
        cte_left[node.get("CTE Name")] = cte_left.get(node.get("CTE Name"), 0.0) - taken
        own -= taken
    rel = node.get("Relation Name") or node.get("CTE Name") or node.get("Function Name") or "-"
    found.append({
        "self_ms": round(max(own, 0.0), 2), "node": (node.get("Node Type") or "-").replace(" ", "_"), "rel": rel,
        "index": node.get("Index Name") or "-", "loops": node.get("Actual Loops"), "rows": node.get("Actual Rows"),
        "est_rows": node.get("Plan Rows"), "removed": node.get("Rows Removed by Filter", 0),
        "disk_kb": node.get("Sort Space Used", 0) if node.get("Sort Space Type") == "Disk" else node.get("Disk Usage", 0),
    })
    for child in node.get("Plans", []):
        _self_times(child, cte_left, found)


def explain_summary(doc):
    top = doc[0]
    plan = top["Plan"]
    ctes, tables, nodes = {}, set(), []
    _walk(plan, ctes, tables)
    _self_times(plan, {k: v["ms"] for k, v in ctes.items()}, nodes)
    nodes.sort(key=lambda n: -n["self_ms"])
    jit = top.get("JIT") or {}
    return {
        "exec_ms": round(top.get("Execution Time", 0.0), 1), "plan_ms": round(top.get("Planning Time", 0.0), 1),
        "jit_ms": round((jit.get("Timing") or {}).get("Total", 0.0), 1), "jit_functions": jit.get("Functions", 0),
        "rows": plan.get("Actual Rows"), "query_id": top.get("Query Identifier"), "ctes": ctes, "tables": tables,
        "nodes": nodes[:TOP_NODES],
    }


class Probe:
    def __init__(self, conn):
        self.conn = conn
        self.budget = Budget(BUDGET_S)
        self.tables = set(BASE_TABLES)
        self.query_ids = {}
        self.n = 0

    async def enter(self, role, settings):
        await self.conn.execute(f"SET LOCAL ROLE {role}")
        for name, value in settings:
            await self.conn.execute("SELECT set_config($1, $2, true)", name, value)

    async def stat(self, query_id, role):
        """This statement's pg_stat_statements totals, read as the master. None when they cannot be read."""
        if query_id is None:
            return None
        await self.conn.execute("SET LOCAL ROLE NONE")
        try:
            async with self.conn.transaction():
                return dict(await self.conn.fetchrow(PGSS_ONE_SQL, query_id, role))
        except Exception:  # noqa: BLE001 -- no extension: the timings stand without the blocks
            return None
        finally:
            await self.conn.execute(f"SET LOCAL ROLE {role}")

    async def measure(self, label, arg_set, sql, types, args, role, settings=(), modes=MODES):
        """One `timing` line per mode, with its `cte` and `plan` lines. An error skips the rest of this statement."""
        self.n += 1
        name = f"aa1496_{self.n}"
        call = f"EXECUTE {name}({', '.join(_lit(a) for a in args)})" if args else f"EXECUTE {name}"
        head = f"{name}({types})" if types else name
        try:
            async with self.conn.transaction():
                await self.enter(role, settings)
                await self.conn.execute("SET LOCAL statement_timeout = '60s'")
                await self.conn.execute(f"PREPARE {head} AS {sql}")
                for mode, plan_mode, jit in modes:
                    if self.budget.left() < MIN_LEFT_S:
                        out(f"truncated section=measure stmt={label} set={arg_set} mode={mode}")
                        break
                    await self.conn.execute(f"SET LOCAL plan_cache_mode = {plan_mode}")
                    await self.conn.execute(f"SET LOCAL jit = {jit or 'DEFAULT'}")
                    await self._mode(label, arg_set, mode, call, role)
        except Exception as e:  # noqa: BLE001 -- report and go on with the next statement
            out(f"error stmt={label} set={arg_set} error={_err(e)}")
        try:  # a prepared statement outlives its transaction, a rolled back one too
            await self.conn.execute(f"DEALLOCATE {name}")
        except Exception:  # noqa: BLE001 -- PREPARE itself failed
            pass

    async def _mode(self, label, arg_set, mode, call, role):
        stmt = await self.conn.prepare(call)
        s = explain_summary(await stmt.explain(analyze=True))
        self.tables |= s["tables"]
        self.query_ids.setdefault(label, s["query_id"])
        before = await self.stat(s["query_id"], role)
        times = []
        for _ in range(REPEATS):
            t0 = time.perf_counter()
            await stmt.fetch()
            times.append((time.perf_counter() - t0) * 1000)
        after = await self.stat(s["query_id"], role)
        blocks = "stat_calls=- hit=- read=- temp_r=- temp_w=-"
        if before and after and after["calls"] > before["calls"]:
            d = {k: after[k] - before[k] for k in after}
            blocks = f"stat_calls={d['calls']} " + " ".join(
                f"{k}={d[k] / d['calls']:.0f}" for k in ("hit", "read", "temp_r", "temp_w"))
        key = f"stmt={label} set={arg_set} mode={mode}"
        out(f"timing {key} rows={s['rows']} exec_ms={s['exec_ms']} plan_ms={s['plan_ms']} jit_ms={s['jit_ms']} "
            f"jit_functions={s['jit_functions']} median_ms={statistics.median(times):.1f} "
            f"runs={'/'.join(f'{t:.0f}' for t in times)} {blocks}")
        for cte, c in s["ctes"].items():
            out(f"cte {key} name={cte} ms={c['ms']:.1f} rows={c['rows']} loops={c['loops']}")
        for n in s["nodes"]:
            out(f"plan {key} node={n['node']} rel={n['rel']} index={n['index']} self_ms={n['self_ms']} "
                f"loops={n['loops']} rows={n['rows']} est_rows={n['est_rows']} removed={n['removed']} "
                f"disk_kb={n['disk_kb']}")

    async def may_set_role(self, role):
        try:
            async with self.conn.transaction():
                await self.conn.execute(f"SET LOCAL ROLE {role}")
        except Exception as e:  # noqa: BLE001
            out(f"refuse what=set_role role={role} error={_err(e)}")
            return False
        out(f"role role={role} set_role=ok")
        return True

    async def settings(self):
        for name in SETTINGS:
            try:
                value = await self.conn.fetchval("SELECT current_setting($1)", name)
                out(f"setting {name}={str(value).split()[0]}")
            except Exception as e:  # noqa: BLE001
                out(f"setting {name}=error:{_err(e)}")

    async def pgss(self):
        """The totals before this run; returns {(statement, queryid): variant}."""
        variants = {}
        for key, patterns in PGSS_PATTERNS.items():
            try:
                rows = await self.conn.fetch(PGSS_SQL, patterns)
            except Exception as e:  # noqa: BLE001
                out(f"pgss stmt={key} error={_err(e)}")
                continue
            if not rows:
                out(f"pgss stmt={key} rows_found=0")
            for i, r in enumerate(rows, 1):
                variants.setdefault((key, r["queryid"]), i)
                out(f"pgss stmt={key} variant={i} role={r['rolname']} calls={r['calls']} mean_ms={r['mean_ms']} "
                    f"max_ms={r['max_ms']} sd_ms={r['sd_ms']} rows={r['rows']} hit={r['shared_blks_hit']} "
                    f"read={r['shared_blks_read']} temp_r={r['temp_blks_read']} temp_w={r['temp_blks_written']}")
        return variants

    async def tariff(self):
        today = dt.datetime.now(dt.timezone.utc).date()
        async with self.conn.transaction():
            await self.enter(ROLE_BOOKING, ())
            counts = dict(await self.conn.fetchrow(A_COUNTS_SQL, today))
            rows = await self.conn.fetch(ROWS_SQL, today, None, ROWS_LIMIT)
        served = [r["source_id"] for r in rows]
        out("rows stmt=a " + " ".join(f"{k}={v}" for k, v in counts.items())
            + f" result_rows={len(rows)} result_tours={len(set(served))}")
        sets = [("all", None)]
        if served:
            sets.append(("one_tour", max(sorted(set(served)), key=served.count)))  # the tour with the most price rows
        else:
            out("skip stmt=a set=one_tour reason=no_served_tour")
        for arg_set, source_id in sets:
            args = (today, source_id, ROWS_LIMIT)
            await self.measure("a", arg_set, ROWS_SQL, ROWS_TYPES, args, ROLE_BOOKING)
            for label, sql in (("a_plans", A_PLANS_SQL), ("a_plans_tours", A_PLANS_TOURS_SQL)):
                await self.measure(label, arg_set, sql, ROWS_TYPES, args, ROLE_BOOKING, modes=CONTROL_MODES)

    async def agencies(self):
        """{"top": context, "median": context}: what tenant_tx() sets, and the agency's day and time zone."""
        found, scanned = [], 0
        async with self.conn.transaction():
            await self.enter(ROLE_CRM, ())
            tenants = [str(uuid.UUID(r["tenant_id"])) for r in await self.conn.fetch(TENANTS_SQL)]
            for tenant in tenants:
                await self.enter(ROLE_CRM, (("app.tenant_id", tenant),))
                r = await self.conn.fetchrow(AGENCY_SQL, tenant)
                scanned += r["trips_with_trash"]
                if r["status"] == "active":
                    found.append((r["trips"], tenant))
        with_trips = sorted(f for f in found if f[0] > 0)
        out(f"rows stmt=b registered_agencies={len(tenants)} active_agencies={len(found)} "
            f"agencies_with_trips={len(with_trips)} trips_of_active_agencies={sum(f[0] for f in found)} "
            f"trips_scanned={scanned} trips_est={await self.conn.fetchval(TRIP_EST_SQL)}")
        picks = {}
        if with_trips:
            picks = {"top": with_trips[-1], "median": with_trips[(len(with_trips) - 1) // 2]}
        contexts = {}
        for which, (trips, tenant) in picks.items():
            async with self.conn.transaction():
                await self.enter(ROLE_CRM, (("app.tenant_id", tenant),))
                member = await self.conn.fetchrow(MEMBER_SQL)
                day = await self.conn.fetchrow(AGENCY_DAY_SQL, DEFAULT_TZ)
                counts = dict(await self.conn.fetchrow(AGENCY_COUNTS_SQL))
            role, actor = (member["role"], member["member_id"]) if member else ("owner", str(uuid.UUID(int=0)))
            contexts[which] = {
                "settings": (("app.tenant_id", tenant), ("app.member_role", role), ("app.actor", f"member:{actor}")),
                "today": day["today"], "tz": day["tz"]}
            out(f"rows stmt=b agency={which} trips={trips} " + " ".join(f"{k}={v}" for k, v in counts.items()))
        return contexts

    async def cohort(self):
        contexts = await self.agencies()
        if not contexts:
            out("skip stmt=b reason=no_agency_with_trips")
            return
        for which, ctx in contexts.items():
            for days in WINDOW_DAYS:
                # app.reports.period: [today - (days - 1), today], both included; $2 = the end + 1
                start, end = ctx["today"] - dt.timedelta(days=days - 1), ctx["today"] + dt.timedelta(days=1)
                args = (start, end, ctx["tz"], None, FORWARD_STAGES)
                arg_set = f"{which}_{days}d"
                await self.measure("b", arg_set, COHORT_SQL, COHORT_TYPES, args, ROLE_CRM, ctx["settings"])
                await self.measure("b_without_undo", arg_set, B_WITHOUT_UNDO_SQL, COHORT_TYPES, args, ROLE_CRM,
                                   ctx["settings"], CONTROL_MODES)
            for label, sql in (("b_undo_list", B_UNDO_LIST_SQL), ("b_scan_trip", B_SCAN_TRIP_SQL),
                               ("b_scan_history", B_SCAN_HISTORY_SQL)):
                await self.measure(label, which, sql, "", (), ROLE_CRM, ctx["settings"], CONTROL_MODES)
        n = int(await self.conn.fetchval(EST_ROWS_SQL))
        for label, sql in (("b_policy_base", B_POLICY_BASE_SQL), ("b_policy", B_POLICY_SQL)):
            await self.measure(label, f"series_{n}", sql, "int", (n,), ROLE_CRM, contexts["top"]["settings"],
                               CONTROL_MODES)

    async def table_stats(self):
        for schema, table in sorted(self.tables):
            try:
                r = await self.conn.fetchrow(TABLE_SQL, schema, table)
            except Exception as e:  # noqa: BLE001
                out(f"table name={schema}.{table} error={_err(e)}")
                continue
            if r is None:
                out(f"table name={schema}.{table} missing=true")
                continue

            def at(column, row=r):
                return row[column].strftime("%Y-%m-%dT%H:%MZ") if row[column] else "never"

            out(f"table name={schema}.{table} est_rows={r['est_rows']} pages={r['relpages']} "
                f"total_kb={r['total_bytes'] // 1024} live={r['n_live_tup']} dead={r['n_dead_tup']} "
                f"mod_since_analyze={r['n_mod_since_analyze']} last_analyze={at('last_analyze')} "
                f"last_autoanalyze={at('last_autoanalyze')} last_autovacuum={at('last_autovacuum')}")


async def main(conn):
    probe = Probe(conn)
    may = {role: await probe.may_set_role(role) for role in (ROLE_BOOKING, ROLE_CRM)}
    await probe.settings()
    variants = await probe.pgss()
    for role, section in ((ROLE_BOOKING, probe.tariff), (ROLE_CRM, probe.cohort)):
        if not may[role]:
            continue
        try:
            await section()
        except Exception as e:  # noqa: BLE001 -- the other statement is still worth its numbers
            out(f"error section={section.__name__} error={_err(e)}")
    for key in PGSS_PATTERNS:
        if key in probe.query_ids:
            out(f"pgss_current stmt={key} variant={variants.get((key, probe.query_ids[key]), 'none')}")
    await probe.table_stats()
    out(f"done elapsed_s={BUDGET_S - probe.budget.left():.0f}")
    return 0


if __name__ == "__main__":
    import asyncpg

    async def _local(dsn):
        c = await asyncpg.connect(dsn)  # a throwaway database; on Dev only DB Migrate runs it
        try:
            await main(c)
        finally:
            await c.close()

    asyncio.run(_local(sys.argv[1]))
