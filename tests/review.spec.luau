--!strict
-- Manual review flows: ignored/quarantine body rereads (generation fencing and
-- a bounded transient mirror), corrections that keep a missing-body locator,
-- explicit "unchanged" markers (never inferred), ownership moves, quarantine
-- retry merging, atomic onboarding consent, and the review render roles.
local t = require("./t")
local schema = require("../src/shared/schema")
local snapshot = require("../src/core/snapshot")
local topic = require("../src/core/topic")
local cluster = require("../src/core/cluster")
local update = require("../src/core/update")
local input = require("../src/ui/input")

local function cfg(now: number?, extra: { [string]: any }?): any
	local settings: { [string]: any } = {}
	for _, field in schema.FIELDS do
		settings[field.id] = field.default
	end
	settings.agent_enabled = true
	if extra then
		for k, v in extra do settings[k] = v end
	end
	return { settings = settings, rules = {}, stars = {}, now = now or 1793527200, visible = true }
end

local function make_model(now: number?, extra: { [string]: any }?): any
	local m = snapshot.empty(cfg(now, extra))
	m.me = "ou_me"
	m.loaded = true
	return m
end

local function effects_of(out: any, kind: string): { any }
	local list = {}
	for _, effect in out do
		if effect.type == kind then table.insert(list, effect) end
	end
	return list
end

local function make_msg(id: string, chat_id: string, time_str: string, content: string, root_id: string?): any
	return {
		id = id, chat_id = chat_id, chat_name = "群" .. chat_id, chat_type = "group",
		sender_id = "ou_a", sender_name = "张三", sender_type = "user",
		time = time_str, content = content, mention = false, deleted = false, mine = false,
		at_all = false, images = {}, root_id = root_id or id,
	}
end

local function make_cluster(cid: string, chat_id: string, messages: { any }): any
	return {
		cluster_id = cid, chat_id = chat_id, chat_name = "群" .. chat_id, chat_type = "group",
		messages = messages, entities = {}, root_id = messages[1].root_id or messages[1].id,
		mention = false, generation = 1,
	}
end

local function topic_with(id: string, chat_id: string, content: string)
	local m = make_model()
	local item = topic.new(m, {
		title = "议题" .. id,
		buckets = { { chat_id = chat_id, chat_name = "群" .. chat_id, chat_type = "group",
			messages = { make_msg(id .. "_m", chat_id, "2026-11-01 10:00:00", content) } } },
	}, m.cfg.now)
	return m, item
end

--== Body rereads: generation fencing, chat match, bounded mirror ===========--

