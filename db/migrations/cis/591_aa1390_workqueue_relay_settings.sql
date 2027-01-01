-- Migration 591: AA-1390 (S330; root ADR 0025 decision 6.7) — the switch and the limits of the CIS relay, GET
-- /admin/today/peers: the CIS Today page asking Booking (and later the CRM) for the open-item counts of the signed-in
-- person. Five keys beside the serve side's three of CIS 534: cis.platform.workqueue.relay_*.
--
-- Why. ADR 0025 6.7: the relay's switch and limits are administrator-edited settings, never constants. Turning it OFF is
-- one administrator action that applies at once (approval "single"), so the edge is cut without a deploy; every change
-- leaves its audit row. Same keys, bounds and values as the Booking relay (bk-113), so both directions behave alike.
--
-- What:
--   1. Five rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area platform, scope platform, single approval, no
--      evidence, no env override, enforced, cache 30 s, each with its plain label and EN + VI operator guide (CIS 416):
--        cis.platform.workqueue.relay_enabled        bool  true
--        cis.platform.workqueue.relay_fresh_s        int   60    (10-300 seconds a count is served without asking again)
--        cis.platform.workqueue.relay_stale_max_s    int   900   (0-900 seconds an older count may show on a failure)
--        cis.platform.workqueue.relay_timeout_ms     int   2000  (500-3000 milliseconds, one total limit per app)
--        cis.platform.workqueue.relay_max_parallel   int   8     (1-32 calls to one app at once, per ECS task)
--   2. A post-check, and register 591.
--
-- Behaviour on apply. None for running code: the reader shipped with this file (api/services/workqueue_relay_settings.py)
-- has no caller yet, and answers "off" while the keys are missing. The settings page lists the keys; until the relay
-- code PR is live a change of them has no effect.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- MIG-4: a settings seed ships with the code that reads it (Settings Lint), so this PR holds the file and its reader; it
-- is applied on Dev (Infra Migration Apply, every job table idle, root ADR 0017a) before the relay PR merges. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Number. 591. If it changes at ship: git grep '591_' and "'591'".
--
-- Locks. One INSERT ... ON CONFLICT of five rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 591: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 591: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.platform.workqueue.relay_enabled", "app": "cis", "area": "platform", "label": "Cross-app counts: CIS Today asks the other apps", "description": "On: the CIS Today page asks Booking how many items wait for the signed-in person there, with that person's own sign-in, and shows them with a link (counts only: no names, money, ids or text). Off: CIS asks no other app and Today shows CIS work only. One administrator action turns it off, with no second approver; every change is in the audit log. Outside the Dev environment CIS asks nobody whatever this says until the audience-bound token of the cross-app counts is live (a code change). Another API task sees a change within its 30-second cache. Whether CIS answers the other apps is its own setting. Read by api/services/workqueue_peers.py on every load of Today.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "high", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the CIS Today page asks Booking how many items wait for the signed-in person there. Only counts come back.", "raise": "On: a person who also works in Booking sees, on their CIS Today, how many Booking items wait for them (for example supplier bills to approve), each with a link to the list in Booking.", "lower": "Off: CIS sends nothing to the other apps and Today shows CIS work only, with no line about Booking. Nothing else changes.", "when": "Keep it on in Dev. Turn it off at once if the Booking numbers look wrong or while a security question about the sign-in being sent to Booking is open.", "example": "With the default on, a person with Booking access sees \"Booking: Supplier bills to approve\" with its number on the CIS Today. Switched off, that line is gone."}, "vi": {"what": "Trang Today của CIS có hỏi Booking bao nhiêu việc đang chờ người đang đăng nhập hay không. Chỉ nhận về con số.", "raise": "Bật: người cũng làm việc trong Booking thấy trên Today của CIS số việc Booking đang chờ họ (ví dụ hóa đơn nhà cung cấp cần duyệt), mỗi dòng có link tới danh sách bên Booking.", "lower": "Tắt: CIS không gửi gì tới các app khác và Today chỉ hiện việc của CIS, không có dòng nào về Booking. Phần còn lại không đổi.", "when": "Giữ bật trên Dev. Tắt ngay nếu số của Booking có vẻ sai hoặc khi còn một câu hỏi bảo mật chưa xong về việc gửi đăng nhập sang Booking.", "example": "Với mặc định bật, người có quyền Booking thấy dòng \"Booking: HĐ nhà cung cấp cần duyệt\" kèm con số trên Today của CIS. Khi tắt, dòng đó biến mất."}}},
{"key": "cis.platform.workqueue.relay_fresh_s", "app": "cis", "area": "platform", "label": "Cross-app counts: seconds a relayed count is reused", "description": "How many seconds the CIS Today page reuses the counts another app gave for a person before it asks again, 10 to 300. The counts are kept in memory per API task, per person, never in the database. A decision made in Booking can show in the CIS count this much later; the linked list is always right. Read by api/services/workqueue_peers.py on every load of Today.", "value_type": "int", "unit": "seconds", "min_value": 10, "max_value": 300, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How long the numbers from Booking are reused on the CIS Today page before CIS asks Booking again.", "raise": "Booking is asked less often; a number can lag longer behind a decision just made in Booking.", "lower": "The numbers follow Booking more closely; Booking answers more requests, and a person who refreshes often can meet its limit.", "when": "Lower it if people say the number is behind after they finish work in Booking; raise it if Booking is busy.", "example": "With the default of 60, a bill approved in Booking leaves the CIS number at the latest one minute later, on the next load or refresh."}, "vi": {"what": "Các con số từ Booking được dùng lại trên Today của CIS bao lâu trước khi CIS hỏi Booking lần nữa.", "raise": "Booking bị hỏi ít hơn; con số có thể trễ lâu hơn sau một quyết định vừa làm bên Booking.", "lower": "Con số bám sát Booking hơn; Booking phải trả lời nhiều hơn, và người hay bấm làm mới có thể chạm giới hạn của Booking.", "when": "Hạ khi mọi người nói con số còn cũ sau khi họ làm xong việc bên Booking; nâng khi Booking đang tải cao.", "example": "Với mặc định 60, một hóa đơn duyệt xong bên Booking rời khỏi con số trên CIS chậm nhất một phút sau, ở lần mở hoặc làm mới kế tiếp."}}},
{"key": "cis.platform.workqueue.relay_stale_max_s", "app": "cis", "area": "platform", "label": "Cross-app counts: oldest count shown when an app does not answer", "description": "When another app does not answer, the CIS Today page may still show its last counts while they are at most this many seconds old, 0 to 900, always with the time they were taken. Older than that, or with 0, the page says the app did not answer and shows no number (never a zero). Read by api/services/workqueue_peers.py on every load of Today.", "value_type": "int", "unit": "seconds", "min_value": 0, "max_value": 900, "allowed_values": null, "default_value": 900, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How old the last numbers from Booking may be and still show on the CIS Today page while Booking does not answer.", "raise": "A short Booking outage is less visible; people may act on an older number, which always carries its time.", "lower": "The page says sooner that Booking did not answer; with 0 it never shows an old number.", "when": "Lower it if an old number misled someone; keep the default otherwise.", "example": "With the default of 900, numbers taken at 09:00 stay until 09:15 marked \"last checked 09:00\" while Booking is down; after that the page says Booking did not answer."}, "vi": {"what": "Khi Booking không trả lời, các con số lần cuối được phép cũ tới bao nhiêu giây mà vẫn hiện trên Today của CIS.", "raise": "Booking gián đoạn ngắn ít bị thấy hơn; mọi người có thể nhìn một con số cũ hơn, luôn kèm giờ đã đếm.", "lower": "Trang báo sớm hơn là Booking không trả lời; với 0 thì không bao giờ hiện số cũ.", "when": "Hạ khi một con số cũ làm ai đó hiểu sai; ngoài ra giữ mặc định.", "example": "Với mặc định 900, số đếm lúc 09:00 còn hiện tới 09:15 kèm giờ kiểm tra 09:00 khi Booking ngừng; sau đó trang báo Booking không trả lời."}}},
{"key": "cis.platform.workqueue.relay_timeout_ms", "app": "cis", "area": "platform", "label": "Cross-app counts: how long CIS waits for another app", "description": "The longest time in milliseconds the CIS Today page waits for one other app's counts, 500 to 3000, the wait for a free slot included. After it the page shows the last counts with their time, or says the app did not answer. The CIS rows never wait for it. Read by api/services/workqueue_peers.py on every load of Today.", "value_type": "int", "unit": "milliseconds", "min_value": 500, "max_value": 3000, "allowed_values": null, "default_value": 2000, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How long the CIS Today page waits for the numbers from Booking before it goes on without them.", "raise": "A slow Booking answer still arrives; the Booking line of the page takes longer to settle when Booking is down.", "lower": "The page settles sooner; a normal but slow answer is cut more often and shows as not answered.", "when": "Raise it if the page often says Booking did not answer while Booking works; lower it if the page feels slow.", "example": "With the default of 2000, CIS waits two seconds at most; the CIS work on the page is already there."}, "vi": {"what": "Today của CIS chờ các con số từ Booking bao lâu trước khi bỏ qua.", "raise": "Câu trả lời chậm của Booking vẫn kịp tới; phần Booking trên trang lâu ổn định hơn khi Booking ngừng.", "lower": "Trang ổn định nhanh hơn; câu trả lời bình thường nhưng chậm bị cắt nhiều hơn và hiện là không trả lời.", "when": "Nâng khi trang hay báo Booking không trả lời dù Booking vẫn chạy; hạ khi trang có vẻ chậm.", "example": "Với mặc định 2000, CIS chờ nhiều nhất hai giây; việc của CIS trên trang đã hiện sẵn từ trước."}}},
{"key": "cis.platform.workqueue.relay_max_parallel", "app": "cis", "area": "platform", "label": "Cross-app counts: requests to one app at the same time", "description": "How many count requests one CIS API task may have open to one other app at the same moment, 1 to 32. A request over the limit waits for a free slot inside its own waiting time. Requests of one person that arrive together share one call. Read by api/services/workqueue_peers.py on every load of Today.", "value_type": "int", "unit": "requests", "min_value": 1, "max_value": 32, "allowed_values": null, "default_value": 8, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "How many people's numbers CIS may ask Booking for at the same moment, per API task.", "raise": "More people can open Today at once without waiting; Booking gets a larger burst.", "lower": "Booking is protected from a burst; when many people open Today together some see that Booking did not answer.", "when": "Raise it when the team grows and the page says Booking did not answer at busy moments; lower it if Booking slows down then.", "example": "With the default of 8, the ninth person who opens Today in the same instant waits until one of the first eight is answered."}, "vi": {"what": "CIS được hỏi Booking số việc của bao nhiêu người cùng lúc, tính cho mỗi task API.", "raise": "Nhiều người mở Today cùng lúc hơn mà không phải chờ; Booking nhận một đợt yêu cầu lớn hơn.", "lower": "Booking được bảo vệ khỏi đợt dồn; khi nhiều người mở Today cùng lúc, vài người thấy Booking không trả lời.", "when": "Nâng khi đội lớn lên và trang báo Booking không trả lời vào giờ cao điểm; hạ khi Booking chậm đi lúc đó.", "example": "Với mặc định 8, người thứ chín mở Today cùng một khoảnh khắc phải chờ tới khi một trong tám người đầu được trả lời."}}}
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
         WHERE key IN ('cis.platform.workqueue.relay_enabled',
                       'cis.platform.workqueue.relay_fresh_s',
                       'cis.platform.workqueue.relay_stale_max_s',
                       'cis.platform.workqueue.relay_timeout_ms',
                       'cis.platform.workqueue.relay_max_parallel')
           AND app = 'cis' AND area = 'platform' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 5 THEN
        RAISE EXCEPTION 'migration 591: the cis.platform.workqueue.relay_* settings are not the settings of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('591', now(), 'AA-1390: cross-app counts relay switch and limits (cis.platform.workqueue.relay_*)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
