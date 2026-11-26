--!strict
-- The evidence pane's ordering contract: messages are ordered by their own
-- source time, never by bucket append order; the inline window keeps the newest
-- messages and still reads chronologically; totals are deterministic on equal
-- times. The renderer itself needs `tern`, so only this pure projection is
-- exercised here.
local t = require("./t")
local evidence = require("../src/ui/evidence")

local function message(id: string, at: string): any
	return { id = id, time = at, content = id, sender = "u" }
end

local function bucket(chat_id: string, name: string, messages: { any }, latest: string?): any
	return {
		chat_id = chat_id, chat_name = name, chat_type = "group",
		message_ids = {}, trigger_ids = {}, messages = messages,
		latest_time = latest or "", unread_count = 0,
	}
end

local function topic(buckets: { [string]: any }): any
	return { id = "t", buckets = buckets }
end

t.test("entries read chronologically even when a chat appended out of order", function()
	local entries = evidence.entries(topic({
		c1 = bucket("c1", "群一", {
			message("m2", "2026-11-26 10:00"),
			message("m1", "2026-11-26 09:00"),
		}, "2026-11-26 10:00"),
	}))
	t.eq(#entries, 2)
	t.eq(entries[1].id, "m1")
	t.eq(entries[2].id, "m2")
end)

t.test("latest is the newest source time, not the last appended message", function()
	local entries = evidence.entries(topic({
		c1 = bucket("c1", "群一", {
			message("new", "2026-11-26 12:00"),
			message("old", "2026-11-26 08:00"),
		}, "2026-11-26 12:00"),
	}))
	t.eq((evidence.latest(entries) :: any).id, "new")
end)

t.test("latest spans chats and equal times break on id", function()
	local entries = evidence.entries(topic({
		c1 = bucket("c1", "群一", { message("b", "2026-11-26 10:00") }, "2026-11-26 10:00"),
		c2 = bucket("c2", "群二", { message("a", "2026-11-26 10:00") }, "2026-11-26 10:00"),
	}))
	t.eq((evidence.latest(entries) :: any).id, "a")
	-- Display order for equal latest_time falls back to chat_id, not map order.
	local list = evidence.buckets(topic({
		c2 = bucket("c2", "群二", {}, "2026-11-26 10:00"),
		c1 = bucket("c1", "群一", {}, "2026-11-26 10:00"),
	}))
	t.eq(list[1].chat_id, "c1")
	t.eq(list[2].chat_id, "c2")
end)

t.test("window keeps the newest messages, still oldest first", function()
	local messages = {}
	for i = 1, 12 do
		table.insert(messages, message("m" .. tostring(i), string.format("2026-11-26 %02d:00", i)))
	end
	local entries = evidence.entries(topic({ c1 = bucket("c1", "群一", messages, "2026-11-26 12:00") }))
	local window = evidence.window(entries, 8)
	t.eq(#window, 8)
	t.eq(window[1].id, "m5")
	t.eq(window[8].id, "m12")
	t.eq(evidence.window(entries, 1)[1].id, "m12")
	t.eq(#evidence.window(entries, 50), 12)
	t.eq(#evidence.window(entries, 0), 0)
end)

t.test("window is latest by time across chats, not bucket order", function()
	local entries = evidence.entries(topic({
		c1 = bucket("c1", "群一", {
			message("m1", "2026-11-26 09:00"),
			message("m2", "2026-11-26 15:00"),
		}, "2026-11-26 15:00"),
		c2 = bucket("c2", "群二", { message("m3", "2026-11-26 13:00") }, "2026-11-26 13:00"),
	}))
	local window = evidence.window(entries, 2)
	t.eq(#window, 2)
	t.eq(window[1].id, "m3")
	t.eq(window[2].id, "m2")
end)

t.test("a message is kept once, and an empty topic has no evidence", function()
	local entries = evidence.entries(topic({
		c1 = bucket("c1", "群一", {
			message("m1", "2026-11-26 10:00"),
			message("m1", "2026-11-26 10:00"),
		}, "2026-11-26 10:00"),
	}))
	t.eq(#entries, 1)
	t.eq(evidence.latest({}), nil)
	t.eq(#evidence.window({}, 8), 0)
	t.eq(#evidence.entries(topic({})), 0)
end)

t.test("a chat without a name is still identifiable by its id", function()
	local entries = evidence.entries(topic({
		c9 = bucket("c9", "", { message("m1", "2026-11-26 10:00") }, "2026-11-26 10:00"),
	}))
	t.eq(entries[1].chat, "c9")
	t.eq(entries[1].chat_id, "c9")
end)

t.done()
