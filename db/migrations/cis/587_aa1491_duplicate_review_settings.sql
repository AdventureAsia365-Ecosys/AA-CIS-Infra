-- Migration 587: AA-1491 (S328) — how Duplicate Review finds and shows the old tour of an imported row, as four settings
-- (CIS 407; tech lead S279: a threshold is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. A row waited in Duplicate Review only when it shared nearly all itinerary words with a tour. A shorter copy of a tour
-- was saved as a new one, and nothing told a person that two tours of one name are different trips.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/ingestion/policy.py names the keys):
--        cis.content.upload.review_itinerary_min   numeric 0.5-1, default 0.8
--        cis.content.upload.review_contained_min   numeric 0.5-1, default 0.7
--        cis.content.upload.low_likeness           numeric 0-1, default 0.5
--        cis.content.upload.much_shorter_share     numeric 0-1, default 0.8
--      Each row carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. The words (description, guide) of two settings of CIS 583, which no longer said what they do:
--        cis.content.upload.near_duplicate_itinerary_min   decides alone only between rows of one file and for a route
--                                                          line; the lower share above holds a row against CIS
--        cis.content.upload.near_duplicate_name_min        also decides whether a copy in another country is found
--      Their labels, values, bounds and approval do not change.
--   3. A post-check of the six rows, and register 587.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table, an
-- UPDATE of two and a DO post-check. A settings seed ships with the code that reads it (the CIS 570 / 583 precedent), so no readiness raise.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of four rows and one UPDATE of two. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the four keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 587: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 587: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.upload.review_itinerary_min", "app": "cis", "area": "content", "label": "Import tours: similar itinerary from this share", "description": "The lower share of common itinerary words (0.5 to 1) from which an imported row waits in Duplicate Review beside a tour in CIS of the same country, as 'Similar itinerary'. The higher setting 'same itinerary from this share' names the same text; between the two the wording was changed. Two rows of one file are not compared with this share. A row that reaches 'same itinerary from this share' waits in any case, so a value above that one changes nothing. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0.5, "max_value": 1, "allowed_values": null, "default_value": 0.8, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How much of the itinerary wording a row may share with a tour in CIS before it waits for a person, although the text was changed.", "raise": "Fewer rows wait; a tour whose itinerary was partly rewritten can be saved as a second live tour. Above 'same itinerary from this share' it has no further effect.", "lower": "More rows wait, some of them only because two tours of one supplier use the same phrases.", "when": "Lower it when a rewritten tour was saved twice; raise it when Duplicate Review fills with different tours.", "example": "With the default of 0.8, a tour that lost two lines of its itinerary waits for a decision."}, "vi": {"what": "Dòng nhập vào được trùng bao nhiêu phần chữ lịch trình với một tour trong CIS trước khi phải chờ người xem, dù văn bản đã sửa.", "raise": "Ít dòng phải chờ hơn; tour viết lại một phần lịch trình có thể được lưu thành tour thứ hai đang bán. Cao hơn mức 'same itinerary from this share' thì không còn tác dụng thêm.", "lower": "Nhiều dòng phải chờ hơn, có dòng chỉ vì hai tour của một nhà cung cấp dùng chung câu chữ.", "when": "Giảm khi một tour đã viết lại bị lưu hai lần; tăng khi Duyệt trùng đầy những tour khác nhau.", "example": "Với mặc định 0,8, tour bị bớt hai dòng lịch trình sẽ chờ quyết định."}}},
{"key": "cis.content.upload.review_contained_min", "app": "cis", "area": "content", "label": "Import tours: shorter copy from this share", "description": "The share (0.5 to 1) of the shorter of two itineraries, in words and in whole passages, that must stand in the longer one for an imported row to wait in Duplicate Review as a shorter or longer copy of a tour in CIS. An itinerary with fewer words than 'fewest words of an itinerary' is not compared this way. It also finds a tour with the same name in another country. Two rows of one file are not compared this way. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0.5, "max_value": 1, "allowed_values": null, "default_value": 0.7, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How much of the shorter itinerary must be found word for word in the longer one before the row waits as a copy of that tour.", "raise": "Fewer rows wait; a cut or extended copy of a tour can be saved as a new tour.", "lower": "More rows wait, some of them only because two trips share a few days.", "when": "Lower it when shortened copies of old tours are saved as new ones; raise it when many different trips wait as copies.", "example": "With the default of 0.7, a file with only the first days of a tour in CIS waits beside that tour."}, "vi": {"what": "Bao nhiêu phần của lịch trình ngắn hơn phải nằm nguyên văn trong lịch trình dài hơn thì dòng mới chờ như bản sao của tour đó.", "raise": "Ít dòng phải chờ hơn; bản cắt bớt hoặc kéo dài của một tour có thể được lưu thành tour mới.", "lower": "Nhiều dòng phải chờ hơn, có dòng chỉ vì hai chuyến đi có vài ngày giống nhau.", "when": "Giảm khi bản rút gọn của tour cũ bị lưu thành tour mới; tăng khi nhiều chuyến khác nhau bị giữ như bản sao.", "example": "Với mặc định 0,7, tệp chỉ có những ngày đầu của một tour trong CIS sẽ chờ cạnh tour đó."}}},
{"key": "cis.content.upload.low_likeness", "app": "cis", "area": "content", "label": "Duplicate Review: low likeness below this share", "description": "Below this share of common itinerary words (0 to 1) Duplicate Review marks a waiting row as 'Low likeness' and offers Create a new tour, unless one itinerary is a copy of the other. Among several tours of the same name a share below it does not decide which one is shown; the number of days does then. It never decides whether a row waits. Read by services/ingestion/near_duplicate.py and the Duplicate Review list through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0, "max_value": 1, "allowed_values": null, "default_value": 0.5, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Below which likeness of the itineraries a waiting row is shown as probably another tour.", "raise": "More rows carry the mark 'Low likeness' and offer Create a new tour.", "lower": "Fewer rows carry the mark; a different tour with the same name is easier to replace by mistake.", "when": "Raise it when staff replaced a tour that was a different trip; lower it when the mark stands on tours that are the same.", "example": "With the default of 0.5, two treks of the same name with different days are shown with a low likeness."}, "vi": {"what": "Dưới mức giống nhau nào của lịch trình thì dòng đang chờ được hiện là có thể là tour khác.", "raise": "Nhiều dòng hơn có dấu 'Ít giống' và có lựa chọn Tạo tour mới.", "lower": "Ít dòng có dấu hơn; một tour khác trùng tên dễ bị thay nhầm hơn.", "when": "Tăng khi nhân viên đã thay nhầm một tour là chuyến khác; giảm khi dấu này nằm trên những tour giống nhau.", "example": "Với mặc định 0,5, hai chuyến leo núi cùng tên nhưng khác từng ngày được hiện là ít giống."}}},
{"key": "cis.content.upload.much_shorter_share", "app": "cis", "area": "content", "label": "Duplicate Review: warn when the new itinerary is shorter", "description": "Duplicate Review warns on a waiting row when its itinerary has fewer words than this share (0 to 1) of the itinerary of the tour in CIS, because Replace would lose text. It only warns. 0 switches the warning off. Read by the Duplicate Review list through services/ingestion/policy.py.", "value_type": "numeric", "unit": "share", "min_value": 0, "max_value": 1, "allowed_values": null, "default_value": 0.8, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How short the new itinerary may be, compared with the old one, before Duplicate Review warns that text would be lost.", "raise": "More rows carry the warning, also when only a few lines were cut.", "lower": "Fewer rows carry the warning; a tour can be replaced by a much shorter text without a remark.", "when": "Raise it when tours lost content through Replace; lower it when the warning stands on small edits.", "example": "With the default of 0.8, a new itinerary of 700 words beside an old one of 1,000 words shows the warning."}, "vi": {"what": "Lịch trình mới được ngắn đến mức nào so với bản cũ thì Duyệt trùng cảnh báo sẽ mất nội dung.", "raise": "Nhiều dòng có cảnh báo hơn, cả khi chỉ bớt vài dòng.", "lower": "Ít dòng có cảnh báo hơn; một tour có thể bị thay bằng văn bản ngắn hơn nhiều mà không có lời nhắc.", "when": "Tăng khi tour bị mất nội dung sau khi Thay thế; giảm khi cảnh báo nằm trên những chỉnh sửa nhỏ.", "example": "Với mặc định 0,8, lịch trình mới 700 từ cạnh bản cũ 1.000 từ sẽ có cảnh báo."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS aa1491_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO aa1491_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "cis.content.upload.near_duplicate_itinerary_min", "description": "The share of common itinerary words (0.5 to 1) from which two itineraries count as the same text ('Same itinerary'), whatever the name, provider or number of days. Between two rows of one file this share alone decides whether the row waits in Duplicate Review. Against the tours in CIS a row also waits from the lower share 'similar itinerary from this share' or as a shorter copy, so raising this one there changes only the reason shown; to hold fewer or more of those rows change 'similar itinerary from this share' and 'shorter copy from this share'. It is also the share of common words of the route line from which a row waits beside a tour in CIS that has no usable itinerary and the same number of days. Among several tours, shares above it count as equal. A row with the name of an existing tour waits whatever this value is. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "guide": {"en": {"what": "How much of the wording two itineraries must share to count as the same text. It decides whether two rows of one file are the same tour, and whether a row matches the route line of a tour in CIS that has no itinerary.", "raise": "Fewer rows wait as a copy of another row of the same file or by their route line. A row that resembles a tour in CIS still waits, from the share 'similar itinerary from this share'; it only reads 'nearly the same itinerary'.", "lower": "More rows of one file wait as copies of each other, some of them only because one supplier uses the same phrases. More rows read 'same itinerary', and below 'similar itinerary from this share' more rows wait beside tours in CIS too.", "when": "Raise it when different rows of one file are held as copies; lower it when a file brings the same tour in twice. When too many or too few rows wait beside tours in CIS, change 'similar itinerary from this share' or 'shorter copy from this share' instead.", "example": "With the default of 0.9, two rows of one file that differ in one word of the itinerary wait for a decision, while two different walks in one region are both saved."}, "vi": {"what": "Hai lịch trình phải trùng bao nhiêu phần chữ thì được coi là cùng một văn bản. Mức này quyết định hai dòng trong một tệp có phải cùng tour không, và một dòng có khớp dòng lộ trình của tour trong CIS không có lịch trình hay không.", "raise": "Ít dòng phải chờ hơn vì giống một dòng khác trong cùng tệp hoặc vì dòng lộ trình. Dòng giống một tour trong CIS vẫn chờ, tính từ mức 'similar itinerary from this share'; chỉ lý do đổi thành 'gần như cùng lịch trình'.", "lower": "Nhiều dòng trong một tệp phải chờ hơn vì giống nhau, có dòng chỉ vì một nhà cung cấp dùng chung câu chữ. Nhiều dòng hơn được ghi là 'cùng lịch trình', và khi thấp hơn mức 'similar itinerary from this share' thì cũng có thêm dòng chờ cạnh tour trong CIS.", "when": "Tăng khi các dòng khác nhau của một tệp bị giữ như bản sao; giảm khi một tệp đưa cùng một tour vào hai lần. Khi quá nhiều hoặc quá ít dòng chờ cạnh tour trong CIS, hãy đổi 'similar itinerary from this share' hoặc 'shorter copy from this share'.", "example": "Với mặc định 0,9, hai dòng trong một tệp chỉ khác một chữ trong lịch trình sẽ chờ quyết định, còn hai chuyến đi bộ khác nhau trong cùng vùng đều được lưu."}}},
{"key": "cis.content.upload.near_duplicate_name_min", "description": "The share of common name words (0.5 to 1) from which two tours count as having the same name. It has two uses. A tour in CIS of another country is compared with an imported row only from this share: the row then waits in Duplicate Review when one itinerary is a copy of the other ('shorter copy from this share'). And a row that waits because of its itinerary is called the same tour, instead of only the same itinerary, when the names reach this share, the provider is the same and the number of days does not differ; that changes the message and which of several tours is shown, not whether the row waits. Read once per file by services/ingestion/near_duplicate.py through services/ingestion/policy.py.", "guide": {"en": {"what": "How alike two names must be to count as the same name. It decides whether a copy of a tour filed under another country is found, and whether the preview says 'the same tour' or 'the same itinerary'.", "raise": "Fewer copies of tours filed under another country wait; such a row can be saved as a second live tour. More waiting rows are described as only the same itinerary.", "lower": "More rows wait beside a tour of another country with a partly similar name and a copied text. More waiting rows are described as the same tour, although the names differ.", "when": "Lower it when a trip that crosses a border was saved twice under two countries with slightly different names; raise it when rows wait beside tours of another country that are other trips, or when the reason on the preview misleads the content staff.", "example": "With the default of 0.8, a tour filed under the other country of a two-country trip is found when its name differs only in capitals or a stray character and its itinerary was copied."}, "vi": {"what": "Hai tên phải giống nhau đến mức nào thì được coi là cùng tên. Mức này quyết định có tìm ra bản sao của một tour nằm ở nước khác hay không, và bản xem trước ghi 'cùng tour' hay 'cùng lịch trình'.", "raise": "Ít bản sao của tour nằm ở nước khác phải chờ hơn; dòng như vậy có thể được lưu thành tour thứ hai đang bán. Nhiều dòng đang chờ hơn được mô tả là chỉ cùng lịch trình.", "lower": "Nhiều dòng phải chờ hơn cạnh một tour của nước khác có tên giống một phần và nội dung chép lại. Nhiều dòng đang chờ hơn được mô tả là cùng tour, dù tên khác nhau.", "when": "Giảm khi một chuyến đi qua biên giới bị lưu hai lần ở hai nước với tên hơi khác; tăng khi dòng phải chờ cạnh tour của nước khác mà thật ra là chuyến khác, hoặc khi lý do trên bản xem trước làm nhân viên content hiểu nhầm.", "example": "Với mặc định 0,8, một tour nằm ở nước kia của chuyến đi hai nước vẫn được tìm ra khi tên chỉ khác chữ hoa hoặc một ký tự thừa và lịch trình được chép lại."}}}
]$edit$::jsonb) AS e(doc)
ON CONFLICT (key) DO NOTHING;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET description = e.doc ->> 'description', guide = e.doc -> 'guide'
  FROM aa1491_edit AS e
 WHERE d.key = e.key
   AND (d.description IS DISTINCT FROM e.doc ->> 'description' OR d.guide IS DISTINCT FROM e.doc -> 'guide');

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.content.upload.review_itinerary_min', 'cis.content.upload.review_contained_min',
                       'cis.content.upload.low_likeness', 'cis.content.upload.much_shorter_share',
                       'cis.content.upload.near_duplicate_itinerary_min', 'cis.content.upload.near_duplicate_name_min')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 6 THEN
        RAISE EXCEPTION 'migration 587: the six Duplicate Review settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('587', now(), 'AA-1491: four settings of Duplicate Review (cis.content.upload.review_itinerary_min, '
                                'review_contained_min, low_likeness, much_shorter_share); the words of two CIS 583 settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
