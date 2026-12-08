-- Migration 534: AA-1389 (S308; root ADR 0025 decision 6.7, threat T17) — the switch and the limits of the CIS serve
-- route of the cross-app open-item counts, GET /workqueue/v1/counts: cis.platform.workqueue.*.
--
-- Why. The route answers the Booking and CRM Today relays with CIS counts (contract workqueue.counts.v1). ADR 0025 6.7:
-- its switch and its limits are administrator-edited settings, never constants; turning it OFF is one administrator
-- action that takes effect at once (no second approver, no effective date: approval "single"), so the tech lead cuts
-- the edge without a deploy; turning it ON is administrator only (settings.write is the admin role's alone) and every
-- change leaves its acp_shared.audit_log row (settings.value_proposed / _approved: who, when, before, after). The code
-- (api/services/workqueue_counts.py Limits) clamps the values whatever is stored (1-120 and 10-3000) and reads the
-- switch as off outside dev / test / local until root ADR 0025 Phase B is live (PHASE_B_LIVE), so a setting can never
-- open the route in another environment before the audience-bound token exists.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area platform, scope platform, single
--      approval, no evidence, no env override, enforced (read on every request of the route), cache 30 s:
--        cis.platform.workqueue.serve_enabled               bool  true  (on: Dev runs all six edges, ADR Note S308)
--        cis.platform.workqueue.serve_per_minute            int   30    (1-120, per person and minute, per ECS task)
--        cis.platform.workqueue.serve_per_client_per_minute int   300   (10-3000, per peer client and minute, per task)
--      Plain label and EN + VI operator guide on each seed row (CIS 416 rule).
--   2. A post-check, and register 534.
--
-- Behaviour on apply. None for running code before the AA-1389 code PR: nothing on main reads these keys. After it, the
-- seeded defaults equal the values the route used (on in Dev, 30, 300).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Shipped with its reader in the AA-1389 code PR (the reader serves the compiled defaults, the same values, until the
-- rows exist). DM-6.1: no personal data. DM-7.1: no new table.
--
-- Number. 534 (531 at lane time, S308 wave 2; renumbered behind 531 Today, 532 staff preset and 533 review queue
-- assignment). If the owner main max + 1 differs at merge, renumber: git grep '534_' and "'534'" (this file,
-- compiled_defaults.json's _generated line, docs/implementation-notes/AA-1389.md,
-- tests/unit/test_aa1389_workqueue_counts.py).
--
-- Locks. One INSERT ... ON CONFLICT of three rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 534: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 534: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.platform.workqueue.serve_enabled", "app": "cis", "area": "platform", "label": "Cross-app counts: CIS answers the Booking and CRM Today", "description": "On: GET /workqueue/v1/counts answers the Today pages of Booking and the CRM with how many items wait for the person in CIS (counts only: no names, money, ids or text), for the Booking and CRM staff sign-in only. Off: the route answers 503 workqueue_disabled at once and the other apps show the CIS chip as unavailable. One administrator action turns it off, with no second approver; turning it on is for administrators only and is recorded in the audit log. Outside the Dev environment the route stays off whatever this says until the audience-bound token of the cross-app counts is live (a code change). Another API task sees a change within its 30-second cache. Read by api/services/workqueue_counts.py on every request.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "high", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether CIS tells the Booking and CRM Today pages how many items wait for a person in CIS. It shares counts only, never names, money, ids or text, and only with the Booking and CRM staff sign-in.", "raise": "On: a person who also works in CIS sees, on their Booking or CRM Today, how many CIS items wait for them (for example reviews to approve), each counted exactly as on their CIS My work.", "lower": "Off: CIS refuses every count request at once and the Booking and CRM Today show the CIS chip as unavailable, never as zero. Nothing else in CIS changes.", "when": "Keep it on in Dev. Turn it off at once if the counts look wrong, if the route is abused (many refusals in the logs) or while a security question about it is open.", "example": "With the default on, the business owner's Booking Today shows \"CIS: 3 reviews waiting\". Switched off, the same page says \"CIS did not answer\" until it is on again."}, "vi": {"what": "CIS có báo cho trang Today của Booking và CRM biết bao nhiêu việc đang chờ một người trong CIS hay không. Chỉ chia sẻ con số, không bao giờ tên, tiền, mã hay nội dung, và chỉ cho đăng nhập staff của Booking và CRM.", "raise": "Bật: người cũng làm việc trong CIS thấy trên Today của Booking hoặc CRM số việc CIS đang chờ họ (ví dụ bài cần duyệt), đếm đúng như trang My work của họ trong CIS.", "lower": "Tắt: CIS từ chối ngay mọi yêu cầu đếm và Today của Booking, CRM hiện ô CIS là không có dữ liệu, không bao giờ hiện số không. Phần còn lại của CIS không đổi.", "when": "Giữ bật trên Dev. Tắt ngay nếu con số có vẻ sai, nếu route bị lạm dụng (nhiều lần từ chối trong log) hoặc khi còn một câu hỏi bảo mật về nó chưa xong.", "example": "Với mặc định bật, Today Booking của chủ doanh nghiệp hiện \"CIS: 3 bài chờ duyệt\". Khi tắt, cùng trang đó hiện \"CIS không trả lời\" cho tới khi bật lại."}}},
{"key": "cis.platform.workqueue.serve_per_minute", "app": "cis", "area": "platform", "label": "Cross-app counts: requests per person and minute", "description": "How many count requests one person (one sign-in identity) may send to GET /workqueue/v1/counts in a minute, 1 to 120; one more gets 429 with Retry-After. The window is kept in memory per API task, so with two tasks the effective limit is twice this value. A Today page asks once when it opens and on Refresh. Read by api/services/workqueue_counts.py on every request.", "value_type": "int", "unit": "requests", "min_value": 1, "max_value": 120, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The most count requests one person may send to CIS in a minute from the Booking and CRM Today pages.", "raise": "A person who refreshes their Today often is refused less often, and a runaway page or script can put a little more load on the shared database.", "lower": "Abuse by one signed-in person stops sooner; a person who refreshes many times a minute sees the CIS chip as stale or unavailable for the rest of the minute.", "when": "Raise it only if real staff meet the limit in normal work; lower it if the logs show one identity sending far more than a page would.", "example": "With the default of 30, a person may refresh their Booking Today 30 times a minute (per API task) before CIS answers 429."}, "vi": {"what": "Số yêu cầu đếm nhiều nhất một người được gửi tới CIS trong một phút từ trang Today của Booking và CRM.", "raise": "Người hay bấm làm mới Today ít bị từ chối hơn, và một trang hay script chạy lỗi có thể đẩy thêm chút tải lên database dùng chung.", "lower": "Lạm dụng của một người đã đăng nhập bị chặn sớm hơn; người bấm làm mới nhiều lần trong một phút thấy ô CIS cũ hoặc không có dữ liệu cho tới hết phút.", "when": "Chỉ nâng khi staff thật chạm giới hạn trong công việc bình thường; hạ khi log cho thấy một danh tính gửi nhiều hơn hẳn một trang.", "example": "Với mặc định 30, một người làm mới Today Booking 30 lần một phút (mỗi task API) trước khi CIS trả 429."}}},
{"key": "cis.platform.workqueue.serve_per_client_per_minute", "app": "cis", "area": "platform", "label": "Cross-app counts: requests per calling app and minute", "description": "How many count requests all people of one calling app together (the Booking staff sign-in, or the CRM staff sign-in) may send to GET /workqueue/v1/counts in a minute, 10 to 3000; one more gets 429 with Retry-After. A request refused by the per-person limit does not count here. The window is kept in memory per API task. Read by api/services/workqueue_counts.py on every request.", "value_type": "int", "unit": "requests", "min_value": 10, "max_value": 3000, "allowed_values": null, "default_value": 300, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The most count requests all staff of one calling app (Booking or the CRM) together may send to CIS in a minute.", "raise": "More staff can open their Today at the same moment without a refusal; a fault in the calling app can put more load on the shared database.", "lower": "A fault or abuse in one calling app is cut sooner; with many staff opening Today together some see the CIS chip as unavailable for the rest of the minute.", "when": "Raise it when the team grows and real Today loads meet the limit; lower it if one app floods CIS.", "example": "With the default of 300, the Booking staff together may load the CIS counts 300 times a minute (per API task)."}, "vi": {"what": "Số yêu cầu đếm nhiều nhất mà toàn bộ staff của một app gọi tới (Booking hoặc CRM) được gửi tới CIS trong một phút.", "raise": "Nhiều staff mở Today cùng lúc hơn mà không bị từ chối; một lỗi ở app gọi tới có thể đẩy thêm tải lên database dùng chung.", "lower": "Lỗi hay lạm dụng ở một app gọi tới bị cắt sớm hơn; khi nhiều staff mở Today cùng lúc, vài người thấy ô CIS không có dữ liệu cho tới hết phút.", "when": "Nâng khi đội lớn lên và lượt mở Today thật chạm giới hạn; hạ khi một app dội yêu cầu vào CIS.", "example": "Với mặc định 300, staff Booking cộng lại được tải số đếm CIS 300 lần một phút (mỗi task API)."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.platform.workqueue.serve_enabled', 'cis.platform.workqueue.serve_per_minute',
                       'cis.platform.workqueue.serve_per_client_per_minute')
           AND area = 'platform' AND approval = 'single') <> 3 THEN
        RAISE EXCEPTION 'migration 534: the cis.platform.workqueue.* settings are not the settings of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('534', now(), 'AA-1389: cross-app counts serve switch and limits (cis.platform.workqueue.*)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
