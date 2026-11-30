"""Read-only DB isolation probe of the shared RDS (X1 plan S2, roadmap U-16, P0-9).

Started by .github/workflows/db-isolation-probe.yml exactly like the schema dump: the workflow uploads
this file to S3, a one-off ECS task (the migrator task definition aa-cis-dev-db-migrate since X1 S12,
with the api service's image) downloads it through a presigned URL and execs it. Python + asyncpg + boto3 of the image
only. Configuration comes as one JSON argument (argv), so the task needs no new environment variable:
  {"cis_runtime_secret": "<valueFrom of the api task definition's database secret>",
   "api_task_definition": "<arn>", "region": "us-west-1", "ssl": "require"}
For a local run against a throwaway cluster, "dsn_file" names a JSON file {secret id or "catalog": DSN}
and "ssl": "disable"; nothing else changes.

Read-only by construction: every session sets default_transaction_read_only, runs in one READ ONLY
transaction that is ROLLED BACK at the end, statement_timeout 30s, lock_timeout 3s. Each probe statement
runs in its own savepoint (an expected 42501 does not abort the rest; set_config is undone). No row
value is ever printed: counts, role names, object names and SQLSTATEs only; tenants are labelled
(`master`, `t1`, `t2`, …), never printed by id; a DSN or password never reaches the log.

**Isolation evidence only from the role under test.** Every cross-app read, every RLS count and the
tenant matrix run through that role's own login (its own DSN secret): `aa-cis/dev/rds-app-user`
(aa_app_user), `booking/dev/database-url` (booking), `tripplanner/dev/database-url` (tripplanner),
`aa-cis/dev/rds-cis-app` (cis_app, from X1 S17) and the CIS runtime = whatever secret the running api
task definition injects. The "catalog" login (the task's own database DSN: the RDS master until X1 S22,
then db_migrator) only reads the catalog (attributes, memberships, owners, grants, policies, sessions)
and reference counts (tenant_tour_versions; the RLS parity tables of rls.force_parity.cis_app). The master and db_migrator are members of owner roles (and db_migrator of
catalog_owner, whose catalog_owner_aa_master_read policies apply to its members), so rows they can see
are never tenant-isolation evidence; the probe never grants itself a role and never uses SET ROLE.

Cells and their state keys. A cell that cannot pass until a later X1 step carries a state key read
LIVE at run time, not a PR number: shared.schema_versions rows (rl-001, 243, 244, rl-002), the live
owner of each owner's anchor schema together with its transfer key (`<owner>_transferred`: bk-014 /
tp-013 / 245 registered AND booking / tripplanner / shared owned by bk_owner / tp_owner / cis_owner;
registry rows are never deleted, so after a planned rollback — a roles/ undo file that gives the objects
back to the master — the key turns false again and the cells go back to pending instead of red), the
running api task definition's database secret (aa-cis/dev/rds-cis-app = X1 S18), the content of
aa-cis/dev/rds-cis-app (a cis_app DSN = X1 S17), the "password set" marker that DB Migrate
mode=set-password writes on the role (COMMENT ON ROLE cis_app, PASSWORD_MARKER; until then a cis_app
login fails with 28P01 and its cells stay pending with a warning) and the catalog login (not the master
= X1 S22). While its key is false a cell is `pending` (it may fail; if it already passes it is `ready`);
once the key is true it is expected and a failure fails the job. So the probe stays green between the
applies of a train with no expectation PR. A pending cell without a state key (none today) fails the
job as soon as it passes ("drop the pending flag").

Output: one line per record on stdout, `PROBE header {json}`, `PROBE cell {json}` …, `PROBE summary
{json}`; the workflow joins them into probe.json and a step-summary table. Exit 0 = no failing cell,
1 = at least one failing cell, 2 = the probe could not run (catalog login or state keys unreadable).

Runtime grants (X1 review S241): the failure an owner transfer most likely causes is not a cross-app
read but a runtime role losing a grant — an object the new owner creates that its runtime cannot use
(42501 after deploy). Cells runtime_grants.<owner> (baseline privilege on every existing object, as
has_*_privilege catalog facts) and default_acl.<owner> (pg_default_acl FOR ROLE <live owner> grants the
runtime role; no FOR ROLE master row left once transferred) cover it; consumer.contract_grants keeps
the contract reads of other apps (booking → geo.name_norm, tripplanner → shared.llm_call_log, …); a grant whose
migration is newer than the cell set (owners.yaml expected_from, e.g. cis_app → booking.v_ops_* from bk-017, AA-858) has
its own cell consumer.contract_grants.<key>, pending until that key is registered.

RLS parity (X1 S16, S243 correction): the master reads the FORCE RLS tables unfiltered (rds_superuser,
AA-817 probe v2) and most CIS code sets no tenant GUC, so CIS 244 gives cis_app a permissive USING (true)
policy on every RLS table. Cell rls.force_parity.cis_app counts each table of RLS_PARITY_TABLES (the 8
FORCE tables + tenant_tour_versions) through cis_app's own login, without a GUC and under a forged one,
and compares with the catalog login's reference counts taken before and after (a concurrent insert falls
between them). Expected from 244 + the cis_app password (S17).

Partner CRM (AA-932): owner crm (rl-003 crm_owner / crm_app, rl-004 NOLOGIN readers, CIS 269 registry grant,
crm-001 first file). Cells: crm_app role and NOINHERIT, each NOLOGIN reader granted to crm_app only, crm_owner
registry grants, crm_app login after its own set-password (crm_app_secret_ready / crm_app_password_set), 42501
both ways (crm_app -> booking / tripplanner / shared; every AA app role -> crm.job). AA-937 (crm-006): no NOLOGIN
reader holds a privilege on an F1 vault table, crm.trip_traveler included (Fix A1), and crm_ai_reader / crm_insights
hold none on any base table of crm (catalog facts).

TripPlanner tenant cell (AA-1038, tp-028 FORCE slice): tripplanner.sessions, trip_drafts, trip_events and outbox are
FORCE row-level security with a strict tenant policy for the runtime role. Cell tenant.tripplanner_isolation runs the
tenant matrix of every RLS table of schema tripplanner through `tripplanner`'s own login (GUC unset / '' / forged /
each tenant of shared.tenants: no row without a real tenant, no other tenant's row under one) and asserts the four are
forced; cell rls.tripplanner_system_scope checks the jobs Lambda's path (GUC app.tenant_scope = 'system', policy
<table>_system) reads every row (= the catalog login's reference count, taken before and after). Both expected from
tp-028.

Mirrors db/owners.yaml (schemas, anchor schemas, owner roles, transfer keys, runtime secrets, view
owners, runtime privileges, contract consumer grants on single objects, RLS allowlist, master role):
db/tests/test_owners_registry.py fails when they disagree.
"""
import asyncio
import datetime
import json
import os
import re
import sys
import uuid
from dataclasses import dataclass, field
from urllib.parse import unquote, urlparse

PROBE = "db-isolation-probe"
FORMAT = 1
APP_NAME = "db-isolation-probe"
SESSION_SETTINGS = {
    "application_name": APP_NAME,
    "default_transaction_read_only": "on",
    "statement_timeout": "30s",
    "lock_timeout": "3s",
    "idle_in_transaction_session_timeout": "120s",
}
MASTER_TENANT = "00000000-0000-0000-0000-000000000001"   # AA master tenant (CIS 239), public constant
PLATFORM_SCOPE = "platform"                              # acp_contract.tour_atoms.owner_scope of AA's atoms (CIS 266)
SAMPLE = 10                                              # names shown per finding


# ── db/owners.yaml mirror (db/tests/test_owners_registry.py keeps them equal) ──
MASTER_ROLE = "aa_cis_admin"


@dataclass(frozen=True)
class RuntimePrivileges:
    """What one runtime role must hold in its owner's schemas (owners.yaml runtime_privileges)."""
    role: str
    schemas: tuple                     # the schemas the role works in (cis_app: every CIS schema but catalog)
    objects: tuple                     # ((kind, (privilege, …)), …) on every existing object, kind in OBJECT_KINDS
    default_acl: tuple                 # ((objects word, (privilege, …)), …) FOR ROLE <live owner> IN SCHEMA s
    # Relations ("schema.name") the owner keeps from this role on purpose (owners.yaml owner_only_relations): left
    # out of the baseline check, and cell owner_only.<owner> asserts the role holds NO privilege on them.
    owner_only: tuple = ()
    # ((schema, schema_versions key), …): a schema of `schemas` that a later migration creates (owners.yaml
    # schemas_from, AA-1105). Its baseline and default privileges are expected only once the key is registered.
    schemas_from: tuple = ()


@dataclass(frozen=True)
class ProbeOwner:
    schemas: tuple                     # owners.yaml schemas
    anchor_schema: str                 # its live owner says whether the transfer is in force (as the runner, XD8)
    owner_role: str                    # NOLOGIN target owner (X1)
    transfer_key: str                  # shared.schema_versions key of the ownership transfer
    runtime_secrets: tuple             # ((runtime role, Secrets Manager id), …)
    view_owner_roles: frozenset = frozenset()   # may own views/matviews in the owner's schemas
    runtime_privileges: tuple = ()     # (RuntimePrivileges, …)
    runtime_privileges_from: str = ""  # state key from which they are expected ("" = <owner>_transferred)


BASELINE = (("relation", ("SELECT",)), ("sequence", ("USAGE",)), ("function", ("EXECUTE",)))
# AA-850: acp_gold_output, acp_silver_s2, acp_silver_s3, acp_silver_s4 left with CIS 299 (dropped, empty).
CIS_RUNTIME_SCHEMAS = ("acp_contract", "acp_deliver", "acp_shared", "compliance", "geo", "gold_aa_internal", "learn",
                       "shared", "silver_aa_internal")
