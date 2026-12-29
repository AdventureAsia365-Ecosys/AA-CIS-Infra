-- Migration 581: AA-1486 (S327): the four limits of an agency's planner logo and introduction as settings (CIS 407;
-- tech lead S279: a limit is a setting on Platform › Settings, never a code literal), and one object key per agency.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area tenant, scope platform, single approval, enforced:
--        cis.tenant.planner_logo_max_kb        int 64-700,    default 512   largest file an owner uploads
--        cis.tenant.planner_logo_max_side_px   int 500-4000,  default 2000  largest side accepted before the decode
--        cis.tenant.planner_logo_render_px     int 96-960,    default 480   largest side of the stored WebP
--        cis.tenant.planner_intro_max_chars    int 50-600,    default 300   longest introduction
--      The upper bounds of the last two are the CHECKs of CIS 580. Each row carries its label and EN + VI guide (CIS 416).
--   2. A partial unique index on shared.tenant_tripplanner_site (logo_key): two agencies can never share an object, so an
--      upload or a removal of one never touches the other's logo. The writer makes a random uuid per agency.
--   3. A post-check, and register 581.
--
-- Behaviour on apply. None: the code of this PR serves the same values from the compiled defaults, and no row has a logo
-- key before that code runs. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table, an
-- index on an existing table and a DO post-check. A settings seed ships with the code that reads it (the CIS 571 / 573 /
-- 579 precedent), so no readiness raise. Applied on Dev by Infra Migration Apply when every job table is idle (ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. A plain CREATE INDEX on a table of one row per agency, one INSERT ... ON CONFLICT of four rows. lock_timeout 5s.
-- Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): drop the index; remove the four keys' value rows,
-- then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'tenant_tripplanner_site'
                      AND column_name = 'logo_key') THEN
        RAISE EXCEPTION 'migration 581: shared.tenant_tripplanner_site.logo_key missing (apply 580 first)';
    END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS tenant_tripplanner_site_logo_key_uq
    ON shared.tenant_tripplanner_site (logo_key) WHERE logo_key IS NOT NULL;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.tenant.planner_logo_max_kb", "app": "cis", "area": "tenant", "label": "Agency logo: largest file", "description": "The largest logo file an agency owner may upload for the start page of its trip planner, in KB. A larger file is refused before it is read; the logo already shown stays. The file is sent as text, which makes it a third larger, and the agency app takes at most 1 MB, so 700 is the most that fits. Read by services/tenant_account/planner_logo.py.", "value_type": "int", "unit": "KB", "min_value": 64, "max_value": 700, "allowed_values": null, "default_value": 512, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The largest logo file, in KB, an agency owner may upload for its trip planner.", "raise": "Owners can upload a logo as their designer sent it; each upload takes a little more time and memory.", "lower": "Owners have to make the file smaller first; uploads are lighter.", "when": "Raise it when agencies report that a normal logo file is refused for its size.", "example": "With 512, a logo of 480 KB is accepted and one of 600 KB is refused with the limit in the message."}, "vi": {"what": "File logo lớn nhất, tính bằng KB, mà chủ đại lý được tải lên cho trang trip planner của họ.", "raise": "Chủ đại lý tải được logo đúng như bên thiết kế gửi; mỗi lần tải tốn thêm một chút thời gian và bộ nhớ.", "lower": "Chủ đại lý phải thu nhỏ file trước; mỗi lần tải nhẹ hơn.", "when": "Tăng khi đại lý báo một file logo bình thường bị từ chối vì dung lượng.", "example": "Với 512, logo 480 KB được nhận, logo 600 KB bị từ chối kèm giới hạn trong thông báo."}}},
{"key": "cis.tenant.planner_logo_max_side_px", "app": "cis", "area": "tenant", "label": "Agency logo: largest side of the uploaded picture", "description": "The largest width or height, in pixels, of a logo picture an agency owner uploads. It is read from the head of the file, before the picture is opened, so a small file that would unpack into a huge picture costs nothing. Read by services/tenant_account/planner_logo.py.", "value_type": "int", "unit": "px", "min_value": 500, "max_value": 4000, "allowed_values": null, "default_value": 2000, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The largest width or height, in pixels, of a logo picture an agency owner uploads.", "raise": "Very large originals are accepted; opening one takes more memory (a 4000 x 4000 picture about 200 MB for a moment).", "lower": "Owners have to scale a large original down first; uploads use less memory.", "when": "Raise it when agencies report that a good original is refused for its pixel size.", "example": "With 2000, a picture of 1800 x 600 pixels is accepted and one of 2400 x 800 is refused."}, "vi": {"what": "Chiều rộng hoặc chiều cao lớn nhất, tính bằng pixel, của ảnh logo mà chủ đại lý tải lên.", "raise": "Nhận được ảnh gốc rất lớn; mở ảnh tốn nhiều bộ nhớ hơn (ảnh 4000 x 4000 cần khoảng 200 MB trong chốc lát).", "lower": "Chủ đại lý phải thu nhỏ ảnh gốc trước; mỗi lần tải tốn ít bộ nhớ hơn.", "when": "Tăng khi đại lý báo một ảnh gốc tốt bị từ chối vì kích thước pixel.", "example": "Với 2000, ảnh 1800 x 600 pixel được nhận, ảnh 2400 x 800 bị từ chối."}}},
{"key": "cis.tenant.planner_logo_render_px", "app": "cis", "area": "tenant", "label": "Agency logo: size of the stored picture", "description": "The largest width or height, in pixels, of the logo picture CIS stores and the planner shows. An uploaded picture is scaled down to it, never up. A change applies to the next upload; logos already stored keep their size. Read by services/tenant_account/planner_logo.py.", "value_type": "int", "unit": "px", "min_value": 96, "max_value": 960, "allowed_values": null, "default_value": 480, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The largest width or height, in pixels, of the logo picture that is stored and shown.", "raise": "Logos stay sharp when the page shows them larger; each one is a bigger download for the traveller.", "lower": "Pages load a little faster; logos can look soft on sharp phone screens.", "when": "Raise it when the planner starts to show logos larger than about 200 pixels wide.", "example": "With 480, an uploaded logo of 1600 x 400 pixels is stored as 480 x 120; one of 300 x 100 keeps its size."}, "vi": {"what": "Chiều rộng hoặc chiều cao lớn nhất, tính bằng pixel, của ảnh logo được lưu và hiển thị.", "raise": "Logo vẫn nét khi trang hiển thị lớn hơn; mỗi logo nặng hơn khi khách tải trang.", "lower": "Trang tải nhanh hơn một chút; logo có thể hơi mờ trên màn hình điện thoại nét cao.", "when": "Tăng khi planner bắt đầu hiển thị logo rộng hơn khoảng 200 pixel.", "example": "Với 480, logo 1600 x 400 pixel được lưu thành 480 x 120; logo 300 x 100 giữ nguyên kích thước."}}},
{"key": "cis.tenant.planner_intro_max_chars", "app": "cis", "area": "tenant", "label": "Agency introduction: longest text", "description": "The most characters of the short introduction an agency owner writes for the start page of its trip planner. A longer text is refused when it is saved; one already saved stays as it is. The database takes at most 600. Read by services/tenant_account/planner_logo.py.", "value_type": "int", "unit": "characters", "min_value": 50, "max_value": 600, "allowed_values": null, "default_value": 300, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The most characters an agency's introduction on its trip planner start page may have.", "raise": "Agencies can say more about themselves; the planner's form moves further down on a phone.", "lower": "The start page stays short; agencies have to write one or two sentences.", "when": "Raise it when several agencies say their introduction does not fit; lower it when the start page looks crowded.", "example": "With 300, an introduction of three short sentences fits; one of 320 characters is refused with the limit in the message."}, "vi": {"what": "Số ký tự nhiều nhất của đoạn giới thiệu đại lý trên trang mở đầu trip planner.", "raise": "Đại lý viết được nhiều hơn về mình; trên điện thoại, phần nhập của planner bị đẩy xuống thấp hơn.", "lower": "Trang mở đầu ngắn gọn; đại lý chỉ viết được một hai câu.", "when": "Tăng khi nhiều đại lý nói đoạn giới thiệu không đủ chỗ; giảm khi trang mở đầu trông chật.", "example": "Với 300, đoạn giới thiệu ba câu ngắn là vừa; đoạn 320 ký tự bị từ chối kèm giới hạn trong thông báo."}}}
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
         WHERE key IN ('cis.tenant.planner_logo_max_kb', 'cis.tenant.planner_logo_max_side_px',
                       'cis.tenant.planner_logo_render_px', 'cis.tenant.planner_intro_max_chars')
           AND app = 'cis' AND area = 'tenant' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 4 THEN
        RAISE EXCEPTION 'migration 581: the four planner brand settings are not the rows of this file';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_index i
                    WHERE i.indexrelid = to_regclass('shared.tenant_tripplanner_site_logo_key_uq')
                      AND i.indrelid = 'shared.tenant_tripplanner_site'::regclass AND i.indisunique AND i.indisvalid) THEN
        RAISE EXCEPTION 'migration 581: the unique index on logo_key is missing';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('581', now(), 'AA-1486: the four planner logo / introduction settings (cis.tenant.planner_*) and one logo '
                      'object key per agency')
ON CONFLICT (version) DO NOTHING;

COMMIT;
