-- Migration 559: AA-1402 part B (S318) — the seven policy values of the weekly stratified sample of place cards
-- (job kind place_card_sample) in the platform settings registry (CIS 407; tech lead S279: a threshold, limit, cap or
-- policy value is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The place card review tile (4,858 cards, removed in part A) asked a person to read every card. Part B replaces it
-- with a weekly sample of a few cards, weighted by the number of live tours using a card and spread over strata (era of
-- creation split at the drafting route / prompt changes, card country other than the tour country, generic name, empty
-- locality or region, few facts, new card). A stratum whose checked cards show too many errors raises ONE exception for
-- the tech lead; it never starts a rebuild.
--
-- What:
--   1. Seven rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/acp_shared/place_card_sample_settings.py names the keys):
--        cis.content.place_card_sample.enabled            bool, default true   kill switch: the schedule and the draw
--        cis.content.place_card_sample.size_per_week      int 1-100, default 10 cards drawn per week
--        cis.content.place_card_sample.rebuild_error_pct  numeric 0.5-50, default 3 THE PER-STRATUM EXCEPTION THRESHOLD
--                                                         (rejected share of a stratum's checked sample cards, %)
--        cis.content.place_card_sample.min_n              int 5-200, default 30 checked cards before the share counts
--                                                         (also the cards per stratum of a baseline run)
--        cis.content.place_card_sample.window_days        int 28-730, default 182 look-back of the verdicts
--        cis.content.place_card_sample.new_card_days      int 1-60, default 7 a card is in stratum new_card
--        cis.content.place_card_sample.thin_max_facts     int 0-10, default 2 a card is in stratum thin_facts
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the seven rows, and register 559.
--
-- The job kind itself needs no row: CIS job kinds are registered in code (shared/jobs/registry.job_kind) and
-- shared.job.kind only has the name CHECK, which place_card_sample passes.
--
-- Behaviour on apply. None for running code: the readers ship in the code PR after this file (MIG-4 chain) and serve
-- the seed in place_card_sample_settings.SEED until the rows are compiled. No data changes. DM-6.1: no personal data.
-- DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. 559 is assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of seven rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the seven keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 559: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 559: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.place_card_sample.enabled", "app": "cis", "area": "content", "label": "Place card weekly sample: run every week", "description": "Whether the api's ops metrics sampler queues the weekly stratified sample of place cards once per ISO week, from Monday 03:00 UTC, and whether a queued sample job draws at all (off: the job ends as skipped, nothing is drawn, no exception is raised). The sample costs nothing (database reads only); the people who label it are the cost. Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Switches the weekly place card sample on or off. Once a week the system picks a few place cards, more often the ones many live tours use, for a person to check the place and each fact.", "raise": "On: a new sample appears every Monday, and a group of cards with too many errors is reported to the tech lead.", "lower": "Off: no sample is drawn and nothing is reported; wrong place cards are only found by chance.", "when": "Keep it on; switch it off only for a pause, for example while every place card is being rebuilt.", "example": "With the default (on), a sample is drawn every Monday morning and listed in the job's result."}, "vi": {"what": "Bật hoặc tắt mẫu kiểm thẻ địa điểm hằng tuần. Mỗi tuần hệ thống chọn vài thẻ địa điểm, ưu tiên thẻ được nhiều tour đang bán dùng, để một người kiểm địa điểm và từng thông tin.", "raise": "Bật: mỗi thứ Hai có một mẫu mới, và nhóm thẻ có quá nhiều lỗi được báo cho tech lead.", "lower": "Tắt: không chọn mẫu và không báo gì; thẻ sai chỉ được phát hiện tình cờ.", "when": "Giữ bật; chỉ tắt khi cần tạm dừng, ví dụ trong lúc dựng lại toàn bộ thẻ địa điểm.", "example": "Với mặc định (bật), mỗi sáng thứ Hai một mẫu được chọn và liệt kê trong kết quả của job."}}},
{"key": "cis.content.place_card_sample.size_per_week", "app": "cis", "area": "content", "label": "Place card weekly sample: cards per week", "description": "How many place cards the weekly sample draws (status auto_checked, weighted by the number of live tours using the card), shared between the strata (era of creation, card country other than the tour country, generic name, empty locality or region, few facts, new card). Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "int", "unit": "cards", "min_value": 1, "max_value": 100, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many place cards are picked for checking each week.", "raise": "Higher: errors are found sooner and each group reaches enough checked cards faster, but someone spends more time checking.", "lower": "Lower: less checking time each week, but an error pattern takes longer to show.", "when": "Raise it after a change of the AI that drafts the cards; lower it when every group has been clean for months.", "example": "With the default of 10, about ten cards are listed every Monday."}, "vi": {"what": "Mỗi tuần chọn bao nhiêu thẻ địa điểm để kiểm.", "raise": "Cao hơn: lỗi lộ ra sớm hơn và mỗi nhóm nhanh đủ số thẻ đã kiểm, nhưng người kiểm tốn thêm thời gian.", "lower": "Thấp hơn: mỗi tuần kiểm ít hơn, nhưng một kiểu lỗi lâu lộ ra hơn.", "when": "Tăng sau khi đổi AI soạn thẻ; giảm khi mọi nhóm đã sạch nhiều tháng.", "example": "Với mặc định 10, mỗi thứ Hai có khoảng mười thẻ được liệt kê."}}},
{"key": "cis.content.place_card_sample.rebuild_error_pct", "app": "cis", "area": "content", "label": "Place card weekly sample: error share that raises an exception (%)", "description": "The per-stratum exception threshold: when the rejected share of the checked sample cards of one stratum (latest verdict per card within the look-back window) is above this percent and the stratum has at least min_n checked cards, the tech lead gets one exception on the admin bell for that stratum and ISO week. It never starts a rebuild: rebuilding stays a click of the tech lead. Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "numeric", "unit": "%", "min_value": 0.5, "max_value": 50, "allowed_values": null, "default_value": 3, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Which share of wrong cards in one group of checked cards makes the system tell the tech lead that the group may need a rebuild.", "raise": "Higher: fewer reports, but a group with many wrong cards keeps feeding wrong facts to the writers longer.", "lower": "Lower: reports come at smaller error shares, with more reports that turn out to be noise.", "when": "Lower it if readers find wrong places that the sample did not report; raise it if reports keep coming for groups that are fine.", "example": "With the default of 3, a group with 30 checked cards is reported once more than 3 % of them (so 1 card) are wrong."}, "vi": {"what": "Tỷ lệ thẻ sai trong một nhóm thẻ đã kiểm bao nhiêu thì hệ thống báo tech lead rằng nhóm đó có thể cần dựng lại.", "raise": "Cao hơn: ít báo hơn, nhưng nhóm có nhiều thẻ sai tiếp tục đưa thông tin sai cho writer lâu hơn.", "lower": "Thấp hơn: báo khi tỷ lệ lỗi nhỏ hơn, có thêm những lần báo hoá ra là nhiễu.", "when": "Giảm nếu người đọc thấy địa điểm sai mà mẫu không báo; tăng nếu cứ có báo cho các nhóm vẫn ổn.", "example": "Với mặc định 3, một nhóm có 30 thẻ đã kiểm được báo khi hơn 3 % (tức 1 thẻ) bị sai."}}},
{"key": "cis.content.place_card_sample.min_n", "app": "cis", "area": "content", "label": "Place card weekly sample: checked cards a group needs before its error share counts", "description": "How many checked sample cards (verified or rejected) one stratum needs within the look-back window before rebuild_error_pct applies to it. A wrong identity (the card names the wrong place) is reported on its first occurrence whatever the count. Also the cards per stratum of a baseline run (python -m services.acp_shared.place_card_sample enqueue --baseline). Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "int", "unit": "cards", "min_value": 5, "max_value": 200, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many cards of one group must have been checked before the group's error share is judged, and how many cards per group a baseline sample takes.", "raise": "Higher: a judgement rests on more cards and is steadier, but a bad group is reported later.", "lower": "Lower: a group is judged after fewer checks, so one unlucky card can raise a report.", "when": "Keep the default while the sample is new; lower it only if a group gets too few cards to ever be judged.", "example": "With the default of 30, a group is judged once 30 of its sampled cards have been checked; a wrong place is reported at once."}, "vi": {"what": "Một nhóm cần bao nhiêu thẻ đã kiểm thì mới xét tỷ lệ lỗi, và mẫu nền (baseline) lấy bao nhiêu thẻ mỗi nhóm.", "raise": "Cao hơn: kết luận dựa trên nhiều thẻ hơn nên ổn định hơn, nhưng nhóm xấu bị báo muộn hơn.", "lower": "Thấp hơn: nhóm được xét sau ít lần kiểm hơn, một thẻ xui có thể gây báo.", "when": "Giữ mặc định khi mẫu còn mới; chỉ giảm nếu có nhóm nhận quá ít thẻ để bao giờ được xét.", "example": "Với mặc định 30, một nhóm được xét khi đã kiểm 30 thẻ mẫu của nó; địa điểm sai được báo ngay."}}},
{"key": "cis.content.place_card_sample.window_days", "app": "cis", "area": "content", "label": "Place card weekly sample: look-back for the error share (days)", "description": "How many days of weekly-sample verdicts (acp_shared.audit_log, action place_card.status, details.source weekly_sample) count toward a stratum's error share; older verdicts are left out, so a stratum fixed by a rebuild is judged on its new cards. Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "int", "unit": "days", "min_value": 28, "max_value": 730, "allowed_values": null, "default_value": 182, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How far back the checks of sampled cards count when the system works out a group's error share.", "raise": "Longer: more checked cards count, so judgements are steadier, but an old problem already fixed still weighs.", "lower": "Shorter: only recent checks count, so a fix shows quickly, but groups reach enough checked cards more slowly.", "when": "Shorten it after a rebuild of many cards; lengthen it when groups rarely reach enough checked cards.", "example": "With the default of 182, the checks of about the last six months count."}, "vi": {"what": "Khi tính tỷ lệ lỗi của một nhóm, các lần kiểm thẻ mẫu tính lùi lại bao xa.", "raise": "Dài hơn: nhiều thẻ đã kiểm được tính nên kết luận ổn định hơn, nhưng lỗi cũ đã sửa vẫn còn ảnh hưởng.", "lower": "Ngắn hơn: chỉ tính các lần kiểm gần đây nên việc sửa lộ ra nhanh, nhưng nhóm lâu đủ số thẻ đã kiểm hơn.", "when": "Rút ngắn sau khi dựng lại nhiều thẻ; kéo dài khi các nhóm hiếm khi đủ số thẻ đã kiểm.", "example": "Với mặc định 182, các lần kiểm trong khoảng sáu tháng gần nhất được tính."}}},
{"key": "cis.content.place_card_sample.new_card_days", "app": "cis", "area": "content", "label": "Place card weekly sample: a card counts as new for (days)", "description": "A place card created within this many days before the draw belongs to the stratum new_card, so the newest drafts are always checked. Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "int", "unit": "days", "min_value": 1, "max_value": 60, "allowed_values": null, "default_value": 7, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many days after it is made a place card counts as new, so the weekly sample keeps an eye on fresh cards.", "raise": "Longer: more cards count as new and the new group is bigger, so its share of the sample is spread thinner.", "lower": "Shorter: only the freshest cards count as new.", "when": "Keep it equal to the sample's rhythm of one week; raise it if few cards are made each week.", "example": "With the default of 7, the cards made in the last week form the new group."}, "vi": {"what": "Thẻ địa điểm được coi là mới trong bao nhiêu ngày sau khi tạo, để mẫu hằng tuần luôn để mắt tới thẻ mới.", "raise": "Dài hơn: nhiều thẻ được coi là mới hơn, nhóm mới lớn hơn nên phần mẫu của nó bị chia mỏng hơn.", "lower": "Ngắn hơn: chỉ thẻ mới nhất được coi là mới.", "when": "Giữ bằng nhịp một tuần của mẫu; tăng nếu mỗi tuần tạo ít thẻ.", "example": "Với mặc định 7, các thẻ tạo trong tuần vừa qua là nhóm mới."}}},
{"key": "cis.content.place_card_sample.thin_max_facts", "app": "cis", "area": "content", "label": "Place card weekly sample: a card with at most this many facts is thin", "description": "A place card with at most this many stored facts belongs to the stratum thin_facts (a thin card gives the writer little to say and is often a wrong or vague place). Read by services/acp_shared/place_card_sample.py (job kind place_card_sample).", "value_type": "int", "unit": "facts", "min_value": 0, "max_value": 10, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How few facts make a place card count as thin, a group the weekly sample always looks at.", "raise": "Higher: more cards count as thin and the thin group is checked more broadly.", "lower": "Lower: only the emptiest cards count as thin.", "when": "Keep the default; change it only if the writer's own rule for thin places changes.", "example": "With the default of 2, a card with two facts or fewer is in the thin group."}, "vi": {"what": "Thẻ địa điểm có ít thông tin tới mức nào thì coi là mỏng, một nhóm mà mẫu hằng tuần luôn xem.", "raise": "Cao hơn: nhiều thẻ được coi là mỏng hơn và nhóm mỏng được kiểm rộng hơn.", "lower": "Thấp hơn: chỉ thẻ trống nhất được coi là mỏng.", "when": "Giữ mặc định; chỉ đổi khi quy tắc địa điểm mỏng của writer thay đổi.", "example": "Với mặc định 2, thẻ có hai thông tin trở xuống thuộc nhóm mỏng."}}}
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
         WHERE key IN ('cis.content.place_card_sample.enabled',
                       'cis.content.place_card_sample.size_per_week',
                       'cis.content.place_card_sample.rebuild_error_pct',
                       'cis.content.place_card_sample.min_n',
                       'cis.content.place_card_sample.window_days',
                       'cis.content.place_card_sample.new_card_days',
                       'cis.content.place_card_sample.thin_max_facts')
           AND app = 'cis' AND area = 'content' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 7 THEN
        RAISE EXCEPTION 'migration 559: the seven place card sample settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('559', now(), 'AA-1402: seven settings of the weekly place card sample (cis.content.place_card_sample.'
                           'enabled, size_per_week, rebuild_error_pct, min_n, window_days, new_card_days, thin_max_facts)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