DML = ("DELETE", "INSERT", "SELECT", "UPDATE")
OWNERS = {
    "cis": ProbeOwner(
        ("acp_contract", "acp_deliver", "acp_shared", "catalog", "compliance", "geo", "gold_aa_internal", "learn",
         "retired", "shared", "silver_aa_internal"),
        "shared", "cis_owner", "245",
        (("cis_app", "aa-cis/dev/rds-cis-app"), ("aa_app_user", "aa-cis/dev/rds-app-user")),
        frozenset({"catalog_owner"}),
        (RuntimePrivileges("cis_app", CIS_RUNTIME_SCHEMAS, BASELINE,
                           (("tables", DML), ("sequences", ("SELECT", "UPDATE", "USAGE")),
                            ("functions", ("EXECUTE",))),
                           # AA-1105: CIS 420 creates schema learn; AA-1170: CIS 466 creates schema compliance
                           schemas_from=(("learn", "420"), ("compliance", "466"))),),
        "244"),
    "booking": ProbeOwner(("booking",), "booking", "bk_owner", "bk-014", (("booking", "booking/dev/database-url"),),
                          runtime_privileges=(RuntimePrivileges(
                              "booking", ("booking",), BASELINE,
                              (("tables", DML), ("sequences", ("SELECT", "USAGE")), ("functions", ("EXECUTE",))),
                              # AA-1046 (bk-076): the archive of the retired customer money rows, owner-only.
                              ("booking.retired_b2c_record",)),)),
    "tripplanner": ProbeOwner(("tripplanner",), "tripplanner", "tp_owner", "tp-013",
                              (("tripplanner", "tripplanner/dev/database-url"),),
                              runtime_privileges=(RuntimePrivileges(
                                  "tripplanner", ("tripplanner",), BASELINE,
                                  (("tables", DML), ("sequences", ("SELECT", "USAGE"))),
                                  # AA-1093 (tp-030/031): the erasure report view, cis_app only (tenant.erasure.v1).
                                  # AA-1126 (tp-034): the AI notice events view, cis_app only (the CIS bell relay).
                                  ("tripplanner.v_ai_notices_v1", "tripplanner.v_tenant_erasure_report_v1")),)),
    # AA-932: partner CRM. Born under crm_owner (rl-003), so the "transfer" key is its first file crm-001. No
    # schema-wide EXECUTE for crm_app: crm.erase_subject() belongs to crm_eraser (functions granted by name).
    "crm": ProbeOwner(("crm",), "crm", "crm_owner", "crm-001", (("crm_app", "crm/dev/database-url"),),
                      runtime_privileges=(RuntimePrivileges(
                          "crm_app", ("crm",), (("relation", ("SELECT",)), ("sequence", ("USAGE",)), ("function", ())),
                          (("tables", DML), ("sequences", ("SELECT", "USAGE")))),)),
}
# pg_default_acl.defaclobjtype of each owners.yaml default_acl word.
DEFACL_OBJTYPE = {"tables": "r", "sequences": "S", "functions": "f"}
OBJECT_KINDS = ("relation", "sequence", "function")
# Contract consumer grants on ONE named object (owners.yaml consumer_grants, status contract): the
# grantee must keep them through every transfer (an ACL is rewritten to the new owner, not dropped).
# Wildcard objects (catalog.* views) are left out: the helper view catalog._tour_day_text is not granted.
# Fourth field = owners.yaml expected_from: the owner's schema_versions key of the migration that creates the
# object and the grant. "" = always expected (cell consumer.contract_grants); a key = its own cell
# consumer.contract_grants.<key>, pending until the key is registered, so merging the registry entry before the
# DB Migrate apply never turns the nightly probe red (AA-858).
CONSUMER_GRANTS = (
    ("booking", ("EXECUTE",), "geo.name_norm(text)", ""),
    ("tripplanner", ("EXECUTE",), "geo.name_norm(text)", ""),
    ("tripplanner", ("INSERT",), "shared.llm_call_log", ""),
    ("cis_app", ("USAGE", "SELECT"), "booking.v_ops_funnel_daily", "bk-017"),
    ("cis_app", ("USAGE", "SELECT"), "booking.v_ops_case_status", "bk-017"),
    ("cis_app", ("USAGE", "SELECT"), "booking.v_supply_hotels", "bk-023"),        # AA-835 supply contract views
    ("cis_app", ("USAGE", "SELECT"), "booking.v_supply_services", "bk-023"),
    ("cis_app", ("USAGE", "SELECT"), "booking.v_supply_media", "bk-023"),
    ("cis_app", ("USAGE", "SELECT"), "booking.v_supply_outbox", "bk-023"),
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_ops_traffic_daily", "tp-015"),
    ("cis_app", ("USAGE", "SELECT"), "booking.v_ops_data_totals", "bk-025"),       # AA-992 data coverage views
    ("cis_app", ("USAGE", "SELECT"), "booking.v_ops_trip_plan_keys", "bk-025"),
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_ops_data_totals", "tp-020"),
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_ops_pin_components", "tp-020"),
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_ops_component_id_map", "tp-020"),
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_ops_inquiry_keys", "tp-022"),    # AA-1003 TP-03 key view
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_tenant_erasure_report_v1", "tp-030"),  # AA-1093 erasure report
    ("cis_app", ("USAGE", "SELECT"), "tripplanner.v_ai_notices_v1", "tp-034"),     # AA-1126 AI notice events
    ("tripplanner", ("USAGE", "SELECT"), "booking.v_from_prices", "bk-039"),       # AA-1029 price.from.v1
    ("cis_app", ("USAGE", "SELECT"), "booking.v_from_prices", "bk-040"),           # AA-1029 studio Marketplace
    ("cis_app", ("USAGE", "SELECT"), "booking.v_tenant_billing_status", "bk-042"), # AA-1037 billing tick
    ("cis_app", ("USAGE", "SELECT"), "booking.v_tenant_erasure_report_v1", "bk-057"),  # AA-1093 erasure saga
    ("tripplanner", ("USAGE", "SELECT"), "catalog.v_tenant_tripplanner_v1", "379"), # AA-1038 R5 /{slug} tenants
    ("tripplanner", ("USAGE", "SELECT"), "catalog.v_tenant_tour_v1", "404"),        # AA-1094 a tenant's own tours
    ("booking", ("USAGE", "SELECT"), "shared.v_staff_booking_grant", "462"),       # AA-1155 custom role transport
    ("cis_app", ("USAGE", "SELECT"), "booking.v_staff_role_capability", "bk-062"), # AA-1155 roles matrix page
    ("tripplanner", ("USAGE", "SELECT"), "booking.v_place_addons", "bk-068"),     # AA-1151 supply.place_addons.v1
    ("cis_app", ("USAGE", "SELECT"), "booking.v_supply_suppliers", "bk-073"),     # AA-1148 supply.supplier.v1
    ("cis_app", ("USAGE", "SELECT"), "booking.v_tenant_assortment_v1", "bk-079"), # AA-1189 D2 booking.assortment.v1
)
CONSUMER_GRANT_KEYS = tuple(sorted({k for *_, k in CONSUMER_GRANTS if k}))
# DB Migrate mode=set-password (X1 S12) ends with COMMENT ON ROLE <role> IS '<marker> <UTC time> …': a
# role without it has never had a password set, so its login is not expected yet (X1 S17 window).
PASSWORD_MARKER = "x1:password-set"
# CIS tables with ENABLE (not FORCE) row level security that need no policy TO cis_app (owners.yaml
# cis.rls_enable_only_allowlist). Empty: every such table gets one in CIS 244 (X1 S16).
RLS_ENABLE_ONLY_ALLOWLIST = frozenset()
# Tables where cis_app must read every row like the platform runtime does today (owners.yaml
# cis.rls_parity_tables; CIS 244 parity policies, S243): the 8 FORCE RLS tables + tenant_tour_versions.
RLS_PARITY_TABLES = ("gold_aa_internal.content_exports", "gold_aa_internal.published_tours",
                     "gold_aa_internal.tenant_tour_versions", "gold_aa_internal.webhook_deliveries",
                     "shared.pipeline_runs", "silver_aa_internal.generated_content",
                     "silver_aa_internal.quality_scores", "silver_aa_internal.raw_tours",
                     "silver_aa_internal.seo_context")

# Tenant matrix scope of an RLS table (AA-859 wave 4). The tenant column, first match wins: tenant_id (uuid, or text on
# acp_deliver.tenant_tour_pages, CIS 265), else owner_scope (acp_contract.tour_atoms: 'platform' or the owning tenant's
# uuid as text, CIS 266). A table with neither whose policy reaches the tenant through a parent row: {table: (its key
# column, parent table, the parent's key column)}; the parent has a tenant_id and its own policy for the pool. An RLS
# table with neither a tenant column nor an entry here cannot be judged under a real tenant: its visible rows there are
# an error of the matrix cell (register the table here), never a silent pass.
TENANT_SCOPE_COLUMNS = ("tenant_id", "owner_scope")
PARENT_SCOPED = {
    "acp_shared.angle_gate_option": ("request_id", "acp_shared.angle_gate_request", "request_id"),       # CIS 241
    "acp_shared.quarter_plan_version": ("plan_id", "acp_shared.quarter_plan", "plan_id"),                 # CIS 265
}
UNJUDGED = "not judged: no tenant column and not PARENT_SCOPED"
# The only constants a tenant-pool policy may share with every tenant: the AA master catalog (CIS 239; 265 compares the
# text tenant_id of tenant_tour_pages with a '::text' literal) and AA's platform atoms (266). Any other constant in such
# a policy (another tenant's id) shares nothing: its rows stay cross-tenant.
SHARED_SCOPE_CONSTANTS = frozenset({MASTER_TENANT, PLATFORM_SCOPE})

CIS_SCHEMAS = OWNERS["cis"].schemas
# AA-1038 (TripPlanner tp-028, FORCE slice): the tenant tables of schema tripplanner and the runtime role judged on them
# (cell tenant.tripplanner_isolation, its own login), and the GUC of the jobs Lambda's cross-tenant path (policy
# <table>_system, cell rls.tripplanner_system_scope). Every RLS table of the schema is matrixed; these four must be
# among them, forced.
TP_RUNTIME = "tripplanner"
TP_SCHEMAS = OWNERS["tripplanner"].schemas
TP_TENANT_TABLES = ("tripplanner.outbox", "tripplanner.sessions", "tripplanner.trip_drafts", "tripplanner.trip_events")
TP_SCOPE_SQL = "SELECT pg_catalog.set_config('app.tenant_scope', 'system', true)"
CIS_APP = "cis_app"
CIS_APP_SECRET = dict(OWNERS["cis"].runtime_secrets)[CIS_APP]
TENANT_POOL = "aa_app_user"
RUNTIME_SECRETS = {role: secret for o in OWNERS.values() for role, secret in o.runtime_secrets}
# Runtime roles whose role cells are expected today (cis_app: from rl-001).
LEGACY_RUNTIME_ROLES = ("aa_app_user", "booking", "tripplanner")
CIS_RUNTIME = "cis_runtime"            # label: the login the running api task definition uses
FORBIDDEN_IN_CHAIN = ("rds_superuser", "pg_read_all_data", "pg_write_all_data", MASTER_ROLE)

CIS_APP_LOGIN_KEYS = ("cis_app_secret_ready", "cis_app_password_set")
# Partner CRM (AA-932, owners.yaml crm): crm_app logs in only after Nghiệp writes crm/dev/database-url and DB Migrate
# mode=set-password marks the role (same window as cis_app in X1 S17). Its NOLOGIN roles (owners.yaml
# nologin_roles, rl-004) are reached only by SET LOCAL ROLE: crm_app is NOINHERIT and the only member of each.
CRM_APP = "crm_app"
CRM_APP_LOGIN_KEYS = ("crm_app_secret_ready", "crm_app_password_set")
CRM_OWNER = "crm_owner"
CRM_NOLOGIN_ROLES = ("crm_ai_reader", "crm_eraser", "crm_insights", "crm_support_reader")
# AA-937 (CRM-09, design v3 §4.3 Fix A1): no NOLOGIN reader holds any privilege on an F1 identity-vault table,
# crm.trip_traveler included (the F1 side of the party twins, joinable to F2 by trip_id), and crm_ai_reader /
# crm_insights read their crm-006 views only (no base table at all). Catalog facts (has_table_privilege), keyed on
# crm-006; tables that do not exist yet are skipped (crm.trip_traveler must exist for the cell to pass).
CRM_F1_TABLES = ("crm.traveler", "crm.traveler_health", "crm.traveler_relation", "crm.document", "crm.trip_traveler",
                 "crm.note", "crm.consent", "crm.form_submission", "crm.tenant_key", "crm.integration_credential",
                 "crm.member",
                 # AA-955 (crm-025): the signed evidence (client address, user agent, the sealed envelope with the
                 # typed name), kept through erasure under the claim-period exception.
                 "crm.signature_request", "crm.terms_acceptance", "crm.signature_event",
                 # AA-961 (crm-027): the members' ICS feed token hashes (conf:credential).
                 "crm.calendar_feed")
CRM_VIEW_ONLY_READERS = ("crm_ai_reader", "crm_insights")
# Password roles whose login cell waits for their DSN secret and the set-password marker.
LOGIN_KEYS = {CIS_APP: CIS_APP_LOGIN_KEYS, CRM_APP: CRM_APP_LOGIN_KEYS}
# Cross-app reads (X1 plan S2): each must raise 42501 through the role's own login.
CROSS_APP = (
    ("booking", "tripplanner.sessions", ()),
    ("booking", "shared.tenants", ()),
    ("tripplanner", "booking.trip_cases", ()),
    ("aa_app_user", "booking.trip_cases", ()),
    ("aa_app_user", "tripplanner.sessions", ()),
    (CIS_APP, "booking.trip_cases", ("cis_app_secret_ready", "cis_app_password_set")),
    (CIS_APP, "tripplanner.sessions", ("cis_app_secret_ready", "cis_app_password_set")),
    (CIS_RUNTIME, "booking.trip_cases", ("cis_runtime_on_cis_app",)),
    (CIS_RUNTIME, "tripplanner.sessions", ("cis_runtime_on_cis_app",)),
    # AA-932 (ADR 0008a decision 1, design N5): no cross-schema grant in either direction. crm_app reads nothing
    # outside crm; no AA app role reads crm.* (crm.job exists from crm-001).
    (CRM_APP, "booking.trip_cases", CRM_APP_LOGIN_KEYS),
    (CRM_APP, "tripplanner.sessions", CRM_APP_LOGIN_KEYS),
    (CRM_APP, "shared.tenants", CRM_APP_LOGIN_KEYS),
    ("booking", "crm.job", ("crm-001",)),
    ("tripplanner", "crm.job", ("crm-001",)),
    # AA-1046: the inquiry.submitted contract is retired; TripPlanner tp-027 revokes booking's SELECT on the view (its
    # payload carries every tenant's traveller data, owner view = no RLS) and USAGE on schema tripplanner. Remove this
    # row in the PR of the view's later destructive drop: a missing view answers 42P01, not 42501.
    ("booking", "tripplanner.v_inquiry_outbox", ("tp-027",)),
    ("aa_app_user", "crm.job", ("crm-001",)),
    (CIS_APP, "crm.job", ("crm-001",) + CIS_APP_LOGIN_KEYS),
    (CIS_RUNTIME, "crm.job", ("crm-001", "cis_runtime_on_cis_app")),
    # AA-1105 (root ADR 0022, D3): the AA Academy learner records are CIS only; aa_app_user gets nothing until the agency
    # academy (P7). Expected once CIS 420 (schema learn) is registered.
    ("booking", "learn.learner", ("420",)),
    ("tripplanner", "learn.learner", ("420",)),
    (CRM_APP, "learn.learner", ("420",) + CRM_APP_LOGIN_KEYS),
    ("aa_app_user", "learn.learner", ("420",)),
    # AA-1170: the compliance readiness register is CIS only (platform data, admin page); every other app role gets
    # 42501. Expected once CIS 466 (schema compliance) is registered.
    ("booking", "compliance.control", ("466",)),
    ("tripplanner", "compliance.control", ("466",)),
    (CRM_APP, "compliance.control", ("466",) + CRM_APP_LOGIN_KEYS),
    ("aa_app_user", "compliance.control", ("466",)),
    # AA-1155 (root ADR 0006a A14): booking reads the staff directory only through shared.v_staff_booking_grant (USAGE
    # on schema shared from CIS 462); the directory tables themselves stay closed (42501 before and after 462).
    ("booking", "shared.admin_users", ()),
    ("booking", "shared.staff_app_grant", ()),
    ("booking", "shared.staff_role", ("462",)),
    # The Booking custom role tables are Booking-only; CIS reads the key-only view booking.v_staff_role_capability.
    (CIS_APP, "booking.staff_role", ("bk-062",) + CIS_APP_LOGIN_KEYS),
    # AA-1189 D2: the assortment rule table is Booking-only; CIS reads booking.v_tenant_assortment_v1.
    (CIS_APP, "booking.partner_assortment_rules", ("bk-079",) + CIS_APP_LOGIN_KEYS),
)

