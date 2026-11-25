--!strict
local t = require("./t")
local sources = require("../src/core/image_sources")

local function message(id: string, content: string, time: string?): any
	return { id = id, sender = "同事", time = time or "2026-01-01 10:00", content = content }
end

local function bucket(chat_id: string, messages: { any }, triggers: { string }?): any
	return {
		chat_id = chat_id, chat_name = "群 " .. chat_id, chat_type = "group",
		messages = messages, trigger_ids = triggers or {}, watermark = nil,
	}
end

local function topic(buckets: { any }): any
	local by_id = {}
	for _, value in buckets do
		by_id[value.chat_id] = value
	end
	return { id = "topic-1", buckets = by_id }
end

t.test("trigger images are selected without unrelated pictures", function()
	local list = sources.describe(topic({ bucket("oc_a", {
		message("om_other", "![Image](img_other)"),
		message("om_current", "[Image: img_current]"),
	}, { "om_current" }) }), nil, "处理原消息")
	t.eq(#list, 2)
	t.eq(list[1].source_message_id, "om_other"); t.eq(list[1].selected, false)
	t.eq(list[1].chat_id, "oc_a")
	t.eq(list[2].source_message_id, "om_current"); t.eq(list[2].selected, true)
end)

t.test("an explicit older locator selects that picture rather than the latest", function()
	local list = sources.describe(topic({ bucket("oc_a", {
		message("om_old", "[Image: img_old]", "2026-01-01 09:00"),
		message("om_new", "[Image: img_new]", "2026-01-01 11:00"),
	}, { "om_missing" }) }), nil, "查看 om_old 的截图")
	t.eq(list[1].selected, true)
	t.eq(list[2].selected, false)
end)

t.test("unreferenced pictures do not send an independent text task to vision", function()
	local list = sources.describe(topic({ bucket("oc_a", {
		message("om_picture", "[Image: img_old]"),
	}, { "om_missing" }) }), nil, "审查明确 MR")
	t.eq(list[1].selected, false)
	local recent = sources.describe(topic({ bucket("oc_a", {
		message("om_old", "[Image: img_old]", "2026-01-01 09:00"),
		message("om_new", "[Image: img_new]", "2026-01-01 11:00"),
	}, { "om_missing" }) }), nil, "解释上面的截图")
	t.eq(recent[1].selected, false)
	t.eq(recent[2].selected, true)
end)

t.test("a target chat scan never includes another chat's pictures", function()
	local value = topic({
		bucket("oc_a", { message("om_a", "[Image: img_a]") }, { "om_a" }),
		bucket("oc_b", { message("om_b", "[Image: img_b]") }, { "om_b" }),
	})
	local scoped = sources.describe(value, "oc_b", nil)
	t.eq(#scoped, 1)
	t.eq(scoped[1].chat_id, "oc_b")
	t.eq(scoped[1].source_message_id, "om_b")
	t.eq(scoped[1].selected, true)
	local all = sources.describe(value, nil, nil)
	t.eq(#all, 2)
	t.eq(all[1].chat_id, "oc_a")
	t.eq(all[2].chat_id, "oc_b")
end)

t.done()