t.test("reopening review preloads ignored bodies and a stale answer is ignored", function()
	local m = make_model()
	m.noise_receipts["m1"] = { id = "m1", chat_id = "c1", chat_name = "群一", time = "2026-11-01 10:00:00", judged_at = m.cfg.now }
	local out = update.apply(m, { type = "action", name = "reopen-review" })
	t.eq(m.review_open, true)
	local requests = effects_of(out, "review-body")
	t.eq(#requests, 1)
	t.eq(requests[1].message_id, "m1")
	t.eq(requests[1].chat_id, "c1")
	t.eq(requests[1].reread, false)
	local gen = requests[1].gen

	-- A response without a request, with a stale generation, or for another chat
	-- never mutates the review state.
	update.apply(m, { type = "review-body", message_id = "unasked", gen = gen, message = { id = "unasked" } })
	update.apply(m, { type = "review-body", message_id = "m1", gen = gen - 1, message = { id = "m1", content = "旧" } })
	update.apply(m, { type = "review-body", message_id = "m1", gen = gen, chat_id = "c_other", message = { id = "m1", content = "错" } })
	t.eq(m.review_bodies["m1"] ~= nil, true)
	t.eq(m.review_bodies["m1"].message, nil)
	t.eq(m.review_requests["m1"] ~= nil, true)

	local _, changed = update.apply(m, { type = "review-body", message_id = "m1", gen = gen, chat_id = "c1",
		message = { id = "m1", chat_id = "c1", content = "回滚吧" } })
	t.eq(changed, true)
	t.eq(m.review_requests["m1"], nil)
	t.eq(m.review_bodies["m1"].message.content, "回滚吧")
end)

t.test("closing review clears the transient mirror and later answers are ignored", function()
	local m = make_model()
	m.noise_receipts["m1"] = { id = "m1", chat_id = "c1", time = "2026-11-01 10:00:00", judged_at = m.cfg.now }
	m.review_open = true
	m.review_bodies["m1"] = { chat_id = "c1", message = { id = "m1", content = "x" }, at = 1 }
	m.review_requests["m1"] = { gen = 7, chat_id = "c1", reread = false }
	local _, changed = update.apply(m, { type = "review-body", message_id = "m1", gen = 7,
		message = { id = "m1", content = "late" } })
	t.eq(changed, true)
	-- Now close it: the mirror and outstanding requests must not survive.
	update.apply(m, { type = "action", name = "reopen-review" })
	t.eq(m.review_open, false)
	t.eq(next(m.review_bodies), nil)
	t.eq(next(m.review_requests), nil)
	local _, late = update.apply(m, { type = "review-body", message_id = "m1", gen = 7, message = { id = "m1", content = "late" } })
	t.eq(late, false)
end)

t.test("an old receipt with no chat still permits an id-only reread", function()
	local m = make_model()
	m.noise_receipts["om_legacy"] = "2026-11-01 10:00:00"
	local out = update.apply(m, { type = "action", name = "review-reread", value = "om_legacy" })
	local requests = effects_of(out, "review-body")
	t.eq(#requests, 1)
	t.eq(requests[1].chat_id, "")
	-- The answer derives the conversation from the message itself.
	update.apply(m, { type = "review-body", message_id = "om_legacy", gen = requests[1].gen,
		message = { message_id = "om_legacy", chat_id = "c9", content = "相关内容" } })
	t.eq(m.review_bodies["om_legacy"].chat_id, "c9")
end)

--== Corrections: missing body locator, re-read, corrected status ==========--

t.test("a correction without a body keeps the locator and never invents progress", function()
	local m, target = topic_with("t1", "c1", "错误率飙升")
	m.noise_receipts["m2"] = { id = "m2", chat_id = "c1", chat_name = "群c1", time = "2026-11-01 10:05:00", judged_at = m.cfg.now }

	update.apply(m, { type = "action", name = "review-pick", value = "m2" })
	local _, changed = update.apply(m, { type = "action", name = "review-correct", value = target.id })
	t.eq(changed, true)
	t.eq(#m.corrections, 1)
	t.eq(m.corrections[1].reeval_status, "missing_body")
	t.eq(m.corrections[1].target_topic_id, target.id)
	-- The ignored receipt stays: it is the only visible locator for the reread.
	t.eq(m.noise_receipts["m2"] ~= nil, true)
	t.eq(next(m.pending_clusters), nil)
	t.eq(m.pending_reeval or nil, nil)
	t.eq(target.pending_reeval, nil)
	local stub = nil
	for _, bucket in target.buckets do
		for _, message in bucket.messages do
			if message.id == "m2" then stub = message end
		end
	end
	assert(stub)
	t.eq(stub.content, "")
	update.apply(m, { type = "action", name = "review-correct", value = "t404" })
	t.eq(#m.corrections, 1)
	t.eq(m.noise_receipts["m2"] ~= nil, true)
	t.eq(m.flash ~= nil, true)
end)

t.test("after a reread the same correction records a pending locked re-eval", function()
	local m, target = topic_with("t1", "c1", "错误率飙升")
	m.noise_receipts["m2"] = { id = "m2", chat_id = "c1", chat_name = "群c1", time = "2026-11-01 10:05:00", judged_at = m.cfg.now }
	m.review_bodies["m2"] = { chat_id = "c1", message = make_msg("m2", "c1", "2026-11-01 10:05:00", "回滚吧"), pending = false }

	update.apply(m, { type = "action", name = "review-pick", value = "m2" })
	update.apply(m, { type = "action", name = "review-correct", value = target.id })
	t.eq(m.noise_receipts["m2"], nil)
	t.eq(#m.corrections, 1)
	t.eq(m.corrections[1].reeval_status, "pending")
	t.eq(target.pending_reeval ~= nil, true)
	t.eq(m.pending_clusters["corr:corr_1"] ~= nil, true)
	t.eq(assert(target.pending_reeval)["corr_1"], "m2")

	-- The locked re-eval attaches to the target and marks the receipt done.
	local plan = cluster.next(m, m.cfg)
	local cid = "corr:corr_1"
	t.eq(plan.batch.forced[cid], target.id)
	local ok = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = cid, action = "attach", topic_id = target.id, progress = { summary = "决定回滚。", evidence = { { chat_id = "c1", message_id = "m2" } } } },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(ok.ok, true)
	t.eq(m.corrections[1].reeval_status, "done")
	t.eq(target.pending_reeval, nil)
end)

t.test("a new topic can be attributed from an ignored message without a body and keeps an id locator", function()
	local m = make_model()
	m.noise_receipts["m9"] = { id = "m9", chat_id = "c5", chat_name = "群五", time = "2026-11-01 11:00:00", judged_at = m.cfg.now }
	update.apply(m, { type = "action", name = "review-pick", value = "m9" })
	local _, changed = update.apply(m, { type = "action", name = "review-correct", value = "__new__" })
	t.eq(changed, true)
	t.eq(#m.corrections, 1)
	t.eq(m.corrections[1].reeval_status, "missing_body")
	local created = m.topics[#m.topics]
	t.eq(created ~= nil, true)
	local bucket = created.buckets["c5"]
	t.eq(bucket ~= nil, true)
	t.eq(bucket.messages[1].id, "m9")
	-- The locator is real metadata only: no fabricated message text or progress.
	t.eq(bucket.messages[1].content, "")
	t.eq(created.pending_reeval, nil)
	t.eq(#(created.progress or {}), 0)
	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	t.eq(restored.topics[#restored.topics].buckets["c5"].messages[1].content, "")
end)

--== Ownership moves and superseded re-eval =================================--

t.test("moving an unchanged message removes it from the old topic instead of duplicating", function()
	local m = make_model()
	local a = topic.new(m, {
		title = "A",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = { make_msg("m3", "c1", "2026-11-01 10:00:00", "看看"), make_msg("m4", "c1", "2026-11-01 10:01:00", "其他") } } },
	}, m.cfg.now)
	local b = topic.new(m, {
		title = "B",
		buckets = { { chat_id = "c2", chat_name = "群二", chat_type = "group", messages = { make_msg("m5", "c2", "2026-11-01 09:00:00", "发布") } } },
	}, m.cfg.now)
	a.checked = { { id = "m3", chat_id = "c1", chat_name = "群一", time = "2026-11-01 10:00:00", judged_at = m.cfg.now } }
	m.review_bodies["m3"] = { chat_id = "c1", message = make_msg("m3", "c1", "2026-11-01 10:00:00", "看看"), pending = false }

	update.apply(m, { type = "action", name = "review-pick", value = "m3" })
	local _, changed = update.apply(m, { type = "action", name = "review-correct", value = b.id })
	t.eq(changed, true)
	local removed = true
	for _, message in a.buckets["c1"].messages do
		if message.id == "m3" then removed = false end
	end
	t.eq(removed, true)
	t.eq(a.checked, nil)
	local moved = false
	for _, bucket in b.buckets do
		for _, message in bucket.messages do
			if message.id == "m3" then moved = true end
		end
	end
	t.eq(moved, true)
end)

t.test("a cited progress message cannot be moved out of its topic", function()
	local m = make_model()
	local a = topic.new(m, {
		title = "A",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group", messages = { make_msg("m3", "c1", "2026-11-01 10:00:00", "看看") } } },
	}, m.cfg.now)
	a.progress = { { summary = "已确认", at = "2026-11-01 10:00:00", evidence = { { chat_id = "c1", message_id = "m3" } }, seq = 1 } }
	a.progress_seq = 1
	local b = topic.new(m, {
		title = "B",
		buckets = { { chat_id = "c2", chat_name = "群二", chat_type = "group", messages = { make_msg("m5", "c2", "2026-11-01 09:00:00", "发布") } } },
	}, m.cfg.now)
	a.checked = { { id = "m3", chat_id = "c1", chat_name = "群一", time = "2026-11-01 10:00:00", judged_at = m.cfg.now } }
	m.review_bodies["m3"] = { chat_id = "c1", message = make_msg("m3", "c1", "2026-11-01 10:00:00", "看看"), pending = false }
	update.apply(m, { type = "action", name = "review-pick", value = "m3" })
	update.apply(m, { type = "action", name = "review-correct", value = b.id })
	t.eq(#(m.corrections or {}), 0)
	t.eq(m.flash ~= nil, true)
end)

t.test("a missing-body unchanged move transfers ownership exactly once", function()
	local m = make_model()
	local a = topic.new(m, {
		title = "A",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = { make_msg("move", "c1", "2026-11-01 09:00:00", "旧正文"), make_msg("stay", "c1", "2026-11-01 09:01:00", "留在这里") } } },
	}, m.cfg.now)
	a.checked = {
		{ id = "move", chat_id = "c1", chat_name = "群一", time = "2026-11-01 09:00:00", judged_at = m.cfg.now },
		{ id = "stay", chat_id = "c1", chat_name = "群一", time = "2026-11-01 09:01:00", judged_at = m.cfg.now },
	}
	local b = topic.new(m, {
		title = "B",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = { make_msg("seed", "c1", "2026-11-01 08:00:00", "B") } } },
	}, m.cfg.now)

	-- No body: attribution still changes, but progress is never invented.
	local out, changed = update.apply(m, { type = "correct-message", from_state = "unchanged",
		original_topic_id = a.id, message_id = "move", chat_id = "c1", target_topic_id = b.id })
	t.eq(changed, true)
	t.eq(#effects_of(out, "write-task"), 0)
	t.eq(#effects_of(out, "analyze"), 0)
	t.eq(m.corrections[1].reeval_status, "missing_body")
	t.eq(b.progress == nil or #b.progress == 0, true)
	t.eq(next(m.pending_clusters), nil)

	-- Ownership moved out of A's body and reviewed marker; B owns only a locator.
	local kept = assert(a.checked)
	t.eq(#kept, 1)
	t.eq(kept[1].id, "stay")
	t.eq(#a.buckets["c1"].message_ids, 1)
	t.eq(a.buckets["c1"].message_ids[1], "stay")
	local function owners(view: any): (number, string?)
		local total, content = 0, nil
		for _, tp in view.topics do
			for _, bucket in tp.buckets do
				for _, id in bucket.message_ids do if id == "move" then total += 1 end end
				for _, message in bucket.messages do if message.id == "move" then content = message.content end end
			end
			for _, entry in tp.checked or {} do if entry.id == "move" then total += 1 end end
		end
		return total, content
	end
	local count, content = owners(m)
	t.eq(count, 1)
	t.eq(content, "")

	-- Reload preserves the single owner and the locator (empty body stays empty).
	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	local reloaded, reloaded_content = owners(restored)
	t.eq(reloaded, 1)
	t.eq(reloaded_content, "")
end)

t.test("a checked-only unchanged message moves through the review actions without a body", function()
	local m = make_model()
	local a = topic.new(m, {
		title = "A",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = { make_msg("stay", "c1", "2026-11-01 09:01:00", "留在这里") } } },
	}, m.cfg.now)
	-- The body was pruned: only the listed id and the durable checked marker
	-- survive, so review_locate can no longer find a b.messages entry.
	local bucket = a.buckets["c1"]
	table.insert(bucket.message_ids, "gone")
	a.checked = { { id = "gone", chat_id = "c1", chat_name = "群一", time = "2026-11-01 09:30:00", judged_at = m.cfg.now } }
	local b = topic.new(m, {
		title = "B",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = { make_msg("seed", "c1", "2026-11-01 08:00:00", "B") } } },
	}, m.cfg.now)

	update.apply(m, { type = "action", name = "review-pick", value = "gone" })
	t.eq(m.review_pick ~= nil, true)
	t.eq(m.review_pick.from_state, "unchanged")
	t.eq(m.review_pick.original_topic_id, a.id)
	t.eq(m.review_pick.chat_name, "群一")
	t.eq(m.review_pick.time, "2026-11-01 09:30:00")

	local out, changed = update.apply(m, { type = "action", name = "review-correct", value = b.id })
	t.eq(changed, true)
	t.eq(#effects_of(out, "analyze"), 0)
	t.eq(m.corrections[1].from_state, "unchanged")
	t.eq(m.corrections[1].reeval_status, "missing_body")
	t.eq(next(m.pending_clusters), nil)

	-- The source releases both ownership records and the target owns one real
	-- locator carrying the checked marker's metadata, never a fabricated body.
	t.eq(a.checked, nil)
	t.eq(table.find(bucket.message_ids, "gone"), nil)
	t.eq(#bucket.message_ids, 1)
	t.eq(bucket.message_ids[1], "stay")
	local locator = nil
	for _, message in b.buckets["c1"].messages do if message.id == "gone" then locator = message end end
	assert(locator)
	t.eq(locator.content, "")
	t.eq(locator.time, "2026-11-01 09:30:00")
	t.eq(b.buckets["c1"].chat_name, "群一")

	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	local total, content = 0, nil
	for _, tp in restored.topics do
		for _, tb in tp.buckets do
			for _, id in tb.message_ids do if id == "gone" then total += 1 end end
			for _, message in tb.messages do if message.id == "gone" then content = message.content end end
		end
		for _, entry in tp.checked or {} do if entry.id == "gone" then total += 1 end end
	end
	t.eq(total, 1)
	t.eq(content, "")
end)

t.test("a cited move is rejected before its new target topic is created", function()
	local m = make_model()
	local a = topic.new(m, {
		title = "A",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = { make_msg("m3", "c1", "2026-11-01 10:00:00", "看看") } } },
	}, m.cfg.now)
	a.progress = { { summary = "已确认", at = "2026-11-01 10:00:00", evidence = { { chat_id = "c1", message_id = "m3" } }, seq = 1 } }
	a.progress_seq = 1
	local before = #m.topics
	-- Missing body, new topic: the cited move must be rejected without creating it.
	local _, changed = update.apply(m, { type = "correct-message", from_state = "unchanged",
		original_topic_id = a.id, message_id = "m3", chat_id = "c1", new_title = "新议题" })
	t.eq(changed, false)
	t.eq(#m.topics, before)
	t.eq(#(m.corrections or {}), 0)
	t.eq(m.flash ~= nil, true)
	-- The refused move never strips the cited evidence from its topic.
	t.eq(#a.buckets["c1"].message_ids, 1)
	-- With a body the same rejection still happens before creation.
	local body = make_msg("m3", "c1", "2026-11-01 10:00:00", "看看")
	local _, changed2 = update.apply(m, { type = "correct-message", from_state = "unchanged",
		original_topic_id = a.id, message_id = "m3", chat_id = "c1", new_title = "另一个新议题", message = body })
	t.eq(changed2, false)
	t.eq(#m.topics, before)
	t.eq(m.review_bodies["m3"], nil)
end)

t.test("a second correction rejects the superseded target's re-eval", function()
	local m = make_model()
	local a = topic.new(m, {
		title = "A",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group", messages = { make_msg("m6", "c1", "2026-11-01 10:00:00", "回滚吧") } } },
	}, m.cfg.now)
	local b = topic.new(m, {
		title = "B",
		buckets = { { chat_id = "c2", chat_name = "群二", chat_type = "group", messages = { make_msg("m7", "c2", "2026-11-01 09:00:00", "发布") } } },
	}, m.cfg.now)
	local c = topic.new(m, {
		title = "C",
		buckets = { { chat_id = "c3", chat_name = "群三", chat_type = "group", messages = { make_msg("m8", "c3", "2026-11-01 08:00:00", "其他") } } },
	}, m.cfg.now)
	local body = make_msg("m6", "c1", "2026-11-01 10:00:00", "回滚吧")
	update.apply(m, { type = "correct-message", message_id = "m6", chat_id = "c1", chat_name = "群一",
		from_state = "unchanged", original_topic_id = a.id, target_topic_id = b.id, message = body })
	local plan = cluster.next(m, m.cfg)
	t.eq(plan.batch.forced["corr:corr_1"], b.id)

	-- A second correction supersedes the first.
	update.apply(m, { type = "correct-message", message_id = "m6", chat_id = "c1", chat_name = "群一",
		from_state = "unchanged", original_topic_id = b.id, target_topic_id = c.id, message = body })
	t.eq(#m.corrections, 2)
	t.eq(m.corrections[1].reeval_status, "done")
	t.eq(m.corrections[1].reeval_error, "已被新的纠正覆盖")
	t.eq(m.pending_clusters["corr:corr_1"], nil)
	t.eq(b.pending_reeval == nil or b.pending_reeval["corr_1"] == nil, true)

	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "corr:corr_1", action = "attach", topic_id = b.id, progress = { summary = "旧结论。", evidence = { { chat_id = "c1", message_id = "m6" } } } },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, false)
	t.eq(b.progress == nil or #b.progress == 0, true)
	t.eq(m.corrections[1].reeval_status, "done")
end)

--== Quarantine retry merges successors =====================================--

t.test("manual retry merges new replies instead of overwriting the quarantine unit", function()
	local m = make_model()
	local m1 = make_msg("q1", "c1", "2026-11-01 10:00:00", "原始")
	local m2 = make_msg("q2", "c1", "2026-11-01 10:01:00", "后继")
	m.quarantined = {}
	m.quarantined["c1:q1"] = { id = "c1:q1", unit = make_cluster("c1:q1", "c1", { m1 }),
		reason = "JSON 解析失败", failures = 3, failed_at = m.cfg.now, frozen_key = "f" }
	m.pending_clusters["c1:q1"] = make_cluster("c1:q1", "c1", { m2 })
	local _, changed = update.apply(m, { type = "retry-quarantined", id = "c1:q1" })
	t.eq(changed, true)
	t.eq(m.quarantined["c1:q1"], nil)
	local merged = m.pending_clusters["c1:q1"]
	t.eq(merged ~= nil, true)
	local ids: { [string]: number } = {}
	for _, message in merged.messages do ids[message.id] = (ids[message.id] or 0) + 1 end
	t.eq(ids["q1"], 1)
	t.eq(ids["q2"], 1)
	t.eq(merged.generation, 1)
end)

--== Explicit "unchanged" markers ===========================================--

t.test("only an explicit unchanged route records a checked marker", function()
	local m = make_model()
	m.pending_clusters["c1:u1"] = make_cluster("c1:u1", "c1", { make_msg("u1", "c1", "2026-11-01 10:00:00", "无变化") })
	local target = topic.new(m, {
		title = "T",
		buckets = { { chat_id = "c1", chat_name = "群一", chat_type = "group", messages = { make_msg("t0", "c1", "2026-11-01 09:00:00", "起点") } } },
	}, m.cfg.now)
	local plan = cluster.next(m, m.cfg)
	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "c1:u1", action = "attach", topic_id = target.id, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	local checked = assert(target.checked)
	t.eq(checked[1].id, "u1")
	t.eq(checked[1].judged_at, m.cfg.now)

	-- A message routed without an explicit answer is not a checked marker; and a
	-- later material change to the same thread clears a stale mark.
	m.pending_clusters["c1:u2"] = make_cluster("c1:u2", "c1", { make_msg("u2", "c1", "2026-11-01 10:05:00", "有新进展") })
	local plan2 = cluster.next(m, m.cfg)
	local res2 = cluster.apply_partial(m, plan2.batch, {
		{ cluster_id = "c1:u2", action = "attach", topic_id = target.id,
			progress = { summary = "确认变化。", evidence = { { chat_id = "c1", message_id = "u2" } } } },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res2.ok, true)
	local has_u2 = false
	for _, entry in target.checked or {} do if entry.id == "u2" then has_u2 = true end end
	t.eq(has_u2, false)
end)

t.test("a create with an explicit unchanged route leaves the same durable marker", function()
	local m = make_model()
	m.pending_clusters["c1:u1"] = make_cluster("c1:u1", "c1", { make_msg("u1", "c1", "2026-11-01 10:00:00", "无变化") })
	local plan = cluster.next(m, m.cfg)
	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "c1:u1", action = "create", temp_id = "t_new", title = "新议题", entities = {}, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	local created = m.topics[#m.topics]
	local checked = assert(created.checked)
	t.eq(checked[1].id, "u1")
	t.eq(checked[1].chat_id, "c1")
	t.eq(checked[1].judged_at, m.cfg.now)
	-- The marker is durable for review, exactly like an attach's.
	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	t.eq(restored.topics[#restored.topics].checked ~= nil, true)

	-- A material change on create records no marker.
	m.pending_clusters["c1:u2"] = make_cluster("c1:u2", "c1", { make_msg("u2", "c1", "2026-11-01 10:05:00", "有新进展") })
	local plan2 = cluster.next(m, m.cfg)
	local res2 = cluster.apply_partial(m, plan2.batch, {
		{ cluster_id = "c1:u2", action = "create", temp_id = "t_new2", title = "另一个", entities = {},
			progress = { summary = "确认变化。", evidence = { { chat_id = "c1", message_id = "u2" } } } },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res2.ok, true)
	t.eq(m.topics[#m.topics].checked, nil)
end)

t.test("checked markers round-trip and a pre-P0 topic fabricates none", function()
	local m, target = topic_with("t1", "c1", "起点")
	target.checked = { { id = "t1_m", chat_id = "c1", chat_name = "群c1", time = "2026-11-01 10:00:00", judged_at = 42 } }
	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	t.eq(restored.topics[1].checked ~= nil, true)
	t.eq(restored.topics[1].checked[1].judged_at, 42)

	-- A stored topic without the marker stays unknown; messages with no citation
	-- must never be promoted to "unchanged".
	local stored: any = snapshot.encode(m)
	stored.topics[1].checked = nil
	local plain: any = snapshot.decode(stored, m.cfg)
	t.eq(plain.topics[1].checked, nil)
end)

--== Atomic onboarding consent ==============================================--

t.test("before consent a refresh is identity-only and setting edits do not fetch", function()
	local m = make_model()
	m.loaded = false
	m.onboarding_done = false
	local out = update.apply(m, { type = "init" })
	local fetch_effects = effects_of(out, "fetch")
	t.eq(#fetch_effects, 1)
	t.eq(fetch_effects[1].identity_only, true)
	t.eq(type(fetch_effects[1].source_coverage), "table")

	local out2 = update.apply(m, { type = "setting", setting = "chat_scope", value = "whitelist" })
	t.eq(#effects_of(out2, "fetch"), 0)
	t.eq(m.cfg.settings.chat_scope, "whitelist")
end)

t.test("completing onboarding applies scope, whitelist and lookback atomically and one consented read starts", function()
	local m = make_model()
	m.onboarding_done = false
	m.loading = true
	m.gen = 10
	m.fetch_gen = 5
	local out = update.apply(m, { type = "complete-onboarding", chat_scope = "whitelist",
		chat_whitelist = "群A", lookback_days = 3 })
	t.eq(m.onboarding_done, true)
	t.eq(m.loaded, true)
	t.eq(m.cfg.settings.chat_scope, "whitelist")
	t.eq(m.cfg.settings.chat_whitelist, "群A")
	t.eq(m.cfg.settings.lookback_days, 3)
	-- The setting effects are durable, not the premature per-keystroke fetches.
	local settings_written = effects_of(out, "setting")
	t.eq(#settings_written, 3)
	-- The identity-only scan in flight is invalidated; the one consented read is
	-- now in flight under a newer generation.
	t.eq(m.loading, true)
	t.eq(m.loading_more, false)
	t.eq(m.fetch_gen > 5, true)
	local fetch_effects = effects_of(out, "fetch")
	t.eq(#fetch_effects, 1)
	t.eq(fetch_effects[1].identity_only, false)
	t.eq(fetch_effects[1].gen, m.fetch_gen)
	-- A late identity-only answer for the old generation is dropped.
	local _, changed = update.apply(m, { type = "fetched", gen = 5, me = "ou_old" })
	t.eq(changed, false)
end)

t.test("skipping onboarding persists an explicit empty whitelist and still loads", function()
	local m = make_model()
	m.onboarding_done = false
	m.cfg.settings.chat_scope = "mentions_only"
	local out = update.apply(m, { type = "skip-onboarding" })
	t.eq(m.onboarding_done, true)
	t.eq(m.loaded, true)
	t.eq(m.cfg.settings.chat_scope, "whitelist")
	t.eq(m.cfg.settings.chat_whitelist, "")
	local fetch_effects = effects_of(out, "fetch")
	t.eq(#fetch_effects, 1)
	local encoded = snapshot.encode(m)
	t.eq(encoded.onboarding_done, true)
end)

--== Input decoding ==========================================================

t.test("review, health and onboarding controls decode", function()
	local model = { cfg = { settings = { chat_scope = "whitelist", chat_whitelist = "群A", lookback_days = 3 } } }
	for _, act in { "toggle-health", "reopen-review", "review-pick", "review-reread", "review-correct", "review-cancel", "retry-quarantined" } do
		local event = input.event(model, { ev = "action", act = act, value = "v" })
		t.eq(event.name, act)
		t.eq(event.value, "v")
	end
	local complete = input.event(model, { ev = "action", act = "complete-onboarding" })
	t.eq(complete.type, "complete-onboarding")
	t.eq(complete.chat_whitelist, "群A")
	t.eq(complete.lookback_days, 3)
	t.eq(input.event(model, { ev = "action", act = "skip-onboarding" }).type, "skip-onboarding")
	t.eq(input.key({ review_pick = { message_id = "m" } }, { name = "escape" }).name, "review-cancel")
end)

t.test("review paging accumulates and resets when the strip closes", function()
	local m = make_model()
	for i = 1, 35 do
		m.noise_receipts["m" .. tostring(i)] = { id = "m" .. tostring(i), chat_id = "c1",
			time = "2026-11-01 10:00:00", judged_at = i }
	end
	update.apply(m, { type = "action", name = "reopen-review" })
	t.eq(m.review_open, true)
	t.eq(m.review_page_ignored, nil)
	update.apply(m, { type = "action", name = "review-more", value = "ignored" })
	t.eq(m.review_page_ignored, 1)
	update.apply(m, { type = "action", name = "review-more", value = "undecided" })
	t.eq(m.review_page_undecided, 1)
	update.apply(m, { type = "action", name = "reopen-review" })
	t.eq(m.review_open, false)
	t.eq(m.review_page_ignored, nil)
end)

t.test("opening an ignored message resolves a real link and rejects a forged one", function()
	local m = make_model()
	m.noise_receipts["m1"] = { id = "m1", chat_id = "c1", time = "2026-11-01 10:00:00", judged_at = 1,
		link = "https://applink.feishu.cn/client/chat/open?openId=x" }
	local out = update.apply(m, { type = "action", name = "review-open", value = "m1" })
	t.eq(#effects_of(out, "open"), 1)
	m.noise_receipts["m2"] = { id = "m2", chat_id = "c1", time = "2026-11-01 10:00:00", judged_at = 1, link = "javascript:alert(1)" }
	local out2 = update.apply(m, { type = "action", name = "review-open", value = "m2" })
	t.eq(#effects_of(out2, "open"), 0)
	t.eq(#effects_of(out2, "toast"), 1)
end)

t.test("a reread fills the locator-only stub instead of duplicating it", function()
	local m = make_model()
	m.noise_receipts["m10"] = { id = "m10", chat_id = "c7", chat_name = "群七", time = "2026-11-01 12:00:00", judged_at = m.cfg.now }
	update.apply(m, { type = "action", name = "review-pick", value = "m10" })
	update.apply(m, { type = "action", name = "review-correct", value = "__new__" })
	local created = m.topics[#m.topics]
	t.eq(created ~= nil, true)
	t.eq(#created.buckets["c7"].messages, 1)
	t.eq(created.buckets["c7"].messages[1].content, "")

	-- The body arrives later; re-confirming the same attribution fills the same
	-- locator message rather than appending a second copy.
	m.review_bodies["m10"] = { chat_id = "c7", message = make_msg("m10", "c7", "2026-11-01 12:00:00", "回滚吧"), pending = false }
	update.apply(m, { type = "action", name = "review-pick", value = "m10" })
	update.apply(m, { type = "action", name = "review-correct", value = created.id })
	t.eq(#created.buckets["c7"].messages, 1)
	t.eq(created.buckets["c7"].messages[1].content, "回滚吧")
	t.eq(#m.corrections, 2)
	t.eq(m.corrections[2].reeval_status, "pending")
	t.eq(created.pending_reeval ~= nil, true)
	t.eq(m.pending_clusters["corr:corr_2"] ~= nil, true)
end)

t.done()