# AA-1105: the keys of the migrations that create a runtime schema later (owners.yaml schemas_from).
SCHEMA_KEYS = tuple(sorted({k for o in OWNERS.values() for rp in o.runtime_privileges for _, k in rp.schemas_from}))
VERSION_KEYS = ("rl-001", "243", "bk-014", "tp-013", "244", "rl-002", "245", "rl-003", "rl-004", "269",
                "crm-001", "crm-006", "tp-027", "tp-028") + CONSUMER_GRANT_KEYS + tuple(
                    k for k in SCHEMA_KEYS if k not in CONSUMER_GRANT_KEYS)
TRANSFER_KEYS = {name: f"{name}_transferred" for name in OWNERS}
KEY_TEXT = {
    "rl-001": "rl-001 registered (X1 S3, first apply of the S8 train)",
    "243": "CIS 243 registered (X1 S4)",
    "bk-014": "bk-014 registered (X1 S6)",
    "tp-013": "tp-013 registered (X1 S7)",
    "244": "CIS 244 registered (X1 S16)",
    "rl-002": "rl-002 registered (X1 S20)",
    "245": "CIS 245 registered (X1 S21)",
    "rl-003": "rl-003 registered (AA-932: crm_owner, crm_app, schema crm)",
    "rl-004": "rl-004 registered (AA-932: CRM NOLOGIN roles granted to crm_app, crm_app NOINHERIT)",
    "269": "CIS 269 registered (AA-932: crm_owner may register crm- keys)",
    "crm-001": "crm-001 registered (AA-932: crm.job, crm_app grants and default privileges)",
    "crm-006": "crm-006 registered (AA-937: F1 / F2 complete, the F2 views and the first reader grants)",
    "tp-027": "tp-027 registered (AA-1046: role booking lost the tripplanner.v_inquiry_outbox read and schema USAGE)",
    "tp-028": "tp-028 registered (AA-1038: FORCE row-level security and strict tenant policies on the TripPlanner trip "
              "tables, system scope for the jobs Lambda)",
    "crm_transferred": "crm-001 registered and schema crm owned by crm_owner (AA-932)",
    "crm_app_secret_ready": "crm/dev/database-url holds a crm_app DSN (Nghiệp's hand edit, AA-932)",
    "crm_app_password_set": (f"role crm_app carries the '{PASSWORD_MARKER}' comment of DB Migrate "
                             f"mode=set-password (AA-932)"),
    "booking_transferred": "bk-014 registered and schema booking owned by bk_owner (X1 S6)",
    "tripplanner_transferred": "tp-013 registered and schema tripplanner owned by tp_owner (X1 S7)",
    "cis_transferred": "245 registered and schema shared owned by cis_owner (X1 S21)",
    "cis_app_secret_ready": "aa-cis/dev/rds-cis-app holds a cis_app DSN (X1 S17, Nghiệp's hand edit)",
    "cis_app_password_set": (f"role cis_app carries the '{PASSWORD_MARKER}' comment of DB Migrate "
                             f"mode=set-password (X1 S17)"),
    "cis_runtime_on_cis_app": "the running api task definition injects aa-cis/dev/rds-cis-app (X1 S18)",
    "catalog_login_not_master": "the probe's catalog login is not the RDS master (X1 S22, db_migrator)",
    **{k: f"{k} registered (creates contract consumer grants, owners.yaml expected_from)" for k in CONSUMER_GRANT_KEYS},
    **{k: f"{k} registered (creates a runtime schema, owners.yaml schemas_from)" for k in SCHEMA_KEYS
       if k not in CONSUMER_GRANT_KEYS},
}
NOTES = [
    "Isolation evidence (cross-app reads, RLS counts, tenant matrix) comes only from each role's own login.",
    "The catalog login (RDS master until X1 S22, then db_migrator) reads the catalog only; it is a member of "
    "owner roles (db_migrator also of catalog_owner), so what it can see is never tenant-isolation evidence.",
    "Read-only: READ ONLY transactions, rolled back; counts and names only, no row values, no tenant ids.",
]


# ── SQL (catalog login) ──
REGISTERED_SQL = "SELECT version FROM shared.schema_versions WHERE version = ANY($1::text[]) ORDER BY 1"
ROLE_SQL = """
SELECT rolname, rolcanlogin AS login, rolsuper AS super, rolbypassrls AS bypassrls,
       rolcreaterole AS createrole, rolcreatedb AS createdb, rolreplication AS replication,
       rolconnlimit AS connlimit, rolinherit AS inherit,
       pg_catalog.shobj_description(oid, 'pg_authid') AS comment
  FROM pg_catalog.pg_roles WHERE rolname = $1"""
# Direct members of role $1 (who may SET ROLE to it): the partner CRM's NOLOGIN roles are granted to crm_app only.
MEMBERS_SQL = """
SELECT pg_catalog.pg_get_userbyid(m.member)::text AS role
  FROM pg_catalog.pg_auth_members m JOIN pg_catalog.pg_roles r ON r.oid = m.roleid
 WHERE r.rolname = $1 ORDER BY 1"""
# AA-937: which CRM NOLOGIN reader ($1) holds any privilege on which existing F1 table ($2).
CRM_READER_F1_SQL = """
SELECT r.rolname::text AS role, t.rel,
       pg_catalog.has_table_privilege(r.oid, t.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE') AS granted
  FROM pg_catalog.pg_roles r
 CROSS JOIN (SELECT x AS rel, pg_catalog.to_regclass(x) AS oid FROM unnest($2::text[]) x) t
 WHERE r.rolname = ANY($1::text[]) AND t.oid IS NOT NULL
 ORDER BY 1, 2"""
# AA-937: base tables (not views) of schema crm on which crm_ai_reader / crm_insights ($1) hold any privilege.
CRM_READER_BASE_SQL = """
SELECT r.rolname::text AS role, c.oid::regclass::text AS rel
  FROM pg_catalog.pg_roles r
 CROSS JOIN pg_catalog.pg_class c
 WHERE r.rolname = ANY($1::text[]) AND c.relkind IN ('r', 'p')
   AND c.relnamespace = (SELECT oid FROM pg_catalog.pg_namespace WHERE nspname = 'crm')
   AND pg_catalog.has_table_privilege(r.oid, c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
 ORDER BY 1, 2"""
ANCHOR_SQL = """
SELECT nspname::text AS schema, pg_catalog.pg_get_userbyid(nspowner)::text AS owner
  FROM pg_catalog.pg_namespace WHERE nspname = ANY($1::text[])"""
# Objects of the schemas $2 on which role $1 lacks a baseline privilege ($3 relations, $4 sequences that
# are not identity sequences — INSERT needs no right on those —, $5 functions that are not trigger
# functions — a trigger fires without EXECUTE), plus USAGE on each schema (has_table_privilege alone
# ignores it). Extension members are left out. Partitions are left out too: a query through the parent
# checks the parent's privileges only, and an owner may revoke the runtime role's rights on each
# partition on purpose (crm-007, AA-940: crm.audit_event's monthly partitions are reached through the
# parent only, and a new one is made every month). The relations $6 (the owner-only relations of
# owners.yaml) are left out too: OWNER_ONLY_HELD_SQL checks the opposite on them. Catalog facts: nothing
# runs as $1.
RUNTIME_MISSING_SQL = """
WITH s AS (SELECT n.oid, n.nspname FROM pg_catalog.pg_namespace n WHERE n.nspname = ANY($2::text[])),
ext AS (SELECT d.classid, d.objid FROM pg_catalog.pg_depend d WHERE d.deptype = 'e')
SELECT kind, name, missing FROM (
    SELECT 'schema' AS kind, s.nspname::text AS name,
           CASE WHEN pg_catalog.has_schema_privilege($1, s.oid, 'USAGE') THEN NULL ELSE 'USAGE' END AS missing
      FROM s
    UNION ALL
    SELECT 'relation', s.nspname || '.' || c.relname,
           (SELECT pg_catalog.string_agg(x, ',') FROM pg_catalog.unnest($3::text[]) AS x
             WHERE NOT pg_catalog.has_table_privilege($1, c.oid, x))
      FROM pg_catalog.pg_class c JOIN s ON s.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
       AND NOT (s.nspname || '.' || c.relname) = ANY($6::text[])
       AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_class'::regclass AND ext.objid = c.oid)
    UNION ALL
    SELECT 'sequence', s.nspname || '.' || c.relname,
           (SELECT pg_catalog.string_agg(x, ',') FROM pg_catalog.unnest($4::text[]) AS x
             WHERE NOT pg_catalog.has_sequence_privilege($1, c.oid, x))
      FROM pg_catalog.pg_class c JOIN s ON s.oid = c.relnamespace
     WHERE c.relkind = 'S'
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_class'::regclass
                         AND d.objid = c.oid AND d.deptype = 'i')
       AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_class'::regclass AND ext.objid = c.oid)
    UNION ALL
    SELECT 'function', s.nspname || '.' || p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')',
           (SELECT pg_catalog.string_agg(x, ',') FROM pg_catalog.unnest($5::text[]) AS x
             WHERE NOT pg_catalog.has_function_privilege($1, p.oid, x))
      FROM pg_catalog.pg_proc p JOIN s ON s.oid = p.pronamespace
     WHERE p.prokind IN ('f', 'p') AND p.prorettype <> 'pg_catalog.trigger'::pg_catalog.regtype
       AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_proc'::regclass AND ext.objid = p.oid)
) o
WHERE missing IS NOT NULL
ORDER BY 1, 2"""
# Owner-only relations $2 ("schema.name"): whether each exists and which table privileges role $1 holds
# on it (none expected; an absent relation holds nothing, e.g. before the migration that creates it).
OWNER_ONLY_HELD_SQL = """
SELECT x.name, c.oid IS NOT NULL AS present,
       (SELECT pg_catalog.string_agg(pr, ',' ORDER BY pr)
          FROM pg_catalog.unnest(ARRAY['DELETE', 'INSERT', 'REFERENCES', 'SELECT', 'TRIGGER', 'TRUNCATE',
                                       'UPDATE']) AS pr
         WHERE c.oid IS NOT NULL AND pg_catalog.has_table_privilege($1, c.oid, pr)) AS held
  FROM pg_catalog.unnest($2::text[]) AS x(name)
  LEFT JOIN pg_catalog.pg_class c ON c.oid = pg_catalog.to_regclass(x.name)
 ORDER BY 1"""
# Default privileges in the schemas $1: per row FOR ROLE, object type and what it grants role $2.
DEFAULT_ACL_SQL = """
SELECT n.nspname::text AS schema, d.defaclobjtype::text AS objtype,
       pg_catalog.pg_get_userbyid(d.defaclrole)::text AS for_role,
       coalesce((SELECT pg_catalog.array_agg(a.privilege_type::text ORDER BY a.privilege_type)
                   FROM pg_catalog.aclexplode(d.defaclacl) a
                  WHERE a.grantee = (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = $2)),
                '{}') AS privileges
  FROM pg_catalog.pg_default_acl d JOIN pg_catalog.pg_namespace n ON n.oid = d.defaclnamespace
 WHERE n.nspname = ANY($1::text[])
 ORDER BY 1, 2, 3"""
