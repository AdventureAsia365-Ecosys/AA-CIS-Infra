-- Migration 564: AA-1352 (S321) — the settings of the broadened PII scrub and of the PII fence of judge and filter
-- calls in the platform settings registry (CIS 407; tech lead S279: a policy value is a setting on Platform › Settings,
-- never a code literal or an env var alone).
--
-- Why. Real agency content (pilot data) is about to reach the T stages. The gateway's free-text scrub (CIS 451,
-- AA-1113) now also redacts names, postal addresses and more passport / national id forms, and a judge, validate or
-- guard call that carries tenant content is fenced: what the scrub left that still looks like personal data either
-- refuses the call (one 0 USD refused ledger row) or is redacted. Which types are scrubbed and what the fence does per
-- stage are an administrator's choice, so no stage list lives in code.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area ai, scope platform, maker_checker approval, no
--      env override, enforced (shared/llm_client/pii_fence.py names the keys):
--        cis.llm.pii_scrub_types        list name | address, default both   the heuristic scrub types that are on
--                                                                  (e-mail, phone, credentials and the F3 kinds: cards,
--                                                                  ids, passports, OTPs, signed links are always on)
--        cis.llm.pii_fence_roles        list, default judge, validate, guard   the ledger roles that are fenced
--        cis.llm.pii_fence_mode         enum refuse | redact | off, default refuse   the fence mode of every stage
--        cis.llm.pii_fence_stage_modes  json object, default {}    a stage's own mode ({"t2_judge": "redact"})
--      Each seed row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the four rows, and register 564.
--
-- Behaviour on apply. None for running code: the code reads every key as its safe default until the rows are
-- compiled, and the compiled defaults ship in this PR. No data changes. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a DO post-check. A settings seed ships with the code that reads it (the Settings Lint fails an enforced key no
-- code reads), the CIS 561 precedent. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR
-- 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of four rows. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the four keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 564: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 564: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.llm.pii_scrub_types", "app": "cis", "area": "ai", "label": "AI privacy: name and address removal from tenant text", "description": "Which of the two pattern-based detectors of personal data the AI gateway runs on tenant and traveller text before a model sees it (stages marked free text, every T stage, and the fenced judge and filter calls). name: a person's name after a title (Mr, Ms, Dr ...) or a traveller / contact field label, unless it names a place (a memorial, a statue, a homestay ...). address: home and postal addresses after an address label, and a street address with a house number only when the text marks it as personal (a delivery or 'lives at' phrase, an apartment or flat number, a traveller field on the same line); a hotel or tour stop address is left alone. Card numbers, national id and passport numbers, one-time codes, signed links, e-mail addresses, phone numbers and credentials are always removed and cannot be switched off. A removed value becomes a label such as [name]. Read by shared/llm_client/pii_fence.py on every scrubbed call; an unreadable value counts as both on.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["name", "address"], "default_value": ["name", "address"], "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether personal names and personal addresses are removed from agency and traveller text before any AI model reads it. Passport, id and card numbers, codes, links, e-mails and phones are always removed.", "raise": "Both on: names and home addresses never reach a model; a few words that only look like a name or a personal address may be replaced by a label, and the AI then writes or judges without them.", "lower": "One off: the AI sees those names or addresses as written. A judge or filter call on tenant text is then refused (or redacted) by the fence when such a value is found, so switching a type off does not let it reach a judge.", "when": "Keep both on. Switch one off only for a short test when it keeps removing words that are not personal data, and say which in the change reason.", "example": "With the default, 'Lead guest: Lena Okafor, passport AB1234567' reaches the model as 'Lead guest: [name], passport [passport]'; with name off it reaches a writer as 'Lead guest: Lena Okafor, passport [passport]'."}, "vi": {"what": "Có xoá tên người và địa chỉ cá nhân khỏi văn bản của đại lý và khách trước khi bất kỳ model AI nào đọc hay không. Số hộ chiếu, số giấy tờ, số thẻ, mã, link, email và số điện thoại luôn bị xoá.", "raise": "Bật cả hai: tên và địa chỉ nhà không bao giờ tới model; vài từ chỉ trông giống tên hay địa chỉ cá nhân có thể bị thay bằng nhãn, và AI viết hay chấm mà không có chúng.", "lower": "Tắt một loại: AI thấy nguyên các tên hay địa chỉ đó. Một lượt chấm hay lọc trên văn bản của đại lý khi đó bị hàng rào từ chối (hoặc che) nếu thấy giá trị như vậy, nên tắt một loại không làm nó tới được bước chấm.", "when": "Giữ bật cả hai. Chỉ tắt một loại trong một lần thử ngắn khi loại đó cứ xoá những từ không phải dữ liệu cá nhân, và ghi rõ loại nào trong lý do thay đổi.", "example": "Với mặc định, 'Lead guest: Lena Okafor, passport AB1234567' tới model thành 'Lead guest: [name], passport [passport]'; tắt name thì tới bước viết thành 'Lead guest: Lena Okafor, passport [passport]'."}}},
{"key": "cis.llm.pii_fence_roles", "app": "cis", "area": "ai", "label": "AI privacy: call roles checked again before they run", "description": "The AI gateway roles (shared.llm_role_config.role) whose calls on tenant content are fenced: after the personal data scrub, the prompt is checked again with every detector, whatever cis.llm.pii_scrub_types says, plus a loose check for a number right after an id or passport word (only filler such as no., number or a colon between) in a spelling no detector takes, never an amount, a measure or a date; what is found is handled by the stage's fence mode (cis.llm.pii_fence_mode, cis.llm.pii_fence_stage_modes). A call carries tenant content when its stage is marked free text, is a T stage, or it runs for an agency (a customer tenant). The default is the roles that only read content: judge, validate and guard. Empty = no fence. Read by shared/llm_client/pii_fence.py on every gateway call.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["writer", "judge", "validate", "embed", "decide", "data", "guard"], "default_value": ["judge", "validate", "guard"], "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Which kinds of AI calls get a second personal data check before they run on agency text.", "raise": "More roles: more calls are checked again and may be refused when a passport or id number is still in the text; fewer values slip through, a few more calls stop.", "lower": "Fewer roles: those calls run after the normal scrub only; anything the scrub missed reaches the model.", "when": "Keep judge, validate and guard. Add writer only when agency texts keep carrying numbers the scrub misses; remove a role only for a short test.", "example": "With the default, a judge call on a booking note that still holds 'passport (old) 12/345/678' is refused with a 0 USD row; a writer call on the same text is scrubbed only."}, "vi": {"what": "Những loại lượt gọi AI được kiểm dữ liệu cá nhân lần hai trước khi chạy trên văn bản của đại lý.", "raise": "Nhiều vai trò hơn: nhiều lượt gọi được kiểm lại và có thể bị từ chối khi văn bản còn số hộ chiếu hay số giấy tờ; ít giá trị lọt hơn, thêm vài lượt gọi bị dừng.", "lower": "Ít vai trò hơn: các lượt gọi đó chỉ qua bước xoá thông thường; những gì bước xoá bỏ sót tới được model.", "when": "Giữ judge, validate và guard. Chỉ thêm writer khi văn bản đại lý cứ mang những số mà bước xoá bỏ sót; chỉ bỏ một vai trò trong lần thử ngắn.", "example": "Với mặc định, một lượt chấm trên ghi chú đặt tour còn 'passport (old) 12/345/678' bị từ chối với một dòng 0 USD; lượt viết trên cùng văn bản chỉ bị xoá dữ liệu."}}},
{"key": "cis.llm.pii_fence_mode", "app": "cis", "area": "ai", "label": "AI privacy: what the fence does with personal data left in a call", "description": "What the AI gateway does when a fenced call (cis.llm.pii_fence_roles, on tenant content) still holds personal data after the scrub. refuse (default): the call is not sent; one ledger row is written with status refused and cost 0, naming the kinds found (never the values); the job's normal error handling follows. redact: the values found are replaced by labels and the call goes on. off: no fence (the scrub still runs). A stage's own entry in cis.llm.pii_fence_stage_modes wins over this value. Read by shared/llm_client/pii_fence.py on every fenced call; an unreadable value counts as refuse.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["refuse", "redact", "off"], "default_value": "refuse", "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether a judge or filter call that still holds personal data after the scrub is stopped, cleaned and sent, or sent as is.", "raise": "refuse (the strictest): nothing with personal data is sent; that judge or filter step fails for the text and the AI Ledger shows why, at no cost.", "lower": "redact or off: the step always runs; redact replaces what was found with labels, off sends it as is.", "when": "Keep refuse while agencies onboard. Use redact for a stage whose refusals keep blocking real work on harmless text (set it for that stage only, in the per-stage modes).", "example": "With the default refuse, a judge call that still holds 'passport (old) 12/345/678' is not sent and the ledger row reads refused, cost 0, traps [redacted] x1."}, "vi": {"what": "Một lượt chấm hay lọc vẫn còn dữ liệu cá nhân sau bước xoá thì bị dừng, được làm sạch rồi gửi, hay gửi nguyên trạng.", "raise": "refuse (chặt nhất): không gì có dữ liệu cá nhân được gửi đi; bước chấm hay lọc đó thất bại với văn bản này và AI Ledger ghi lý do, không tốn tiền.", "lower": "redact hoặc off: bước đó luôn chạy; redact thay những gì tìm thấy bằng nhãn, off gửi nguyên trạng.", "when": "Giữ refuse trong lúc đại lý vào hệ thống. Dùng redact cho một stage mà việc từ chối cứ chặn việc thật trên văn bản vô hại (chỉ đặt cho stage đó, trong chế độ theo stage).", "example": "Với mặc định refuse, một lượt chấm còn 'passport (old) 12/345/678' không được gửi và dòng ledger ghi refused, chi phí 0, traps [redacted] x1."}}},
{"key": "cis.llm.pii_fence_stage_modes", "app": "cis", "area": "ai", "label": "AI privacy: fence mode of single stages", "description": "A stage's own fence mode, over cis.llm.pii_fence_mode: a JSON object of stage name (shared.llm_role_config.stage) to refuse, redact or off, for example {\"t2_judge\": \"redact\"}. A stage not listed, or listed with any other value, uses cis.llm.pii_fence_mode. Empty (default) = every stage uses the general mode. Read by shared/llm_client/pii_fence.py on every fenced call.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {}, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Exceptions to the fence mode for named AI stages.", "raise": "Set a stage to refuse: that stage never sends text that still holds personal data, even when the general mode is looser.", "lower": "Set a stage to redact or off: that stage keeps running on text the fence would refuse; redact still hides what was found.", "when": "Leave it empty. Add one stage when its refusals block real work on harmless text, and remove the entry once the scrub is fixed.", "example": "{\"t2_judge\": \"redact\"} lets that judge stage run on a note that still holds an id number, with the number replaced by [redacted]; every other judge still refuses."}, "vi": {"what": "Ngoại lệ của chế độ hàng rào cho từng stage AI có tên.", "raise": "Đặt một stage là refuse: stage đó không bao giờ gửi văn bản còn dữ liệu cá nhân, kể cả khi chế độ chung nới hơn.", "lower": "Đặt một stage là redact hoặc off: stage đó vẫn chạy trên văn bản mà hàng rào sẽ từ chối; redact vẫn che những gì tìm thấy.", "when": "Để trống. Thêm một stage khi việc từ chối của nó chặn việc thật trên văn bản vô hại, và xoá mục đó khi bước xoá đã được sửa.", "example": "{\"t2_judge\": \"redact\"} cho stage chấm đó chạy trên ghi chú còn số giấy tờ, số đó được thay bằng [redacted]; mọi bước chấm khác vẫn từ chối."}}}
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
         WHERE key IN ('cis.llm.pii_scrub_types', 'cis.llm.pii_fence_roles', 'cis.llm.pii_fence_mode',
                       'cis.llm.pii_fence_stage_modes')
           AND app = 'cis' AND area = 'ai' AND approval = 'maker_checker' AND enforced
           AND shared.setting_guide_complete(guide)) <> 4 THEN
        RAISE EXCEPTION 'migration 564: the four PII scrub and fence settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('564', now(), 'AA-1352: settings of the PII scrub types and of the judge / filter PII fence '
                           '(cis.llm.pii_scrub_types, cis.llm.pii_fence_roles, cis.llm.pii_fence_mode, '
                           'cis.llm.pii_fence_stage_modes)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
