--!strict
-- Deterministic ingest preparation: normalization, reply-chain grouping across
-- pages, explicit entities, ordered units and bounded batches.
local t = require("./t")
local chunker = require("../src/core/chunker")

local function meta(chat: string?, mention: boolean?): chunker.IngestMeta
	return {
		chat_id = chat or "oc_team", chat_name = "研发群", chat_type = "group",
		me = "ou_me", mention = mention, generation = 3,
	}
end

local function raw(id: string, clock: string?, content: string?, extra: any?): any
	local message: any = {
		message_id = id,
		sender = { id = "ou_a", name = "甲", sender_type = "user" },
		content = content or "请排查发布失败",
		create_time = clock or "2026-11-01 10:00:00",
	}
	for key, value in extra or {} do
		message[key] = value
	end
	return message
end

local function ids(unit: chunker.Unit): string
	return table.concat(unit.message_ids, ",")
end

t.test("reply chains group, standalone messages stay independent", function()
	local deltas = chunker.clusters({
		raw("m1", "2026-11-01 10:00:00"),
		raw("m2", "2026-11-01 10:01:00", "我也复现了", { parent_id = "m1" }),
		raw("m3", "2026-11-01 10:02:00", "今晚排班表已发", { mentions = { { id = "ou_me", name = "我" } } }),
	}, meta())
	t.eq(#deltas, 2)
	local chained = deltas[1].cluster_id == "oc_team:m1" and deltas[1] or deltas[2]
	t.eq(chained.cluster_id, "oc_team:m1")
	t.eq(#chained.messages, 2)
	t.eq(chained.mention, false)
	local standalone = deltas[1].cluster_id == "oc_team:m3" and deltas[1] or deltas[2]
	t.eq(standalone.cluster_id, "oc_team:m3")
	t.eq(#standalone.messages, 1)
	t.eq(standalone.mention, true)
	t.eq(standalone.generation, 3)
end)

t.test("later pages join the existing cluster through known members", function()
	local first = chunker.clusters({ raw("m1", "2026-11-01 10:00:00") }, meta())
	local members: { [string]: string } = { m1 = first[1].cluster_id }
	local second = chunker.clusters({
		raw("m2", "2026-11-01 10:01:00", "补充日志", { parent_id = "m1" }),
	}, meta(), nil, members)
	t.eq(#second, 1)
	t.eq(second[1].cluster_id, "oc_team:m1")
	t.eq(#second[1].messages, 1)
end)

t.test("root id wins over parent id and keeps one thread", function()
	local members: { [string]: string } = { m1 = "oc_team:m1" }
	local deltas = chunker.clusters({
		raw("m9", "2026-11-01 10:05:00", "另一个回复", { root_id = "m1", parent_id = "m2" }),
	}, meta(), nil, members)
	t.eq(deltas[1].cluster_id, "oc_team:m1")
end)

t.test("explicit entities are extracted and bounded", function()
	local found = chunker.entities(
		"见 https://acme.feishu.cn/docx/doccnABC123456789 和 FEISHU-123，错误码 10086，0xDEADBEEF，"
			.. "PR https://github.com/o/r/pull/42 以及 wiki https://acme.feishu.cn/wiki/wikcnXYZ987654321"
	)
	local joined = table.concat(found, "|")
	for _, expected in {
		"doccnABC123456789", "FEISHU-123", "10086", "0xDEADBEEF", "o/r/pull/42", "wikcnXYZ987654321",
	} do
		assert(string.find(joined, expected, 1, true), "缺少实体 " .. expected .. "： " .. joined)
	end
	t.eq(#chunker.entities("今天天气不错"), 0)
end)

t.test("units are ordered and include participants and derived entities", function()
	local pending: { [string]: chunker.MessageCluster } = {}
	for _, delta in chunker.clusters({
		raw("m1", "2026-11-01 10:00:00", "见 FEISHU-1"),
		raw("m2", "2026-11-01 10:01:00", "我也在", { parent_id = "m1", sender = { id = "ou_b", name = "乙", sender_type = "user" } }),
		raw("m3", "2026-11-01 10:02:00", "通知"),
	}, meta()) do
		pending[delta.cluster_id] = delta
	end
	local units = chunker.units(pending)
	t.eq(#units, 2)
	t.eq(units[1].latest_time, "2026-11-01 10:01:00")
	t.eq(ids(units[1]), "m1,m2")
	t.eq(#units[1].participants, 2)
	t.eq(units[1].mention, false)
	assert(string.find(table.concat(units[1].entities, "|"), "FEISHU-1", 1, true) ~= nil)
end)

t.test("batches keep units whole and respect both limits", function()
	local pending: { [string]: chunker.MessageCluster } = {}
	for index = 1, 3 do
		local id = "m" .. tostring(index)
		for _, delta in chunker.clusters({ raw(id, "2026-11-01 10:0" .. tostring(index) .. ":00") }, meta()) do
			pending[delta.cluster_id] = delta
		end
	end
	local units = chunker.units(pending)
	local batches = chunker.batches(units, { max_messages = 2, max_chars = 1000 })
	t.eq(#batches, 2)
	t.eq(#batches[1], 2)
	t.eq(#batches[2], 1)
	local huge = chunker.units({
		["oc_team:huge"] = {
			cluster_id = "oc_team:huge", chat_id = "oc_team", chat_name = "研发群", chat_type = "group",
			messages = { chunker.pending(raw("huge", nil, string.rep("很长的内容", 500)), meta()) :: any },
			entities = {}, root_id = "huge", mention = false, generation = 3,
		},
	})
	local alone = chunker.batches(huge, { max_messages = 1, max_chars = 10 })
	t.eq(#alone, 1)
	t.eq(#alone[1][1].messages, 1)
end)

t.test("mentions define trigger and mine flags", function()
	local message = chunker.pending(raw("m1", nil, "@_user_1 请看", {
		mentions = { { id = "ou_me", name = "我" } }, sender = { id = "ou_me", name = "我", sender_type = "user" },
	}), meta())
	assert(message ~= nil)
	t.eq(message.mention, true)
	t.eq(message.mine, true)
end)

t.done()