CHAIN_SQL = """
WITH RECURSIVE ch(roleid, depth, path) AS (
    SELECT m.roleid, 1, ARRAY[r.oid]
      FROM pg_catalog.pg_auth_members m JOIN pg_catalog.pg_roles r ON r.oid = m.member
     WHERE r.rolname = $1
    UNION ALL
    SELECT m.roleid, ch.depth + 1, ch.path || m.member
      FROM pg_catalog.pg_auth_members m JOIN ch ON m.member = ch.roleid
     WHERE ch.depth < 10 AND NOT m.roleid = ANY(ch.path))
SELECT DISTINCT pg_catalog.pg_get_userbyid(roleid)::text AS role FROM ch ORDER BY 1"""
# Everything a role owns in this database (indexes follow their table; array and relation row types
# follow their element / relation).
OWNED_SQL = """
SELECT kind, name FROM (
    SELECT 'database' AS kind, d.datname::text AS name, d.datdba AS owner
      FROM pg_catalog.pg_database d WHERE d.datname = pg_catalog.current_database()
    UNION ALL
    SELECT 'schema', n.nspname::text, n.nspowner FROM pg_catalog.pg_namespace n
    UNION ALL
    SELECT 'relation', n.nspname || '.' || c.relname, c.relowner
      FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind NOT IN ('i', 'I')
    UNION ALL
    SELECT 'function', n.nspname || '.' || p.proname, p.proowner
      FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    UNION ALL
    SELECT 'type', n.nspname || '.' || t.typname, t.typowner
      FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
     WHERE t.typrelid = 0 AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_type a WHERE a.typarray = t.oid)
) o
WHERE o.owner = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = $1)
ORDER BY 1, 2"""
# Objects of the given schemas (schema itself included, extension members left out) that the owner
# role does NOT own; the caller allows view owners (catalog_owner) on views/matviews only.
NOT_OWNED_SQL = """
WITH s AS (
    SELECT n.oid, n.nspname, n.nspowner FROM pg_catalog.pg_namespace n WHERE n.nspname = ANY($1::text[]))
SELECT kind, name, pg_catalog.pg_get_userbyid(owner)::text AS owner FROM (
    SELECT 'schema' AS kind, s.nspname::text AS name, s.nspowner AS owner FROM s
    UNION ALL
    SELECT CASE c.relkind WHEN 'v' THEN 'view' WHEN 'm' THEN 'matview' WHEN 'S' THEN 'sequence'
                          ELSE 'relation' END,
           s.nspname || '.' || c.relname, c.relowner
      FROM pg_catalog.pg_class c JOIN s ON s.oid = c.relnamespace
     WHERE c.relkind NOT IN ('i', 'I')
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_class'::regclass
                         AND d.objid = c.oid AND d.deptype = 'e')
    UNION ALL
    SELECT 'function', s.nspname || '.' || p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')',
           p.proowner
      FROM pg_catalog.pg_proc p JOIN s ON s.oid = p.pronamespace
     WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_proc'::regclass
                         AND d.objid = p.oid AND d.deptype = 'e')
    UNION ALL
    SELECT 'type', s.nspname || '.' || t.typname, t.typowner
      FROM pg_catalog.pg_type t JOIN s ON s.oid = t.typnamespace
     WHERE t.typrelid = 0 AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_type a WHERE a.typarray = t.oid)
       AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_type'::regclass
                         AND d.objid = t.oid AND d.deptype = 'e')
) o
WHERE pg_catalog.pg_get_userbyid(owner) <> $2
ORDER BY 1, 2"""
OWNER_GRANTS_SQL = """
SELECT pg_catalog.has_schema_privilege($1, 'shared', 'USAGE') AS usage_shared,
       pg_catalog.has_table_privilege($1, 'shared.schema_versions', 'SELECT') AS select_registry,
       pg_catalog.has_table_privilege($1, 'shared.schema_versions', 'INSERT') AS insert_registry"""
REGISTRY_WRITES_SQL = """
SELECT pg_catalog.has_table_privilege($1, 'shared.schema_versions', 'INSERT') AS insert,
       pg_catalog.has_table_privilege($1, 'shared.schema_versions', 'UPDATE') AS update,
       pg_catalog.has_table_privilege($1, 'shared.schema_versions', 'DELETE') AS delete,
       pg_catalog.has_table_privilege($1, 'shared.schema_versions', 'TRUNCATE') AS truncate"""
ENABLE_ONLY_SQL = """
SELECT n.nspname || '.' || c.relname AS fq,
       EXISTS (SELECT 1 FROM pg_catalog.pg_policies p
                WHERE p.schemaname = n.nspname AND p.tablename = c.relname
                  AND p.permissive = 'PERMISSIVE' AND $2 = ANY(p.roles)) AS has_policy
  FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = ANY($1::text[]) AND c.relkind IN ('r', 'p')
   AND c.relrowsecurity AND NOT c.relforcerowsecurity
 ORDER BY 1"""
RLS_TABLES_SQL = """
SELECT n.nspname || '.' || c.relname AS fq,
       pg_catalog.quote_ident(n.nspname) || '.' || pg_catalog.quote_ident(c.relname) AS q,
       c.relforcerowsecurity AS forced,
       (SELECT a.attname::text FROM pg_catalog.pg_attribute a
         WHERE a.attrelid = c.oid AND a.attname = ANY($2::text[]) AND a.attnum > 0 AND NOT a.attisdropped
         ORDER BY pg_catalog.array_position($2::text[], a.attname::text) LIMIT 1) AS tenant_col
  FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = ANY($1::text[]) AND c.relkind IN ('r', 'p') AND c.relrowsecurity
 ORDER BY 1"""
# Permissive SELECT/ALL policies that reach the tenant pool role (TO it or TO public): their constant
# tenant ids / owner scopes in SHARED_SCOPE_CONSTANTS are rows the role may read under any tenant (the AA
# master catalog, CIS 239 / 265; the platform atoms, 266).
POOL_POLICIES_SQL = """
SELECT schemaname || '.' || tablename AS fq, coalesce(qual, '') AS qual
  FROM pg_catalog.pg_policies
 WHERE schemaname = ANY($1::text[]) AND permissive = 'PERMISSIVE' AND cmd IN ('SELECT', 'ALL')
   AND ($2 = ANY(roles) OR 'public' = ANY(roles))"""
TENANTS_SQL = "SELECT tenant_id::text FROM shared.tenants ORDER BY created_at, tenant_id"
TTV = "gold_aa_internal.tenant_tour_versions"
SESSIONS_SQL = """
SELECT coalesce(nullif(application_name, ''), '(empty)') AS app, count(*)::int AS n
  FROM pg_catalog.pg_stat_activity
 WHERE usename = $1 AND pid <> pg_catalog.pg_backend_pid() AND backend_type = 'client backend'
   AND coalesce(application_name, '') <> $2
 GROUP BY 1 ORDER BY 1"""
CONNLIMIT_SQL = "SELECT rolconnlimit FROM pg_catalog.pg_roles WHERE rolname = $1"
CONSUMER_SQL = {
    "exists_relation": "SELECT pg_catalog.to_regclass($1) IS NOT NULL",
    "exists_function": "SELECT pg_catalog.to_regprocedure($1) IS NOT NULL",
    "USAGE": "SELECT pg_catalog.has_schema_privilege($1, pg_catalog.split_part($2, '.', 1), 'USAGE')",
    "relation": "SELECT pg_catalog.has_table_privilege($1, $2, $3)",
    "function": "SELECT pg_catalog.has_function_privilege($1, $2, $3)",
}
# `<scope column> = '<constant>'::uuid|text` as pg_policies deparses it: a uuid tenant_id (CIS 239), a text tenant_id
# (CIS 265 tenant_tour_pages, `'…'::text`), owner_scope (CIS 266), each possibly table-qualified or cast to text.
SCOPE_CONST_RE = re.compile(r"\b(?:tenant_id|owner_scope)\)?(?:::text)?\s*=\s*'([^']*)'::(?:uuid|text)\b")


class _Undo(Exception):
    """Raised to roll a savepoint back (undo set_config, keep the transaction usable)."""


# ── pure helpers (unit-tested) ──
def safe_err(e: BaseException) -> str:
    """Error text that can never carry a DSN or a password: server errors keep their SQLSTATE and
    message (PostgreSQL never echoes a password), anything else only its type name."""
    state = getattr(e, "sqlstate", None)
    if state:
        return f"{state} {type(e).__name__}: {(str(e).splitlines() or [''])[0][:160]}"
    code = (getattr(e, "response", None) or {}).get("Error", {}).get("Code")   # botocore ClientError
    return f"{type(e).__name__} {code}" if code else type(e).__name__


def secret_name(value_from: str) -> str:
    """Secrets Manager name from an ECS `valueFrom` (ARN, ARN:json-key::, or a plain name)."""
    if not value_from:
        return ""
    if value_from.startswith("arn:"):
        parts = value_from.split(":")
        name = parts[6] if len(parts) > 6 else ""
        return re.sub(r"-[A-Za-z0-9]{6}$", "", name)
    return value_from


def secret_id(value_from: str) -> str:
    """What GetSecretValue accepts: the ARN without a `:json-key:version-stage:version-id` suffix."""
    if value_from.startswith("arn:"):
        return ":".join(value_from.split(":")[:7])
    return value_from


def normalize_dsn(raw):
    """A usable postgres DSN from a secret value, or None (empty, placeholder, not a DSN).
    Accepts a plain DSN (postgresql:// or postgresql+asyncpg://) or JSON {url|dsn|…} / RDS fields."""
    if not raw:
        return None
    s = raw.strip()
    if s.startswith("{"):
        try:
            obj = json.loads(s)
        except ValueError:
            return None
        for k in ("url", "dsn"):
            if isinstance(obj.get(k), str):
                return normalize_dsn(obj[k])
        if obj.get("host") and obj.get("username"):
            from urllib.parse import quote
            return (f"postgresql://{quote(str(obj['username']), safe='')}:{quote(str(obj.get('password', '')), safe='')}"
                    f"@{obj['host']}:{obj.get('port', 5432)}/{obj.get('dbname') or obj.get('database') or ''}")
        return None
    s = re.sub(r"^(postgres|postgresql)\+[a-z0-9]+://", "postgresql://", s)
    if not re.match(r"^(postgres|postgresql)://", s):
        return None
    return s


def dsn_user(dsn):
    if not dsn:
        return None
    try:
        u = urlparse(dsn).username
    except ValueError:
        return None
    return unquote(u) if u else None


def chain_violations(chain: list) -> list:
    return sorted(r for r in chain if r in FORBIDDEN_IN_CHAIN or r.endswith("_owner"))


def allowed_tenant_constants(policies: list) -> dict:
    """{table fq: [shared constants readable by the tenant pool under any GUC]}: the SHARED_SCOPE_CONSTANTS a
    pool policy of that table compares its tenant column with (uuid or text literal). Another constant shares
    nothing, so a policy that names another tenant's id still shows up as cross-tenant rows."""
    out: dict = {}
    for p in policies:
        for m in SCOPE_CONST_RE.finditer(p["qual"]):
            if m.group(1).lower() in SHARED_SCOPE_CONSTANTS:
                out.setdefault(p["fq"], set()).add(m.group(1).lower())
    return {k: sorted(v) for k, v in out.items()}


def matrix_count_sql(t: dict):
    """The tenant-matrix count for one RLS table (an RLS_TABLES_SQL row) as the tenant pool: visible rows and
    cross-tenant rows, $1 = the GUC tenant (NULL when unset or ''), $2 = the shared constants its pool
    policies name. Cross-tenant = a non-NULL tenant column that is neither $1 nor in $2; for a PARENT_SCOPED
    table, a row without a parent the session can see whose tenant_id is $1 or in $2 (the parent read runs as
    the pool, through the parent's own policy, so a foreign row's parent is invisible). None = no tenant scope."""
    col = t.get("tenant_col")
    if col in TENANT_SCOPE_COLUMNS:
        return (f"SELECT count(*)::bigint AS visible, count(*) FILTER (WHERE {col} IS NOT NULL "
                f"AND {col}::text IS DISTINCT FROM $1 AND NOT (lower({col}::text) = ANY($2::text[])))"
                f"::bigint AS cross FROM {t['q']}")
    if t["fq"] in PARENT_SCOPED:
        key, parent, parent_key = PARENT_SCOPED[t["fq"]]
        return (f"SELECT count(*)::bigint AS visible, count(*) FILTER (WHERE NOT EXISTS (SELECT 1 FROM {parent} p "
                f"WHERE p.{parent_key} = c.{key} AND (p.tenant_id::text = $1 "
                f"OR lower(p.tenant_id::text) = ANY($2::text[]))))::bigint AS cross FROM {t['q']} c")
    return None


