-- Migration 509: AA-1198 (S300, the Ecosystem status page leftovers) — the SEV1/2 push and the GitHub Actions cache
-- source: two more kinds on the CIS 475 status tables and five settings.
--
-- Why. AA-1141 / AA-1142 closed with four leftovers (root Linear AA-1198). Two need the database:
--   1. A SEV1 or SEV2 item only showed on /admin/overview; nobody was told unless they looked. The push
--      (api/services/ops_status/push.py, run by the job kind ops_status_sample after each 5-minute tick) records one
--      episode per item as an acp_shared.ops_event row of the new kind 'status_push' (created when the item first
--      reaches the floor, ended after cis.ops.status_push_clear_minutes without it), so a repeat tick never sends
--      twice; the row is also the timeline's "Notified" marker. The live proof needs a SYNTHETIC SEV2 item on Dev: the
--      new kind 'drill' is an ops_event the live-check script writes (title starting SYNTHETIC, a planned ended_at),
--      which the verdict lists as an item until its end.
--   2. The capacity forecast had no figure for the GitHub Actions cache (10 GB per repo). The sampler now reads the
--      GitHub REST cache usage per repo (public repos, no token, $0) every cis.ops.status_actions_cache_every_minutes
--      and writes one acp_shared.ops_sample row of the new kind 'actions_cache' per repo.
--   Every switch, floor, window and limit is a setting (tech lead S279), never a code literal.
--
-- What:
--   1. acp_shared.ops_event: ops_event_kind_chk also allows 'status_push' and 'drill'.
--      New ops_event_drill_synthetic_chk: a 'drill' row must have a title starting with SYNTHETIC (the verdict also
--      lists drills on Dev only).
--   2. acp_shared.ops_sample: ops_sample_kind_chk also allows 'actions_cache'.
--      Each kind CHECK is dropped and added again NOT VALID, then VALIDATEd (the rows already there all pass: the list
--      only grows).
--   3. Five rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area "ops", scope platform, impact low,
--      maker-checker, no evidence, no env override, enforced (shared/ops_status_thresholds.py names every key):
--        cis.ops.status_push_enabled                bool, default true
--        cis.ops.status_push_floor                  enum sev1 | sev2, default sev2 (SEV1 and SEV2 are pushed)
--        cis.ops.status_push_clear_minutes          int minutes 5-240, default 15
--        cis.ops.status_actions_cache_limit_gb      numeric GB 1-1000, default 10 (GitHub's limit per repo)
--        cis.ops.status_actions_cache_every_minutes int minutes 15-1440, default 60
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   4. Register 509.
--
-- Behaviour on apply. None for running code: the code on main writes neither new kind and reads none of the keys.
-- The code PR (the same PR, lesson S299 CIS 505: a migration that seeds settings ships with its reader) degrades
-- without this migration: the push answers "not_migrated" (its transaction refuses the kind, nothing is sent), the
-- cache read is named as a failed part of the tick and retried on its interval. No readiness raise. DM-6.1: no
-- personal data (repo names, sizes, status item ids). DM-7.1: no new table; both tables have their rows (ops_sample:
-- retention kind retention_ops_sample, CIS 504; ops_event: kept, no deletion job yet).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): CHECK changes on existing tables and config
-- rows. Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a).
--
-- Number. CIS main max is 508 on 01/12/2026; the S300 ordering ships AA-1198 first (509) and moves lane l921 to 510.
-- If the owner main max + 1 differs at merge, renumber: git grep '509' in this file, compiled_defaults.json's _generated line,
-- tests/integration/test_aa1198_migration_509.py and docs/implementation-notes/AA-1198.md.
--
-- Locks. DROP / ADD CONSTRAINT takes ACCESS EXCLUSIVE on each table and, inside this one transaction, holds it until
-- COMMIT, so the VALIDATE scan (ops_sample ~25k rows, ops_event a few thousand; the new drill CHECK scans ops_event
-- once) runs under it too: well under a second for tables this small. The 5-minute sampler's INSERTs wait that long;
-- lock_timeout 5s bounds the wait for the lock itself. One INSERT ... ON CONFLICT of five rows (the definition
-- guard trigger allows the file's role, cis_owner). Re-runnable: DROP CONSTRAINT IF EXISTS, ON CONFLICT DO NOTHING.
--
-- Rollback (a new forward migration, after the code PR is reverted): DELETE the status_push / drill / actions_cache
-- rows, drop ops_event_drill_synthetic_chk, put the two kind CHECKs back, DELETE the five keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

ALTER TABLE acp_shared.ops_event DROP CONSTRAINT IF EXISTS ops_event_kind_chk;
ALTER TABLE acp_shared.ops_event ADD CONSTRAINT ops_event_kind_chk
    CHECK (kind IN ('deploy', 'rollout_failed', 'alarm', 'service_down', 'status_push', 'drill')) NOT VALID;
ALTER TABLE acp_shared.ops_event VALIDATE CONSTRAINT ops_event_kind_chk;
ALTER TABLE acp_shared.ops_event DROP CONSTRAINT IF EXISTS ops_event_drill_synthetic_chk;
ALTER TABLE acp_shared.ops_event ADD CONSTRAINT ops_event_drill_synthetic_chk
    CHECK (kind <> 'drill' OR title LIKE 'SYNTHETIC%');

ALTER TABLE acp_shared.ops_sample DROP CONSTRAINT IF EXISTS ops_sample_kind_chk;
ALTER TABLE acp_shared.ops_sample ADD CONSTRAINT ops_sample_kind_chk
    CHECK (kind IN ('ecs_service', 'app_health', 'queue', 'database', 'alarms', 'actions_cache')) NOT VALID;
ALTER TABLE acp_shared.ops_sample VALIDATE CONSTRAINT ops_sample_kind_chk;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.ops.status_push_enabled", "app": "cis", "area": "ops", "label": "Status page: push SEV1/SEV2 items to the bell and e-mail", "description": "When on, the 5-minute status sampler (job ops_status_sample, api/services/ops_status/push.py) tells people when an item of the Ecosystem status page (/admin/overview) first reaches the severity floor cis.ops.status_push_floor: one admin bell and one e-mail on the alerts topic (the recipients of Platform > Alert recipients), at most once per item and episode, never while the item is acknowledged, snoozed or muted. Off: nothing is sent; the page is unchanged. Default on.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether a serious item on the status page also rings the admin bell and sends one e-mail, instead of waiting for someone to look.", "raise": "Turning it on: people hear about a SEV1 or SEV2 within about 5 minutes.", "lower": "Turning it off: the page still shows every item, but nobody is told.", "when": "Keep it on. Turn it off only for a planned maintenance window that would page on purpose, and turn it back on after.", "example": "With it on, a health check that starts failing at 10:02 rings the bell and e-mails the alert recipients by about 10:05, once."}, "vi": {"what": "Một mục nghiêm trọng trên trang trạng thái có rung chuông admin và gửi một e-mail hay không, thay vì chờ người mở trang.", "raise": "Bật: mọi người biết về SEV1 hoặc SEV2 trong khoảng 5 phút.", "lower": "Tắt: trang vẫn hiện mọi mục nhưng không ai được báo.", "when": "Giữ bật. Chỉ tắt trong giờ bảo trì đã lên lịch có thể gây báo động cố ý, rồi bật lại.", "example": "Khi bật, kiểm tra sức khỏe bắt đầu lỗi lúc 10:02 sẽ rung chuông và gửi e-mail cho người nhận cảnh báo khoảng 10:05, một lần."}}},
{"key": "cis.ops.status_push_floor", "app": "cis", "area": "ops", "label": "Status page: lowest severity that is pushed", "description": "The lowest severity of a status page item (/admin/overview) that the push sends (api/services/ops_status/push.py): sev2 sends SEV1 and SEV2 items, sev1 sends SEV1 items only. SEV3 items are never pushed (the daily OPS-12 digest lists them). An item that was pushed as SEV2 and becomes SEV1 is pushed once more. Default sev2.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["sev1", "sev2"], "default_value": "sev2", "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which status page items are serious enough to ring the bell and send an e-mail.", "raise": "Choosing sev2 (the wider one): SEV1 and SEV2 items are pushed; more alerts, nothing serious is missed.", "lower": "Choosing sev1: only outages are pushed; fewer alerts, a crossed critical limit waits for someone to look.", "when": "Keep sev2 while the team is small; use sev1 if SEV2 alerts become noise people ignore.", "example": "With sev2, a failed rollout (SEV2) and a failing health check (SEV1) are both pushed; a warn limit (SEV3) is not."}, "vi": {"what": "Những mục nào trên trang trạng thái đủ nghiêm trọng để rung chuông và gửi e-mail.", "raise": "Chọn sev2 (rộng hơn): đẩy cả SEV1 và SEV2; nhiều cảnh báo hơn, không bỏ sót việc nghiêm trọng.", "lower": "Chọn sev1: chỉ đẩy sự cố ngừng dịch vụ; ít cảnh báo hơn, vượt ngưỡng nghiêm trọng phải chờ người xem trang.", "when": "Giữ sev2 khi đội còn nhỏ; dùng sev1 nếu cảnh báo SEV2 thành nhiễu không ai đọc.", "example": "Với sev2, rollout lỗi (SEV2) và kiểm tra sức khỏe lỗi (SEV1) đều được đẩy; ngưỡng cảnh báo (SEV3) thì không."}}},
{"key": "cis.ops.status_push_clear_minutes", "app": "cis", "area": "ops", "label": "Status page: minutes an item must be gone before a new push", "description": "An episode of a pushed status page item (one acp_shared.ops_event row of kind status_push) ends once the item has been off the page, or below the push floor, for this many minutes (api/services/ops_status/push.py); if it comes back later it is a new episode and is pushed again. A short gap (a source that did not answer for one 5-minute tick) does not start a new episode. Default 15.", "value_type": "int", "unit": "minutes", "min_value": 5, "max_value": 240, "allowed_values": null, "default_value": 15, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long a pushed problem must stay gone before it counts as over, so that it coming back sends a new alert.", "raise": "Fewer repeat alerts for a problem that flaps; a real second outage soon after may not alert.", "lower": "A problem that comes back is reported sooner; a flapping one may alert several times.", "when": "Keep 15 (three sampler ticks). Raise it if one flapping check sends several e-mails an hour.", "example": "With 15, a health check that fails at 10:00, recovers at 10:10 and fails again at 10:20 sends two alerts; failing again at 10:20 after recovering at 10:15 sends one."}, "vi": {"what": "Một sự cố đã được báo phải biến mất bao lâu mới tính là kết thúc, để khi quay lại thì gửi cảnh báo mới.", "raise": "Ít cảnh báo lặp cho sự cố chập chờn; sự cố thật lần hai ngay sau có thể không được báo.", "lower": "Sự cố quay lại được báo sớm hơn; sự cố chập chờn có thể báo nhiều lần.", "when": "Giữ 15 (ba lượt lấy mẫu). Tăng nếu một kiểm tra chập chờn gửi nhiều e-mail mỗi giờ.", "example": "Với 15, kiểm tra lỗi lúc 10:00, hồi lúc 10:10, lỗi lại lúc 10:20 gửi hai cảnh báo; nếu hồi lúc 10:15 rồi lỗi lại 10:20 thì chỉ một."}}},
{"key": "cis.ops.status_actions_cache_limit_gb", "app": "cis", "area": "ops", "label": "Status page: GitHub Actions cache limit per repo (GB)", "description": "The capacity forecast of the Ecosystem status page (/admin/overview, api/services/ops_status/forecast.py) measures each repo's GitHub Actions cache usage against this size. GitHub keeps up to 10 GB of caches per repository on the plan in use and evicts the least recently used caches above it, so CI restores less and downloads more. A repo at or over it is critical (a SEV3 item); the days-left limits are cis.ops.status_forecast_warn_days / _crit_days. Default 10.", "value_type": "numeric", "unit": "GB", "min_value": 1, "max_value": 1000, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The GitHub Actions cache size each repo may use before GitHub starts deleting the oldest caches.", "raise": "Only if the GitHub plan gives more cache space; otherwise the page would say all is well while GitHub already deletes caches.", "lower": "The page warns earlier, before the cache is full.", "when": "Keep 10, GitHub's limit on the current plan; change it only when the plan's limit changes.", "example": "With 10, a repo at 9.2 GB growing 0.2 GB a day shows 4 days left and turns red at 7 days or fewer."}, "vi": {"what": "Dung lượng cache GitHub Actions mỗi repo được dùng trước khi GitHub bắt đầu xoá cache cũ nhất.", "raise": "Chỉ khi gói GitHub cho nhiều chỗ cache hơn; nếu không, trang báo ổn trong khi GitHub đã xoá cache.", "lower": "Trang cảnh báo sớm hơn, trước khi cache đầy.", "when": "Giữ 10, giới hạn của GitHub với gói hiện tại; chỉ đổi khi giới hạn của gói đổi.", "example": "Với 10, repo đang 9,2 GB tăng 0,2 GB mỗi ngày hiện còn 4 ngày và chuyển đỏ khi còn 7 ngày trở xuống."}}},
{"key": "cis.ops.status_actions_cache_every_minutes", "app": "cis", "area": "ops", "label": "Status page: how often the GitHub Actions cache is read (minutes)", "description": "The 5-minute status sampler (api/services/ops_status/sampler.py) reads the GitHub Actions cache usage of the seven repos of the org (GitHub REST API, public repos, no token, $0) at most once per this many minutes and stores one acp_shared.ops_sample row per repo. Each read is 7 calls against GitHub's 60 unauthenticated calls an hour per address. The forecast row is stale after cis.ops.status_stale_factor x this. Default 60.", "value_type": "int", "unit": "minutes", "min_value": 15, "max_value": 1440, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How often the status page asks GitHub how much Actions cache each repo uses.", "raise": "Fewer calls to GitHub; the cache figure on the page is older.", "lower": "A fresher figure; more calls against GitHub's hourly limit for calls without a token.", "when": "Keep 60: cache usage changes over days. Do not go under 15 (GitHub's limit is shared with every other call from the same address).", "example": "With 60, the forecast row says \"as of 10:00\" until the 11:00 read; it turns grey \"stale\" after 3 hours with the default stale factor 3."}, "vi": {"what": "Trang trạng thái hỏi GitHub dung lượng cache Actions của từng repo bao lâu một lần.", "raise": "Ít lần gọi GitHub hơn; con số trên trang cũ hơn.", "lower": "Con số mới hơn; nhiều lần gọi hơn trong giới hạn mỗi giờ của GitHub cho lời gọi không token.", "when": "Giữ 60: dung lượng cache đổi theo ngày. Không đặt dưới 15 (giới hạn của GitHub dùng chung với mọi lời gọi khác từ cùng địa chỉ).", "example": "Với 60, dòng dự báo ghi \"lúc 10:00\" tới lượt đọc 11:00; chuyển xám \"cũ\" sau 3 giờ với hệ số cũ mặc định 3."}}}

]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('509', now(), 'AA-1198: status page SEV1/2 push and GitHub Actions cache source (ops kinds, cis.ops.status_push_*, _actions_cache_*)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
