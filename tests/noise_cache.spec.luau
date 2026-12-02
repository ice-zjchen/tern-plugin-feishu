--!strict
-- Bounded ignored-body cache: retention, both capacity caps, earliest-first
-- eviction, single-body oversize, and load hardening. Pure: no tern, no IO.
local t = require("./t")
local noise = require("../src/services/noise_cache")
local time = require("../src/shared/time")

local BASE = assert(time.parse("2026-11-01 10:00:00"))

local function receipt(id: string, time_value: string?): any
	return { id = id, chat_id = "oc_g", chat_name = "群", chat_type = "group", time = time_value or "", judged_at = BASE }
end

local function message(id: string, content: string, time_value: string?): any
	return { id = id, content = content, time = time_value or "", sender_id = "ou_a", sender_name = "甲" }
end

t.test("adds, reads back and orders newest first", function()
	local cache = noise.empty()
	t.eq(noise.add(cache, receipt("m1", "2026-11-01 10:00:00"), message("m1", "甲", "2026-11-01 10:00:00"), BASE), true)
	t.eq(noise.add(cache, receipt("m2", "2026-11-01 11:00:00"), message("m2", "乙", "2026-11-01 11:00:00"), BASE), true)
	t.eq(noise.count(cache), 2)
	t.eq(noise.bytes(cache), #"甲" + #"乙")
	local entry, reason = noise.find(cache, "m1", BASE)
	t.eq(reason, nil)
	t.eq(entry and entry.content, "甲")
	t.eq(assert(cache.entries["m2"]).content, "乙")
	t.eq(assert(cache.entries["m1"]).content, "甲")
	local _, missing = noise.find(cache, "nope", BASE)
	t.eq(missing, "missing")
end)

t.test("skips empty bodies, missing ids and a single oversize body", function()
	local cache = noise.empty()
	t.eq(noise.add(cache, receipt("m1"), message("m1", ""), BASE), false)
	t.eq(noise.add(cache, { chat_id = "oc_g" }, { content = "x" }, BASE), false)
	t.eq(noise.add(cache, receipt("m3"), message("m3", "y"), BASE), true)
	t.eq(noise.add(cache, receipt("m3"), message("m3", string.rep("z", noise.MAX_BYTES + 1)), BASE), false)
	t.eq(noise.find(cache, "m3", BASE), nil)
	t.eq(noise.count(cache), 0)
end)

t.test("retention drops bodies older than 7 days, keeping the boundary", function()
	local cache = noise.empty()
	noise.add(cache, receipt("old", "2026-11-01 10:00:00"), message("old", "旧", "2026-11-01 10:00:00"), BASE)
	noise.add(cache, receipt("edge", "2026-11-01 10:00:00"), message("edge", "界", "2026-11-01 10:00:00"), BASE)
	t.eq(noise.prune(cache, BASE + 7 * 86400), 0)
	t.eq(noise.count(cache), 2)
	t.eq(noise.prune(cache, BASE + 7 * 86400 + 1), 2)
	t.eq(noise.count(cache), 0)
end)

t.test("an unparseable time falls back to judged_at, not to eviction", function()
	local cache = noise.empty()
	noise.add(cache, { id = "m1", chat_id = "oc_g", judged_at = BASE }, message("m1", "无时间"), BASE)
	t.eq(noise.epoch(assert(cache.entries["m1"])), BASE)
	t.eq(noise.prune(cache, BASE + 6 * 86400), 0)
	t.eq(noise.prune(cache, BASE + noise.RETENTION_DAYS * 86400 + 1), 1)
	t.eq(noise.count(cache), 0)
end)

t.test("the item cap evicts earliest records first", function()
	local cache = noise.empty()
	for i = 1, noise.MAX_ITEMS + 1 do
		noise.add(cache, { id = "m" .. tostring(i), chat_id = "oc_g", judged_at = BASE + i }, message("m" .. tostring(i), "x"), BASE)
	end
	t.eq(noise.put_all(cache, {}, 0), 0)
	t.eq(noise.count(cache), noise.MAX_ITEMS)
	t.eq(noise.find(cache, "m1", BASE + noise.MAX_ITEMS + 1), nil)
	t.eq(assert(noise.find(cache, "m" .. tostring(noise.MAX_ITEMS + 1), BASE + noise.MAX_ITEMS + 1)).id, "m" .. tostring(noise.MAX_ITEMS + 1))
end)

t.test("the byte cap evicts earliest records first and never exceeds the cap", function()
	local cache = noise.empty()
	local chunk = string.rep("a", 1024 * 1024)
	for i = 1, 5 do
		noise.add(cache, { id = "m" .. tostring(i), chat_id = "oc_g", judged_at = BASE + i }, message("m" .. tostring(i), chunk), BASE)
	end
	noise.prune(cache, BASE + 5)
	t.eq(noise.bytes(cache), 4 * 1024 * 1024)
	t.eq(noise.count(cache), 4)
	t.eq(noise.find(cache, "m1", BASE + 5), nil)
	t.eq(assert(noise.find(cache, "m2", BASE + 5)).id, "m2")
end)

t.test("put_all caches each receipt/message item and prunes expired ones", function()
	local cache = noise.empty()
	noise.add(cache, receipt("old", "2026-10-01 10:00:00"), message("old", "旧", "2026-10-01 10:00:00"), BASE)
	local items = {
		{ receipt = receipt("m1", "2026-11-01 10:00:00"), message = message("m1", "一", "2026-11-01 10:00:00") },
		{ receipt = receipt("m2", "2026-11-01 11:00:00"), message = message("m2", "二", "2026-11-01 11:00:00") },
		{ receipt = receipt("bad"), message = message("bad", "") },
	}
	t.eq(noise.put_all(cache, items, BASE), 2)
	t.eq(noise.count(cache), 2)
	t.eq(noise.find(cache, "old", BASE), nil)
end)

t.test("find reports expiry, and load drops malformed records", function()
	local cache = noise.load({
		entries = {
			good = { id = "good", chat_id = "oc_g", content = "正文", time = "", judged_at = BASE },
			["no-content"] = { id = "no-content", chat_id = "oc_g" },
			["bad-id"] = { id = "", chat_id = "oc_g", content = "x" },
			["not-a-table"] = "junk",
		},
	})
	t.eq(noise.count(cache), 1)
	t.eq(noise.find(cache, "good", BASE + noise.RETENTION_DAYS * 86400 + 1), nil)
	local entry, reason = noise.find(cache, "good", BASE + noise.RETENTION_DAYS * 86400 + 1)
	t.eq(entry, nil)
	t.eq(reason, "expired")
	t.eq(noise.count(noise.load(nil)), 0)
	t.eq(noise.count(noise.load("junk")), 0)
end)

t.test("entries always carry normalized pending fields", function()
	local cache = noise.empty()
	noise.add(cache, { id = "m1", chat_id = "oc_g" }, { id = "m1", content = "正文" }, BASE)
	local entry = assert(cache.entries["m1"])
	t.eq(entry.sender_id, "")
	t.eq(entry.sender_name, "未知发送者")
	t.eq(entry.sender_type, "unknown")
	t.eq(entry.chat_name, "")
	t.eq(entry.chat_type, "group")
	t.eq(entry.time, "")
	t.eq(#entry.images, 0)
	t.eq(entry.mention, false)
	t.eq(noise.load(cache).entries.m1.sender_id, "")
end)

t.test("next_expiry reports the earliest boundary and nil for unknown times", function()
	local cache = noise.empty()
	t.eq(noise.next_expiry(cache), nil)
	noise.add(cache, receipt("m1", "2026-11-01 10:00:00"), message("m1", "早", "2026-11-01 10:00:00"), BASE)
	noise.add(cache, receipt("m2", "2026-11-01 11:00:00"), message("m2", "晚", "2026-11-01 11:00:00"), BASE)
	t.eq(noise.next_expiry(cache), BASE + noise.RETENTION_DAYS * 86400)
	noise.add(cache, { id = "m3", chat_id = "oc_g" }, message("m3", "无时间"), BASE)
	t.eq(noise.next_expiry(cache), BASE + noise.RETENTION_DAYS * 86400)
end)

t.eq(noise.RETENTION_DAYS, 7)
t.eq(noise.MAX_ITEMS, 1000)
t.eq(noise.MAX_BYTES, 4 * 1024 * 1024)
t.done()