def tenant_labels(tenant_ids: list) -> dict:
    """{tenant id: label}; ids never leave the task, labels do."""
    labels, k = {}, 0
    for t in tenant_ids:
        if t.lower() == MASTER_TENANT:
            labels[t] = "master"
        else:
            k += 1
            labels[t] = f"t{k}"
    return labels


def ownership_offenders(rows: list, owner: "ProbeOwner") -> list:
    """Rows of NOT_OWNED_SQL that break "every object owned by the owner role": view owners may own
    views/matviews only."""
    return [r for r in rows
            if not (r["owner"] in owner.view_owner_roles and r["kind"] in ("view", "matview"))]


def pending_schemas(rp: "RuntimePrivileges", keys: dict) -> frozenset:
    """The schemas of rp.schemas_from whose creating migration is not registered yet (AA-1105): not expected."""
    return frozenset(s for s, k in rp.schemas_from if not keys.get(k, False))


def default_acl_findings(rows: list, rp: "RuntimePrivileges", owner: "ProbeOwner", live_owner: str,
                         pending: frozenset = frozenset()) -> list:
    """What breaks "objects the owner creates later reach the runtime role" (DEFAULT_ACL_SQL rows of the
    owner's schemas, privileges as granted to rp.role): a missing or short row FOR ROLE <live owner of the
    anchor schema> IN SCHEMA s for each owners.yaml default_acl object type, and, once the live owner is
    no longer the master, any FOR ROLE <master> row left in the owner's schemas (the transfer revokes
    them; a leftover means the master would still be the creator the default privileges follow)."""
    words = {v: k for k, v in DEFACL_OBJTYPE.items()}
    have = {(r["schema"], r["objtype"], r["for_role"]): set(r["privileges"] or ()) for r in rows}
    out = []
    for schema in rp.schemas:
        if schema in pending:
            continue                   # its migration is not applied yet (owners.yaml schemas_from)
        for word, privs in rp.default_acl:
            got = have.get((schema, DEFACL_OBJTYPE[word], live_owner))
            if got is None:
                out.append(f"no default privileges FOR ROLE {live_owner} IN SCHEMA {schema} ON {word.upper()}")
            elif not set(privs) <= got:
                out.append(f"FOR ROLE {live_owner} IN SCHEMA {schema} ON {word.upper()}: {rp.role} lacks "
                           f"{','.join(sorted(set(privs) - got))}")
    if live_owner != MASTER_ROLE:
        out += [f"FOR ROLE {MASTER_ROLE} IN SCHEMA {r['schema']} ON {words.get(r['objtype'], r['objtype']).upper()} "
                f"left after the transfer"
                for r in rows if r["for_role"] == MASTER_ROLE and r["schema"] in owner.schemas]
    return sorted(set(out))


def consumer_kind(obj: str) -> str:
    """'function' for schema.name(args), else 'relation'."""
    return "function" if obj.endswith(")") else "relation"


@dataclass
class Cell:
    id: str
    group: str
    title: str
    when: tuple = ()                 # state keys that must all be true for the cell to be expected
    ok: bool = False                 # the check holds right now
    detail: dict = field(default_factory=dict)
    error: str = ""                  # could not evaluate (counts as not ok)
    pending_without_key: bool = False
    warn_while_pending: bool = False

    def status(self, keys: dict) -> str:
        if self.pending_without_key:
            return "FAIL" if self.ok else "pending"       # passes already: drop the pending flag
        expected = all(keys.get(k, False) for k in self.when)
        if expected:
            return "pass" if self.ok and not self.error else "FAIL"
        return "ready" if self.ok and not self.error else "pending"

    def as_json(self, keys: dict) -> dict:
        st = self.status(keys)
        out = {"id": self.id, "group": self.group, "title": self.title, "status": st,
               "expected": all(keys.get(k, False) for k in self.when) and not self.pending_without_key,
               "when": [KEY_TEXT.get(k, k) for k in self.when], "detail": self.detail}
        if self.error:
            out["error"] = self.error
        if self.warn_while_pending and st == "pending":
            out["warn"] = True
        return out


def state_keys(facts: dict) -> dict:
    reg = set(facts["catalog"]["registered"])
    keys = {v: v in reg for v in VERSION_KEYS}
    # An ownership transfer is in force while its key is registered AND the anchor schema is owned by the
    # owner role (the same live fact DB Migrate's role switch reads). Registry rows are never deleted, so
    # after a planned rollback (a roles/ undo file) the anchor is the master's again and the cells keyed
    # on it go back to pending instead of failing every night.
    anchors = facts["catalog"].get("anchor_owner", {})
    for name, o in OWNERS.items():
        keys[TRANSFER_KEYS[name]] = keys[o.transfer_key] and anchors.get(o.anchor_schema) == o.owner_role
    keys["cis_runtime_on_cis_app"] = secret_name(facts["cis_runtime"]["value_from"]) == CIS_APP_SECRET
    keys["cis_app_secret_ready"] = facts["logins"].get(CIS_APP, {}).get("secret_user") == CIS_APP
    keys["cis_app_password_set"] = PASSWORD_MARKER in (facts["roles"].get(CIS_APP, {}).get("comment") or "")
    keys["crm_app_secret_ready"] = facts["logins"].get(CRM_APP, {}).get("secret_user") == CRM_APP
    keys["crm_app_password_set"] = PASSWORD_MARKER in (facts["roles"].get(CRM_APP, {}).get("comment") or "")
    keys["catalog_login_not_master"] = facts["catalog"]["login"] != MASTER_ROLE
    return keys


ELEVATED_ATTRS = ("super", "bypassrls", "createrole", "createdb", "replication")
RUNTIME_ATTRS_TITLE = "LOGIN, not SUPERUSER / BYPASSRLS / CREATEROLE / CREATEDB / REPLICATION"


def _role_cells(cid: str, label: str, info: dict, when: tuple) -> list:
    """Attributes, membership chain, owned objects and connection limit of one runtime role."""
    if info.get("error") or not info.get("exists"):
        err = info.get("error") or f"role {label} does not exist"
        return [Cell(f"{cid}.{k}", "runtime role", f"{label}: {t}", when, error=err)
                for k, t in (("attributes", RUNTIME_ATTRS_TITLE),
                             ("membership", "member of no owner/master/rds_superuser/pg_*_all_data role"),
                             ("owns_nothing", "owns no object"), ("connection_limit", "has a CONNECTION LIMIT"))]
    bad_chain = chain_violations(info["chain"])
    owned = info["owned"]
    return [
        # CREATEROLE too: on PostgreSQL 15 a CREATEROLE role can grant itself any non-superuser role
        # (bk_owner, cis_owner, pg_read_all_data, …) and SET ROLE into every schema, whatever its
        # memberships are today; CREATEDB / REPLICATION have no business on a runtime role either.
        Cell(f"{cid}.attributes", "runtime role", f"{label}: {RUNTIME_ATTRS_TITLE}", when,
             ok=info["login"] and not any(info.get(a) for a in ELEVATED_ATTRS),
             detail={"role": info["rolname"], "login": info["login"],
                     **{a: info.get(a) for a in ELEVATED_ATTRS}}),
        Cell(f"{cid}.membership", "runtime role",
             f"{label}: member of no owner/master/rds_superuser/pg_*_all_data role", when,
             ok=not bad_chain, detail={"role": info["rolname"], "member_of": info["chain"][:SAMPLE * 2],
                                       "forbidden": bad_chain}),
        Cell(f"{cid}.owns_nothing", "runtime role", f"{label}: owns no object (DM-1.3)", when,
             ok=not owned, detail={"role": info["rolname"], "owned": len(owned),
                                   "sample": [f"{o['kind']} {o['name']}" for o in owned[:SAMPLE]]}),
        Cell(f"{cid}.connection_limit", "runtime role", f"{label}: has a CONNECTION LIMIT (C2.2)", when,
             ok=info["connlimit"] > 0, detail={"role": info["rolname"], "connection_limit": info["connlimit"]}),
    ]


def _crm_nologin_cells(roles: dict) -> list:
    """rl-004: each CRM NOLOGIN role exists, cannot log in, has no elevated attribute, owns nothing, is a member of
    nothing and is granted to crm_app only (a PostgreSQL 16+ ADMIN row of the creating master is tolerated); crm_app
    is NOINHERIT, so it never holds a reader's rights and no policy TO <reader> applies to its own session."""
    cells = []
    for r in CRM_NOLOGIN_ROLES:
        info = roles.get(r, {})
        members = [m for m in info.get("members", []) if m != MASTER_ROLE]
        ok = (bool(info.get("exists")) and not info.get("login") and not any(info.get(a) for a in ELEVATED_ATTRS)
              and not info.get("owned") and not info.get("chain") and members == [CRM_APP])
        cells.append(Cell(f"nologin.{r}", "owner role",
                          f"{r}: NOLOGIN, no elevated attribute, owns nothing, member of nothing, granted to "
                          f"{CRM_APP} only", ("rl-004",), ok=ok, error=info.get("error", ""),
                          detail={"exists": info.get("exists"), "login": info.get("login"),
                                  "owned": len(info.get("owned", [])), "member_of": info.get("chain", []),
                                  "granted_to": info.get("members", [])}))
    app = roles.get(CRM_APP, {})
    ok = bool(app.get("exists")) and app.get("inherit") is False and sorted(app.get("chain", [])) == list(
        CRM_NOLOGIN_ROLES)
    cells.append(Cell(f"role.{CRM_APP}.noinherit", "runtime role",
                      f"{CRM_APP}: NOINHERIT, member of exactly the CRM NOLOGIN roles (SET LOCAL ROLE only)",
                      ("rl-004",), ok=ok, error=app.get("error", ""),
                      detail={"inherit": app.get("inherit"), "member_of": app.get("chain", [])}))
    return cells


def _crm_vault_cells(info: dict) -> list:
    """crm-006 (AA-937, design v3 §4.3 Fix A1): the F1 vault, crm.trip_traveler included, is reached by no CRM NOLOGIN
    reader; crm_ai_reader and crm_insights hold no privilege on any base table of crm (their views only)."""
    err = info.get("error", "") if info else "CRM reader privileges not collected"
    checked = info.get("checked", []) if info else []
    cells = []
    for r in CRM_NOLOGIN_ROLES:
        hits = [x["rel"] for x in (info or {}).get("f1", []) if x["role"] == r]
        cells.append(Cell(f"vault.{r}", "owner role",
                          f"{r}: no privilege on any F1 vault table, crm.trip_traveler included (design v3 §4.3)",
                          ("crm-006",), ok=not err and not hits and "crm.trip_traveler" in checked, error=err,
                          detail={"granted": hits, "tables_checked": len(checked)}))
    for r in CRM_VIEW_ONLY_READERS:
        hits = [x["rel"] for x in (info or {}).get("base", []) if x["role"] == r]
        cells.append(Cell(f"views_only.{r}", "owner role",
                          f"{r}: no privilege on any base table of crm, its crm-006 views only", ("crm-006",),
                          ok=not err and not hits, error=err, detail={"base_tables": hits[:SAMPLE]}))
    return cells


def tp_tenant_cells(facts: dict) -> list:
    """AA-1038 (tp-028): the TripPlanner tenant matrix through `tripplanner`'s own login, and its system scope."""
    tm = facts.get("tp_matrix", {})
    cross, errors = [], []
    for fq, modes in sorted(tm.get("tables", {}).items()):
        for mode, r in modes.items():
            if r.get("error"):
                errors.append(f"{fq} [{mode}] {r['error']}")
            elif (r.get("cross") or 0) > 0:
                cross.append(f"{fq} [{mode}] cross={r['cross']} visible={r['visible']}")
            elif r.get("cross") is None and (r.get("visible") or 0) > 0:
                errors.append(f"{fq} [{mode}] {UNJUDGED} ({r['visible']} visible rows)")
    rls = {t["fq"]: t for t in facts.get("_tp_rls_tables", [])}
    not_forced = [t for t in TP_TENANT_TABLES if not rls.get(t, {}).get("forced")]
    matrixed = set(tm.get("tables", {}))
    unmatrixed = [t for t in TP_TENANT_TABLES if t not in matrixed]
    login = facts["logins"].get(TP_RUNTIME, {})
    err = tm.get("error", "") or login.get("error", "") or ("; ".join(errors[:3]) if errors else "")
    cells = [Cell("tenant.tripplanner_isolation", "tenant",
                  f"{TP_RUNTIME} (own login) sees no tenant row under unset/empty/forged GUC and no other tenant's row "
                  f"under each tenant GUC, on every RLS table of schema tripplanner; "
                  f"{', '.join(t.split('.', 1)[1] for t in TP_TENANT_TABLES)} FORCE row-level security (tp-028)",
                  ("tp-028",), ok=not err and not cross and not not_forced and not unmatrixed,
                  error=err,
                  detail={"tables": len(matrixed), "modes": tm.get("modes", []), "cross_tenant": cross[:SAMPLE],
                          "errors": errors[:SAMPLE], "not_forced": not_forced, "not_matrixed": unmatrixed,
                          "matrix": f"see the `matrix` records of role {TP_RUNTIME}"})]
    ts = facts.get("tp_system", {})
    ref, got = ts.get("reference", {}), ts.get(TP_RUNTIME, {})
    mismatch = []
    for t in TP_TENANT_TABLES:
        r, g = ref.get(t, []), got.get(t, {})
        if g.get("error") or not r or "system" not in g:
            mismatch.append(f"{t}: {g.get('error') or ('no reference count' if not r else 'not counted')}")
        elif g["system"] not in r:
            mismatch.append(f"{t}: {TP_RUNTIME} {g['system']} under the system scope, reference {r}")
    cells.append(Cell("rls.tripplanner_system_scope", "rls",
                      f"{TP_RUNTIME} (own login) under app.tenant_scope = 'system' (the jobs Lambda's path, policy "
                      f"<table>_system) reads every row of the {len(TP_TENANT_TABLES)} tenant tables (= catalog login "
                      f"count; tp-028)", ("tp-028",),
                      ok=not ts.get("error") and not login.get("error") and not mismatch,
                      error=ts.get("error", "") or login.get("error", ""),
                      detail={"tables": len(TP_TENANT_TABLES), "mismatch": mismatch[:SAMPLE]}))
    return cells


def build_cells(facts: dict, keys: dict) -> list:
    cells: list = []
    roles = facts["roles"]

    # Runtime roles (catalog facts).
    for r in LEGACY_RUNTIME_ROLES:
        cells += _role_cells(f"role.{r}", r, roles.get(r, {}), ())
    cells += _role_cells(f"role.{CIS_APP}", CIS_APP, roles.get(CIS_APP, {}), ("rl-001",))
    cells += _role_cells(f"role.{CRM_APP}", CRM_APP, roles.get(CRM_APP, {}), ("rl-003",))
    rt_user = facts["cis_runtime"].get("user")
    cells += _role_cells("role.cis_runtime", f"CIS runtime ({rt_user or 'unknown'})",
                         roles.get(rt_user, {}) if rt_user else {"error": facts["cis_runtime"].get("error")
                                                                  or "CIS runtime login unknown"},
                         ("cis_runtime_on_cis_app",))

    # Owner roles (rl-001, rl-002).
    for owner, key in (("bk_owner", "rl-001"), ("tp_owner", "rl-001"), ("cis_owner", "rl-002"), (CRM_OWNER, "rl-003")):
        info = roles.get(owner, {})
        ok = bool(info.get("exists")) and not info.get("login") and not any(info.get(a) for a in ELEVATED_ATTRS)
        cells.append(Cell(f"owner_role.{owner}", "owner role",
                          f"{owner}: NOLOGIN, not SUPERUSER / BYPASSRLS / CREATEROLE / CREATEDB / REPLICATION",
                          (key,), ok=ok, error=info.get("error", ""),
                          detail={k: info.get(k) for k in ("exists", "login", *ELEVATED_ATTRS)}))

    # Partner CRM NOLOGIN roles (rl-004): reached only by SET LOCAL ROLE from crm_app, which is NOINHERIT.
    cells += _crm_nologin_cells(roles)
    cells += _crm_vault_cells(facts.get("crm_readers", {}))

    # Logins through each role's own secret.
    # cis_app: Nghiệp writes its DSN first (S17), set-password runs after; in between the login fails
    # with 28P01. Expected only once set-password has marked the role; a warning while the secret is
    # ready but the marker is missing (so a forgotten set-password does not stay silent).
    for role, login in sorted(facts["logins"].items()):
        when = LOGIN_KEYS.get(role, ())
        pw_gap = bool(when) and keys.get(when[0], False) and not keys.get(when[1], False)
        expected_user = None if role == CIS_RUNTIME else role
        ok = not login.get("error") and (expected_user is None or login.get("current_user") == expected_user)
        cells.append(Cell(f"login.{role}", "login", f"{role}: logs in with its own secret "
                          f"{login.get('secret', '?')}", when, ok=ok, error=login.get("error", ""),
                          detail={"secret": login.get("secret"), "current_user": login.get("current_user")},
                          warn_while_pending=pw_gap))

    # Cross-app reads (42501 through the role's own login).
    for role, target, when in CROSS_APP:
        login = facts["logins"].get(role, {})
        res = login.get("cross", {}).get(target)
        if login.get("error") or res is None:
            cells.append(Cell(f"cross.{role}.{target}", "cross-app", f"{role} cannot read {target} (42501)", when,
                              error=login.get("error") or "not probed"))
            continue
        cells.append(Cell(f"cross.{role}.{target}", "cross-app", f"{role} cannot read {target} (42501)", when,
                          ok=res.get("sqlstate") == "42501",
                          detail={"login": login.get("current_user"), **res}))

    # Ownership of each owner's schemas.
    for name, owner in OWNERS.items():
        own = facts["ownership"].get(name, {})
        offenders = own.get("offenders", [])
        cells.append(Cell(f"ownership.{name}", "ownership",
                          f"every object in {', '.join(owner.schemas) if len(owner.schemas) < 3 else name + ' schemas'} "
                          f"owned by {owner.owner_role}", (TRANSFER_KEYS[name],),
                          ok=not own.get("error") and not offenders, error=own.get("error", ""),
                          detail={"not_owned": len(offenders),
                                  "sample": [f"{o['kind']} {o['name']} ({o['owner']})" for o in offenders[:SAMPLE]]}))

    # Runtime grants: the runtime role can use every object of its schemas (existing objects: baseline
    # privilege per kind; future objects: default privileges FOR ROLE <live owner>). The failure X1 is
    # most likely to cause is a runtime role losing a grant (42501 after deploy), not a cross-app read.
    for name, owner in OWNERS.items():
        key = owner.runtime_privileges_from or TRANSFER_KEYS[name]
        live = facts["catalog"].get("anchor_owner", {}).get(owner.anchor_schema)
        for rp in owner.runtime_privileges:
            suffix = "" if len(owner.runtime_privileges) == 1 else f".{rp.role}"
            g = facts["runtime_grants"].get(name, {}).get(rp.role, {})
            missing = g.get("missing", [])
            cells.append(Cell(f"runtime_grants.{name}{suffix}", "runtime grants",
                              f"{rp.role}: USAGE on its {len(rp.schemas)} schema(s), SELECT on every relation, USAGE on "
                              f"every non-identity sequence"
                              + (", EXECUTE on every non-trigger function" if dict(rp.objects).get("function")
                                 else " (functions granted by name)"), (key,),
                              ok=not g.get("error") and not missing, error=g.get("error", ""),
                              detail={"missing": len(missing),
                                      "sample": [f"{m['kind']} {m['name']}: {m['missing']}"
                                                 for m in missing[:SAMPLE]]}))
            if rp.owner_only:
                o = facts.get("owner_only", {}).get(name, {}).get(rp.role, {})
                held = [r for r in o.get("relations", []) if r.get("held")]
                cells.append(Cell(f"owner_only.{name}{suffix}", "runtime grants",
                                  f"{rp.role}: no privilege on the owner-only relation(s) "
                                  f"{', '.join(rp.owner_only)} (absent: nothing to hold)", (key,),
                                  ok=not o.get("error") and not held, error=o.get("error", ""),
                                  detail={"held": [f"{r['name']}: {r['held']}" for r in held[:SAMPLE]],
                                          "present": [r["name"] for r in o.get("relations", [])
                                                      if r.get("present")]}))
            d = facts["default_acl"].get(name, {}).get(rp.role, {})
            found = [] if d.get("error") else default_acl_findings(d.get("rows", []), rp, owner, live or "?",
                                                                   pending_schemas(rp, keys))
            cells.append(Cell(f"default_acl.{name}{suffix}", "runtime grants",
                              f"default privileges FOR ROLE <live owner of {owner.anchor_schema}> grant {rp.role} "
                              f"{', '.join(w for w, _ in rp.default_acl)}; no FOR ROLE {MASTER_ROLE} row once "
                              f"transferred", (key,), ok=not d.get("error") and not found, error=d.get("error", ""),
                              detail={"live_owner": live, "findings": found[:SAMPLE * 2]}))
    cg = facts["consumer"]
    for key in ("",) + CONSUMER_GRANT_KEYS:
        grants = [c for c in cg.get("grants", []) if c.get("from", "") == key]
        bad = [f"{c['grantee']} {c['object']}: {', '.join(c['missing'])}" for c in grants if c["missing"]]
        cells.append(Cell(f"consumer.contract_grants.{key}" if key else "consumer.contract_grants", "runtime grants",
                          f"contract consumer grants created by {key} held (owners.yaml consumer_grants)" if key else
                          "contract consumer grants on single objects still held (owners.yaml consumer_grants)",
                          (key,) if key else (),
                          ok=not cg.get("error") and not bad and bool(grants), error=cg.get("error", ""),
                          detail={"checked": len(grants), "missing": bad}))

    # Owner roles may register their own keys (CIS 243); cis_app may not write the registry (244).
    for owner, key in (("bk_owner", "243"), ("tp_owner", "243"), (CRM_OWNER, "269")):
        g = facts["owner_grants"].get(owner, {})
        ok = not g.get("error") and g.get("usage_shared") and g.get("select_registry") and g.get("insert_registry")
        cells.append(Cell(f"registry.{owner}", "registry",
                          f"{owner}: USAGE on shared + SELECT, INSERT on shared.schema_versions", (key,),
                          ok=bool(ok), error=g.get("error", ""), detail={k: v for k, v in g.items() if k != "error"}))
    w = facts["registry_writes"].get(CIS_APP, {})
    cells.append(Cell(f"registry.{CIS_APP}", "registry",
                      f"{CIS_APP}: no INSERT/UPDATE/DELETE/TRUNCATE on shared.schema_versions", ("rl-001",),
                      ok=not w.get("error") and not any(w.get(k) for k in ("insert", "update", "delete", "truncate")),
                      error=w.get("error", ""), detail={k: v for k, v in w.items() if k != "error"}))

    # Standing RLS cell: every ENABLE-without-FORCE CIS table has a permissive policy TO cis_app.
    eo = facts["rls_enable_only"]
    missing = [t["fq"] for t in eo.get("tables", []) if not t["has_policy"] and t["fq"] not in RLS_ENABLE_ONLY_ALLOWLIST]
    cells.append(Cell("rls.enable_only_has_cis_app_policy", "rls",
                      "every ENABLE-without-FORCE CIS table has a permissive policy TO cis_app (or is allowlisted)",
                      ("244",), ok=not eo.get("error") and not missing, error=eo.get("error", ""),
                      detail={"tables": len(eo.get("tables", [])), "missing": missing[:SAMPLE * 2]}))

    # Tenant matrix through aa_app_user's own login.
    tm = facts["tenant_matrix"]
    cross = []
    errors = []
    for fq, modes in sorted(tm.get("tables", {}).items()):
        for mode, r in modes.items():
            if r.get("error") and not r["error"].startswith("42501"):
                errors.append(f"{fq} [{mode}] {r['error']}")
            elif (r.get("cross") or 0) > 0:
                cross.append(f"{fq} [{mode}] cross={r['cross']} visible={r['visible']}")
            elif r.get("cross") is None and (r.get("visible") or 0) > 0:
                errors.append(f"{fq} [{mode}] {UNJUDGED} ({r['visible']} visible rows)")
    cells.append(Cell("tenant.aa_app_user_isolation", "tenant",
                      "aa_app_user sees 0 cross-tenant rows under unset/empty/forged/each tenant GUC", (),
                      ok=not tm.get("error") and not cross and not errors and bool(tm.get("tables")),
                      error=tm.get("error", "") or ("; ".join(errors[:3]) if errors else ""),
                      detail={"tables": len(tm.get("tables", {})), "modes": tm.get("modes", []),
                              "cross_tenant": cross[:SAMPLE], "errors": errors[:SAMPLE],
                              "matrix": "see the `matrix` records (one per table)"}))

    fp = facts.get("force_parity", {})
    ref, got = fp.get("reference", {}), fp.get("cis_app", {})
    mismatch = []
    for t in RLS_PARITY_TABLES:
        r, g = ref.get(t, []), got.get(t, {})
        if g.get("error") or not r or "plain" not in g:
            mismatch.append(f"{t}: {g.get('error') or ('no reference count' if not r else 'not counted')}")
        elif g["plain"] not in r or g["forged"] not in r:
            mismatch.append(f"{t}: cis_app {g['plain']} (no GUC) / {g['forged']} (forged GUC), reference {r}")
    cells.append(Cell("rls.force_parity.cis_app", "rls",
                      f"cis_app (own login) reads every row of the {len(RLS_PARITY_TABLES)} RLS parity tables (FORCE "
                      f"+ tenant_tour_versions) without a GUC and under a forged one (= catalog login count; 244)",
                      ("244",) + CIS_APP_LOGIN_KEYS, ok=not fp.get("error") and not mismatch,
                      error=fp.get("error", ""), detail={"tables": len(RLS_PARITY_TABLES),
                                                         "mismatch": mismatch[:SAMPLE]}))

    cells.extend(tp_tenant_cells(facts))

    ttv = facts["ttv"]
    cells.append(Cell("tenant.cis_runtime_sees_all_ttv", "tenant",
                      f"CIS runtime sees every row of {TTV} without a GUC (ENABLE-only owner exemption / 244 policy)",
                      (), ok=not ttv.get("error") and ttv.get("runtime") is not None
                      and ttv.get("runtime") in ttv.get("reference", []),
                      error=ttv.get("error", ""), detail={k: v for k, v in ttv.items() if k != "error"}))

    # Sessions.
    s = facts["sessions"]
    dm = s.get("db_migrator", {})
    cells.append(Cell("sessions.db_migrator_below_limit", "sessions",
                      "db_migrator sessions < its CONNECTION LIMIT - 1", ("rl-002",),
                      ok=not dm.get("error") and dm.get("limit", -1) > 0 and dm.get("n", 0) < dm.get("limit", 0) - 1,
                      error=dm.get("error", ""), detail={k: v for k, v in dm.items() if k != "error"}))
    ms = s.get("master", {})
    cells.append(Cell("sessions.master_break_glass_only", "sessions",
                      f"no {MASTER_ROLE} session other than this probe (break-glass only after X1 S22)",
                      ("catalog_login_not_master",), ok=not ms.get("error") and not ms.get("sessions"),
                      error=ms.get("error", ""), detail={"sessions": ms.get("sessions", [])},
                      warn_while_pending=True))
    return cells


def summarize(cells: list, keys: dict) -> dict:
    counts = {"pass": 0, "FAIL": 0, "pending": 0, "ready": 0}
    for c in cells:
        counts[c.status(keys)] += 1
    return {**counts, "cells": len(cells), "exit": 1 if counts["FAIL"] else 0}


def emit(kind: str, obj) -> None:
    print(f"PROBE {kind} " + json.dumps(obj, default=str, sort_keys=True, separators=(",", ":")), flush=True)


# ── DB collection (inside the task) ──
class Secrets:
    """Secrets Manager in the task; a local JSON map {secret id or name: DSN} for a dry run."""

    def __init__(self, cfg: dict):
        self.local = None
        if cfg.get("dsn_file"):
            with open(cfg["dsn_file"], encoding="utf-8") as f:
                self.local = json.load(f)
        else:
            import boto3   # only inside the task
            self.sm = boto3.client("secretsmanager", region_name=cfg.get("region") or "us-west-1")

    def get(self, sid: str):
        if self.local is not None:
            if sid not in self.local and secret_name(sid) not in self.local:
                raise LookupError("secret not found")
            return self.local.get(sid, self.local.get(secret_name(sid)))
        return self.sm.get_secret_value(SecretId=secret_id(sid)).get("SecretString")


async def connect(dsn: str, cfg: dict):
    import asyncpg   # only inside the task
    ssl = cfg.get("ssl", "require")
    return await asyncpg.connect(dsn, ssl=None if ssl == "disable" else ssl, timeout=20,
                                 server_settings=SESSION_SETTINGS)


async def _savepoint(conn, fn):
    """Run fn() in a savepoint that is always rolled back; returns (value, error)."""
    box = {}
    try:
        async with conn.transaction():
            box["v"] = await fn()
            raise _Undo()
    except _Undo:
        return box.get("v"), None
    except Exception as e:  # noqa: BLE001 — record, keep probing
        return None, e


async def _role_info(conn, role: str) -> dict:
    row = await conn.fetchrow(ROLE_SQL, role)
    if row is None:
        return {"exists": False}
    info = {"exists": True, **dict(row)}
    info["chain"] = [r["role"] for r in await conn.fetch(CHAIN_SQL, role)]
    info["owned"] = [dict(r) for r in await conn.fetch(OWNED_SQL, role)]
    info["members"] = [r["role"] for r in await conn.fetch(MEMBERS_SQL, role)]
    return info


async def collect_catalog(conn, cfg: dict, facts: dict, runtime_user) -> list:
    """Catalog facts as the catalog login. Returns the tenant ids (never emitted)."""
    facts["catalog"]["login"] = await conn.fetchval("SELECT session_user::text")
    facts["catalog"]["server_version"] = await conn.fetchval("SELECT current_setting('server_version')")
    # Every user-table read runs in a savepoint that is rolled back: its ACCESS SHARE lock is released at
    # once, so the probe never holds a lock a migration's ALTER would queue behind.
    v, e = await _savepoint(conn, lambda: conn.fetch(REGISTERED_SQL, list(VERSION_KEYS)))
    if e:
        raise RuntimeError(f"state keys: shared.schema_versions unreadable: {safe_err(e)}")
    facts["catalog"]["registered"] = [r["version"] for r in v]
    anchors = sorted({o.anchor_schema for o in OWNERS.values()})
    v, e = await _savepoint(conn, lambda: conn.fetch(ANCHOR_SQL, anchors))
    if e:
        raise RuntimeError(f"state keys: anchor schema owners unreadable: {safe_err(e)}")
    facts["catalog"]["anchor_owner"] = {r["schema"]: r["owner"] for r in v}

    names = set(LEGACY_RUNTIME_ROLES) | {CIS_APP, "bk_owner", "tp_owner", "cis_owner", CRM_APP, CRM_OWNER,
                                         *CRM_NOLOGIN_ROLES}
    if runtime_user:
        names.add(runtime_user)
    for role in sorted(names):
        v, e = await _savepoint(conn, lambda role=role: _role_info(conn, role))
        facts["roles"][role] = v if e is None else {"error": safe_err(e)}

    async def crm_readers():
        f1 = await conn.fetch(CRM_READER_F1_SQL, list(CRM_NOLOGIN_ROLES), list(CRM_F1_TABLES))
        base = await conn.fetch(CRM_READER_BASE_SQL, list(CRM_VIEW_ONLY_READERS))
        return {"checked": sorted({r["rel"] for r in f1}),
                "f1": [{"role": r["role"], "rel": r["rel"]} for r in f1 if r["granted"]],
                "base": [{"role": r["role"], "rel": r["rel"]} for r in base]}
    v, e = await _savepoint(conn, crm_readers)
    facts["crm_readers"] = {"error": safe_err(e)} if e else v

    for name, owner in OWNERS.items():
        v, e = await _savepoint(conn, lambda o=owner: conn.fetch(NOT_OWNED_SQL, list(o.schemas), o.owner_role))
        facts["ownership"][name] = ({"error": safe_err(e)} if e else
                                    {"offenders": ownership_offenders([dict(r) for r in v], owner)})

    for name, owner in OWNERS.items():
        for rp in owner.runtime_privileges:
            if not facts["roles"].get(rp.role, {}).get("exists"):
                err = {"error": f"role {rp.role} does not exist"}
                facts["runtime_grants"].setdefault(name, {})[rp.role] = err
                facts["default_acl"].setdefault(name, {})[rp.role] = err
                if rp.owner_only:
                    facts["owner_only"].setdefault(name, {})[rp.role] = err
                continue
            kinds = dict(rp.objects)
            v, e = await _savepoint(conn, lambda rp=rp, kinds=kinds: conn.fetch(
                RUNTIME_MISSING_SQL, rp.role, list(rp.schemas), list(kinds.get("relation", ())),
                list(kinds.get("sequence", ())), list(kinds.get("function", ())), list(rp.owner_only)))
            facts["runtime_grants"].setdefault(name, {})[rp.role] = (
                {"error": safe_err(e)} if e else {"missing": [dict(r) for r in v]})
            if rp.owner_only:
                v, e = await _savepoint(conn, lambda rp=rp: conn.fetch(OWNER_ONLY_HELD_SQL, rp.role,
                                                                       list(rp.owner_only)))
                facts["owner_only"].setdefault(name, {})[rp.role] = (
                    {"error": safe_err(e)} if e else {"relations": [dict(r) for r in v]})
            v, e = await _savepoint(conn, lambda o=owner, rp=rp: conn.fetch(DEFAULT_ACL_SQL, list(o.schemas), rp.role))
            facts["default_acl"].setdefault(name, {})[rp.role] = (
                {"error": safe_err(e)} if e else {"rows": [dict(r) for r in v]})

    async def consumer():
        out = []
        for grantee, privs, obj, key in CONSUMER_GRANTS:
            kind = consumer_kind(obj)
            # An object its migration has not created yet: "absent", never an error that would hide the other
            # grants (has_*_privilege raises on a missing object). Expected only once its key is registered.
            if not await conn.fetchval(CONSUMER_SQL[f"exists_{kind}"], obj):
                out.append({"grantee": grantee, "object": obj, "privileges": list(privs), "missing": ["absent"],
                            "from": key})
                continue
            missing = []
            for priv in privs:
                if priv == "USAGE":
                    ok = await conn.fetchval(CONSUMER_SQL["USAGE"], grantee, obj)
                else:
                    ok = await conn.fetchval(CONSUMER_SQL[kind], grantee, obj, priv)
                if not ok:
                    missing.append(priv)
            out.append({"grantee": grantee, "object": obj, "privileges": list(privs), "missing": missing,
                        "from": key})
        return out
    v, e = await _savepoint(conn, consumer)
    facts["consumer"] = {"error": safe_err(e)} if e else {"grants": v}

    for owner in ("bk_owner", "tp_owner", CRM_OWNER):
        if not facts["roles"].get(owner, {}).get("exists"):
            facts["owner_grants"][owner] = {"error": f"role {owner} does not exist"}
            continue
        v, e = await _savepoint(conn, lambda o=owner: conn.fetchrow(OWNER_GRANTS_SQL, o))
        facts["owner_grants"][owner] = {"error": safe_err(e)} if e else dict(v)
    if facts["roles"].get(CIS_APP, {}).get("exists"):
        v, e = await _savepoint(conn, lambda: conn.fetchrow(REGISTRY_WRITES_SQL, CIS_APP))
        facts["registry_writes"][CIS_APP] = {"error": safe_err(e)} if e else dict(v)
    else:
        facts["registry_writes"][CIS_APP] = {"error": f"role {CIS_APP} does not exist"}

    v, e = await _savepoint(conn, lambda: conn.fetch(ENABLE_ONLY_SQL, list(CIS_SCHEMAS), CIS_APP))
    facts["rls_enable_only"] = {"error": safe_err(e)} if e else {"tables": [dict(r) for r in v]}

    v, e = await _savepoint(conn, lambda: conn.fetch(RLS_TABLES_SQL, list(CIS_SCHEMAS), list(TENANT_SCOPE_COLUMNS)))
    rls_tables = [] if e else [dict(r) for r in v]
    if e:
        facts["tenant_matrix"]["error"] = "RLS table list: " + safe_err(e)
    v, e = await _savepoint(conn, lambda: conn.fetch(POOL_POLICIES_SQL, list(CIS_SCHEMAS), TENANT_POOL))
    facts["_allowed_constants"] = {} if e else allowed_tenant_constants([dict(r) for r in v])
    facts["_rls_tables"] = rls_tables
    v, e = await _savepoint(conn, lambda: conn.fetch(RLS_TABLES_SQL, list(TP_SCHEMAS), list(TENANT_SCOPE_COLUMNS)))
    if e:
        facts["tp_matrix"]["error"] = "RLS table list: " + safe_err(e)
    facts["_tp_rls_tables"] = [] if e else [dict(r) for r in v]
    v, e = await _savepoint(conn, lambda: conn.fetch(TENANTS_SQL))
    tenants = [] if e else [r["tenant_id"] for r in v]
    if e:
        facts["tenant_matrix"]["error"] = "tenant list: " + safe_err(e)

    v, e = await _savepoint(conn, lambda: conn.fetch(SESSIONS_SQL, MASTER_ROLE, APP_NAME))
    facts["sessions"]["master"] = {"error": safe_err(e)} if e else {"sessions": [dict(r) for r in v]}

    async def dm():
        limit = await conn.fetchval(CONNLIMIT_SQL, "db_migrator")
        if limit is None:
            return {"error": "role db_migrator does not exist"}
        n = await conn.fetchval("SELECT count(*)::int FROM pg_catalog.pg_stat_activity "
                                "WHERE usename = 'db_migrator' AND backend_type = 'client backend'")
        return {"n": n, "limit": limit}
    v, e = await _savepoint(conn, dm)
    facts["sessions"]["db_migrator"] = {"error": safe_err(e)} if e else v
    return tenants


async def ttv_count(conn):
    v, e = await _savepoint(conn, lambda: conn.fetchval(f"SELECT count(*)::bigint FROM {TTV}"))
    if e:
        raise e
    return v


async def parity_counts(conn, facts: dict) -> None:
    """cis_app's own count(*) of each RLS parity table, without a GUC and under a forged tenant."""
    forged = str(uuid.uuid4())
    out = facts["force_parity"].setdefault("cis_app", {})
    for t in RLS_PARITY_TABLES:
        async def count(t=t, guc=""):
            await conn.execute("SELECT pg_catalog.set_config('app.tenant_id', $1, true)", guc)
            return await conn.fetchval(f"SELECT count(*)::bigint FROM {t}")
        plain, e1 = await _savepoint(conn, count)
        forged_n, e2 = await _savepoint(conn, lambda t=t: count(t, forged))
        e = e1 or e2
        out[t] = {"error": safe_err(e)} if e else {"plain": plain, "forged": forged_n}


async def probe_login(role: str, sid: str, cfg: dict, secrets: Secrets, facts: dict, tenants: list) -> None:
    """Everything that must be evidence of isolation: through `role`'s own login only."""
    out = facts["logins"].setdefault(role, {"secret": secret_name(sid)})
    try:
        dsn = normalize_dsn(secrets.get(sid))
    except Exception as e:  # noqa: BLE001
        out["error"] = f"secret {secret_name(sid)}: {safe_err(e)}"
        return
    if not dsn:
        out["error"] = f"secret {secret_name(sid)} holds no usable DSN (empty or placeholder)"
        return
    out["secret_user"] = dsn_user(dsn)
    try:
        conn = await connect(dsn, cfg)
    except Exception as e:  # noqa: BLE001
        out["error"] = f"login failed: {safe_err(e)}"
        return
    tr = conn.transaction(readonly=True)
    try:
        await tr.start()
        out["current_user"] = await conn.fetchval("SELECT current_user::text")
        out["cross"] = {}
        for r, target, _when in CROSS_APP:
            if r != role:
                continue
            _v, e = await _savepoint(conn, lambda t=target: conn.fetchval(f"SELECT 1 FROM {t} LIMIT 1"))
            out["cross"][target] = {"readable": e is None,
                                    "sqlstate": getattr(e, "sqlstate", None) if e else None,
                                    **({"error": safe_err(e)} if e else {})}
        if role == TENANT_POOL:
            await tenant_matrix(conn, facts, tenants)
        if role == CIS_APP:
            await parity_counts(conn, facts)
        if role == TP_RUNTIME:
            await tp_tenant_matrix(conn, facts, tenants)
        if role == CIS_RUNTIME:
            try:
                facts["ttv"]["runtime"] = await ttv_count(conn)
            except Exception as e:  # noqa: BLE001
                facts["ttv"]["error"] = "CIS runtime count: " + safe_err(e)
    finally:
        try:
            await tr.rollback()
        finally:
            await conn.close()


async def tenant_matrix(conn, facts: dict, tenants: list) -> None:
    """aa817 matrix through the tenant pool's own login: visible and cross-tenant rows per RLS table
    under GUC unset / '' / forged uuid / every tenant of shared.tenants. Cross-tenant = a row whose tenant
    column (tenant_id, else owner_scope) is neither the GUC tenant nor a constant a policy shares with every
    tenant (the AA master catalog, the platform atoms); NULL tenant_id rows (platform facts) are not tenant
    rows; a PARENT_SCOPED row is judged by its parent (matrix_count_sql)."""
    tm = facts["tenant_matrix"]
    if tm.get("error"):
        return
    tm["modes"], tm["tables"] = await _matrix(conn, facts.get("_rls_tables", []), facts.get("_allowed_constants", {}),
                                              tenants)


async def tp_tenant_matrix(conn, facts: dict, tenants: list) -> None:
    """AA-1038 (tp-028): the same matrix through the TripPlanner runtime role's own login, over every RLS table of
    schema tripplanner (no shared constants: no TripPlanner row is shared between tenants), then that login's count of
    each forced tenant table under the system scope (the jobs Lambda's path), compared with the catalog login's
    reference count in build_cells."""
    tm = facts["tp_matrix"]
    if not tm.get("error"):
        tm["modes"], tm["tables"] = await _matrix(conn, facts.get("_tp_rls_tables", []), {}, tenants)
    out = facts["tp_system"].setdefault(TP_RUNTIME, {})
    for t in TP_TENANT_TABLES:
        async def count(t=t):
            await conn.execute(TP_SCOPE_SQL)
            return await conn.fetchval(f"SELECT count(*)::bigint FROM {t}")
        v, e = await _savepoint(conn, count)
        out[t] = {"error": safe_err(e)} if e else {"system": v}


async def _matrix(conn, tables: list, allowed: dict, tenants: list) -> tuple:
    """(modes, {table fq: {mode: {visible, cross} | {error}}}) of `tables` (RLS_TABLES_SQL rows) on `conn`."""
    labels = tenant_labels(tenants)
    forged = str(uuid.uuid4())
    modes = [("unset", None, None), ("empty", "", None), ("forged", forged, forged)] + \
            [(f"tenant:{labels[t]}", t, t) for t in tenants]
    out = {}
    for t in tables:
        row_out = {}
        for mode, guc, me in modes:
            async def count(t=t, guc=guc, me=me):
                if guc is not None:
                    await conn.execute("SELECT pg_catalog.set_config('app.tenant_id', $1, true)", guc)
                sql = matrix_count_sql(t)
                if sql:
                    r = await conn.fetchrow(sql, me, allowed.get(t["fq"], []))
                    return {"visible": r["visible"], "cross": r["cross"]}
                n = await conn.fetchval(f"SELECT count(*)::bigint FROM {t['q']}")
                # No tenant scope: under a GUC that names no real tenant every visible row is foreign; under a real
                # tenant the rows cannot be judged (build_cells reports them, UNJUDGED).
                return {"visible": n, "cross": n if mode in ("unset", "empty", "forged") else None}
            v, e = await _savepoint(conn, count)
            row_out[mode] = {"error": safe_err(e)} if e else v
        out[t["fq"]] = row_out
    return [m[0] for m in modes], out


async def collect(cfg: dict, facts: dict) -> int:
    secrets = Secrets(cfg)
    rt_value_from = cfg.get("cis_runtime_secret") or ""
    facts["cis_runtime"] = {"value_from": rt_value_from, "secret": secret_name(rt_value_from),
                            "task_definition": cfg.get("api_task_definition")}
    rt_dsn = None
    if rt_value_from:
        try:
            rt_dsn = normalize_dsn(secrets.get(rt_value_from))
            facts["cis_runtime"]["user"] = dsn_user(rt_dsn)
        except Exception as e:  # noqa: BLE001
            facts["cis_runtime"]["error"] = safe_err(e)
    else:
        facts["cis_runtime"]["error"] = "no cis_runtime_secret in the probe config"

    catalog_dsn = (secrets.local or {}).get("catalog") if secrets.local is not None else os.environ.get("DATABASE_URL")
    if not catalog_dsn:
        raise RuntimeError("no catalog DSN (the task's database secret)")
    conn = await connect(catalog_dsn, cfg)
    try:
        async def reference():
            # The CIS runtime count runs on another connection a moment later: a reference count before
            # and after it (each in its own short read-only transaction) brackets a concurrent insert.
            tr = conn.transaction(readonly=True)
            await tr.start()
            try:
                facts["ttv"].setdefault("reference", []).append(await ttv_count(conn))
            except Exception as e:  # noqa: BLE001
                facts["ttv"]["error"] = "reference count: " + safe_err(e)
            try:
                refs = facts["force_parity"].setdefault("reference", {})
                for t in RLS_PARITY_TABLES:
                    v, e = await _savepoint(conn, lambda t=t: conn.fetchval(f"SELECT count(*)::bigint FROM {t}"))
                    if e:
                        raise e
                    refs.setdefault(t, []).append(v)
            except Exception as e:  # noqa: BLE001
                facts["force_parity"]["error"] = "reference count: " + safe_err(e)
            try:
                refs = facts["tp_system"].setdefault("reference", {})
                for t in TP_TENANT_TABLES:
                    v, e = await _savepoint(conn, lambda t=t: conn.fetchval(f"SELECT count(*)::bigint FROM {t}"))
                    if e:
                        raise e
                    refs.setdefault(t, []).append(v)
            except Exception as e:  # noqa: BLE001
                facts["tp_system"]["error"] = "reference count: " + safe_err(e)
            finally:
                await tr.rollback()

        tr = conn.transaction(readonly=True)
        await tr.start()
        try:
            tenants = await collect_catalog(conn, cfg, facts, facts["cis_runtime"].get("user"))
        finally:
            await tr.rollback()
        await reference()
        for role, sid in sorted(RUNTIME_SECRETS.items()):
            await probe_login(role, sid, cfg, secrets, facts, tenants)
        if rt_value_from:
            await probe_login(CIS_RUNTIME, rt_value_from, cfg, secrets, facts, tenants)
        else:
            facts["logins"][CIS_RUNTIME] = {"error": facts["cis_runtime"]["error"]}
        await reference()
    finally:
        await conn.close()
    if "runtime" not in facts["ttv"] and not facts["ttv"].get("error"):
        facts["ttv"]["error"] = "CIS runtime count not taken (login failed)"
    return 0


def empty_facts() -> dict:
    return {"catalog": {"login": None, "registered": [], "anchor_owner": {}}, "roles": {}, "ownership": {},
            "owner_grants": {}, "runtime_grants": {}, "owner_only": {}, "default_acl": {}, "consumer": {},
            "registry_writes": {}, "rls_enable_only": {}, "tenant_matrix": {}, "ttv": {}, "force_parity": {},
            "tp_matrix": {}, "tp_system": {},
            "sessions": {}, "logins": {}, "cis_runtime": {}, "crm_readers": {}}


def parse_config(argv: list) -> dict:
    for a in reversed(argv[1:]):
        if a.startswith("{"):
            return json.loads(a)
    return {}


async def main(argv=None) -> int:
    argv = sys.argv if argv is None else argv
    cfg = parse_config(argv)
    facts = empty_facts()
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat()
    try:
        await collect(cfg, facts)
        keys = state_keys(facts)
    except Exception as e:  # noqa: BLE001 — the probe could not run at all
        emit("header", {"probe": PROBE, "format": FORMAT, "generated_at": now, "notes": NOTES})
        emit("fatal", {"error": safe_err(e)})
        emit("summary", {"exit": 2, "cells": 0, "fatal": True})
        return 2
    cells = build_cells(facts, keys)
    emit("header", {"probe": PROBE, "format": FORMAT, "generated_at": now, "notes": NOTES,
                    "catalog_login": facts["catalog"]["login"],
                    "server_version": facts["catalog"].get("server_version"),
                    "registered": facts["catalog"]["registered"],
                    "anchor_owner": facts["catalog"].get("anchor_owner", {}),
                    "cis_runtime": {k: facts["cis_runtime"].get(k) for k in ("secret", "user", "task_definition")},
                    "state_keys": {KEY_TEXT[k]: v for k, v in keys.items()}})
    for c in cells:
        emit("cell", c.as_json(keys))
    for fq, modes in sorted(facts["tenant_matrix"].get("tables", {}).items()):
        emit("matrix", {"table": fq, "role": TENANT_POOL, "modes": modes})
    for fq, modes in sorted(facts["tp_matrix"].get("tables", {}).items()):
        emit("matrix", {"table": fq, "role": TP_RUNTIME, "modes": modes})
    summary = summarize(cells, keys)
    emit("summary", summary)
    return summary["exit"]


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
