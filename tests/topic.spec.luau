--!strict
local t = require("./t")
local types = require("../src/core/types")
local snapshot = require("../src/core/snapshot")
local topic = require("../src/core/topic")
local status = require("../src/core/status")
local views = require("../src/core/views")
local chunker = require("../src/core/chunker")
local cluster = require("../src/core/cluster")
local update = require("../src/core/update")

type Model = types.Model
type Topic = types.Topic

local NOW = 1794000000

local function model(): Model
	local settings: { [string]: any } = {
		agent_enabled = true, source_mention = true, source_dm = true, source_star = true,
		hide_atall = false, hide_bots = false, hide_muted = false, ignore_keywords = "",
		lookback_days = 2, topic_history_days = 14, poll_minutes = 0, background = true,
	}
	local m = snapshot.empty({ settings = settings, rules = {}, stars = {}, now = NOW })
	m.me = "me"
	return m
end

local function message(id: string, extra: any?): any
	local e = extra or {}
	return {
		message_id = id,
		chat_id = e.chat_id or "c1",
		chat_name = e.chat_name or "群一",
		chat_type = e.chat_type or "group",
		create_time = e.time or "2026-11-01 10:00",
		content = e.content or ("内容 " .. id),
		sender = { id = e.sender_id or "u1", name = e.sender or "甲", sender_type = e.sender_type or "user" },
		mentions = e.mentions or {},
		message_app_link = e.link,
		root_id = e.root_id,
		parent_id = e.parent_id,
		deleted = e.deleted == true,
		mention = e.mention,
	}
end

local function raw_message(id: string, extra: any?): any
	local e = extra or {}
	return {
		message_id = id,
		create_time = e.time or "2026-11-01 10:00",
		content = e.content or ("原始内容 " .. id),
		sender = { id = e.sender_id or "u1", name = e.sender or "甲", sender_type = "user" },
		mentions = e.mentions or {},
		message_app_link = e.link,
		root_id = e.root_id,
		parent_id = e.parent_id,
		deleted = e.deleted == true,
	}
end

local function add_topic(s: Model, id: string, extra: any?): Topic
	local made = topic.make(message(id, extra), s.cfg.now)
	table.insert(s.topics, made)
	return made
end

local function judged(t: Topic, kind: types.Kind)
	local judgment = status.manual_judgment()
	judgment.kind, judgment.manual, judgment.summary = kind, false, t.title
	judgment.task = { title = "任务", prompt = "分析", workspace = "" }
	t.analysis.phase, t.analysis.judgment = "done", judgment
end

local function count(values: any): number
	local total = 0
	for _ in values do total += 1 end
	return total
end

t.test("make and add preserve append order while UI order stays chronological", function()
	local s = model()
	local first = message("m2", { time = "2026-11-01 10:10", link = "https://example.invalid/l2", mention = true })
	local made = topic.make(first, s.cfg.now)
	local bucket = made.buckets["c1"]
	assert(bucket)
	t.eq(made.id, "m2")
	t.eq(made.signals.mentions_me, true)
	t.eq(bucket.message_ids[1], "m2")
	t.eq(bucket.trigger_ids[1], "m2")
	t.eq(bucket.latest_time, "2026-11-01 10:10")
	t.eq(bucket.latest_link, "https://example.invalid/l2")

	local older = message("m1", { time = "2026-11-01 10:00", link = "https://example.invalid/l1" })
	t.eq(topic.add_message(made, older), true)
	t.eq(topic.add_message(made, older), false)
	t.eq(#bucket.messages, 2)
	t.eq(bucket.messages[1].id, "m2")
	t.eq(bucket.messages[2].id, "m1")
	t.eq(bucket.message_ids[2], "m1")
	t.eq(bucket.latest_time, "2026-11-01 10:10")
	t.eq(bucket.latest_link, "https://example.invalid/l2")
	t.eq(bucket.unread_count, 2)
	t.eq(made.revision, 1)
	local sorted = topic.messages(made)
	t.eq(sorted[1].id, "m1")
	t.eq(sorted[2].id, "m2")
end)

t.test("agent evidence can be isolated to one chat for an outward draft", function()
	local s = model()
	local made = add_topic(s, "a1", { chat_id = "a", chat_name = "A群", mention = true })
	topic.add_message(made, message("b1", { chat_id = "b", chat_name = "B群", mention = true }), { trigger = true })
	topic.add_message(made, message("d1", { chat_id = "dm", chat_name = "私聊", chat_type = "p2p", mention = false }))
	t.eq(#topic.bucket_list(made), 3)
	t.eq(topic.bucket_list(made)[1].chat_id, "a")
	t.eq(topic.bucket_list(made)[2].chat_id, "b")
	local all = topic.agent_context(made)
	t.eq(#all, 3)
	local only = topic.agent_context(made, "b")
	t.eq(#only, 1)
	t.eq(only[1].chat_id, "b")
	t.eq(#only[1].messages, 1)
	t.eq(only[1].messages[1].id, "b1")
	local flat = topic.agent_thread(made, "b")
	t.eq(#flat, 1)
	t.eq(flat[1].id, "b1")
end)

t.test("topic.new fully populates buckets, signals, stars and relations", function()
	local s = model()
	s.cfg.stars = { { id = "u2", name = "乙" } }
	local seed: any = {
		title = "新事件", entities = { "DOC-1" }, involvement = "direct",
		related_topics = { { id = "old", title = "旧事件", settled_at = "2026-10-01 10:00", reason = "history" } },
		buckets = { {
			chat_id = "c1", chat_name = "群一", chat_type = "group",
			messages = {
				message("n1", { time = "2026-11-01 10:00", sender_id = "u1", sender = "甲" }),
				message("n2", { time = "2026-11-01 10:01", sender_id = "u2", sender = "乙", mention = true }),
			},
		} },
	}
	local made = topic.new(s, seed, s.cfg.now)
	t.eq(#s.topics, 1)
	t.eq(s.topic_seq, 1)
	t.eq(made.id, "t" .. tostring(NOW) .. "-1")
	t.eq(topic.linkable_id(made.id), true)
	t.eq(made.analysis.phase, "queued")
	t.eq(made.analysis.gen, 0)
	local bucket = made.buckets["c1"]
	assert(bucket)
	t.eq(#bucket.messages, 2)
	t.eq(bucket.message_ids[1], "n1")
	t.eq(bucket.message_ids[2], "n2")
	t.eq(#bucket.trigger_ids, 1)
	t.eq(bucket.trigger_ids[1], "n2")
	t.eq(bucket.latest_time, "2026-11-01 10:01")
	t.eq(bucket.unread_count, 2)
	t.eq(made.signals.mentions_me, true)
	t.eq(made.signals.starred_count, 1)
	t.eq(made.signals.entities[1], "DOC-1")
	t.eq(made.involvement, "direct")
	t.eq(made.related_topics[1].id, "old")
	t.eq(made.created_at, os.date("%Y-%m-%d %H:%M", NOW) :: string)
	t.eq(topic.protocol_id(made), made.id)
	t.eq(topic.linkable_id(made.id), true)
	t.eq(topic.linkable_id("bad id"), false)
end)

t.test("ensure_target copies the exact message link and preserves manual target state", function()
	local s = model()
	local made = add_topic(s, "m1", { time = "2026-11-01 10:00", link = "https://example.invalid/one" })
	topic.add_message(made, message("m2", { time = "2026-11-01 10:05", link = "https://example.invalid/two" }), { trigger = true })
	t.eq(made.buckets["c1"].latest_link, "https://example.invalid/two")
	local first = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m1" })
	t.eq(first.reply_to_id, "m1")
	t.eq(first.link, "https://example.invalid/one")
	t.eq(first.target_id, "target-1")
	first.edit, first.status = "人工稿", "replied"
	local again = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m1" })
	t.eq(again.target_id, first.target_id)
	t.eq(again.edit, "人工稿")
	t.eq(again.status, "replied")
	t.eq(topic.set_draft(made, first.target_id, "新建议", 1), false)
	local second = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m2" })
	t.eq(second.link, "https://example.invalid/two")
	t.eq(topic.set_draft(made, second.target_id, "新建议", made.revision), true)
	t.eq(second.draft, "新建议")
	t.eq(second.based_on_revision, made.revision)
	t.eq(second.edit, nil)
end)

t.test("reply positions are deduplicated without losing order", function()
	local s = model()
	local made = add_topic(s, "m1")
	judged(made, "reply")
	local judgment = made.analysis.judgment :: types.Judgment
	judgment.targets = {
		{ chat_id = "c1", reply_to_id = "m1", why = "a" },
		{ chat_id = "c1", reply_to_id = "m1", why = "b" },
		{ chat_id = "", reply_to_id = "m2", why = "c" },
	}
	local hints = topic.target_hints(made)
	t.eq(#hints, 1)
	t.eq(hints[1].reply_to_id, "m1")
end)

t.test("automated settlement needs a judgment, no active task and at least one target", function()
	local s = model()
	local made = add_topic(s, "m1")
	t.eq(topic.resolve_targets(made), nil)
	t.eq(topic.maybe_settle(made), false)
	judged(made, "reply")
	t.eq(topic.resolve_targets(made), nil)
	local target = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m1" })
	target.status = "replied"
	t.eq(topic.resolve_targets(made), "replied")
	made.task = { phase = "working", new_messages = 0 }
	t.eq(topic.resolve_targets(made), nil)
	made.task = nil
	t.eq(topic.maybe_settle(made), true)
	t.eq(made.disposition, "replied")
	t.eq(topic.maybe_settle(made), false)
end)

t.test("mute releases analysis lineage, absorbs silently and unmute requeues", function()
	local s = model()
	local made = add_topic(s, "m1")
	judged(made, "reply")
	made.analysis.session = "session"
	made.buckets["c1"].watermark = "m1"
	local target = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m1" })
	target.based_on_revision = 3
	made.buckets["c1"].unread_count = 2
	local before = made.revision
	local out: { any } = {}
	t.eq(topic.set_muted(s, made.id, true, out), true)
	local after_mute = made.revision
	t.eq(after_mute, before + 1)
	t.eq(made.disposition, "muted")
	t.eq(made.context_epoch, 1)
	t.eq(made.analysis.session, nil)
	t.eq(made.analysis.phase, "done")
	t.eq(made.buckets["c1"].watermark, nil)
	t.eq(target.based_on_revision, nil)
	t.eq(made.buckets["c1"].unread_count, 0)
	t.eq(#out, 1); t.eq(out[1].outcome, "muted")

	t.eq(topic.add_message(made, message("m2", { time = "2026-11-01 10:05" }), { trigger = true }), true)
	t.eq(made.revision, after_mute)
	t.eq(made.buckets["c1"].unread_count, 0)
	t.eq(made.analysis.phase, "done")
	t.eq(made.buckets["c1"].messages[2].id, "m2")

	t.eq(topic.set_muted(s, made.id, false, out), true)
	t.eq(made.disposition, nil)
	t.eq(made.context_epoch, 2)
	t.eq(made.analysis.phase, "queued")
	t.eq(made.analysis.session, nil)
	t.eq(made.buckets["c1"].watermark, nil)
	t.eq(topic.set_muted(s, made.id, false, out), false)
	t.eq(status.muted(made), false)
end)

t.test("muted topics persist a fixed expiry and auto-archive when due", function()
	local s = model()
	local made = add_topic(s, "m1")
	judged(made, "reply")
	local out: { any } = {}
	t.eq(topic.set_muted(s, made.id, true, out), true)
	local due = made.muted_until
	assert(due)
	t.eq(due, NOW + 14 * 86400)
	t.eq(made.disposition, "muted")
	t.eq(topic.add_message(made, message("m2", { time = "2026-11-01 10:05" })), true)
	t.eq(made.muted_until, due)
	t.eq(topic.expire_muted(s, due - 1), 0)
	t.eq(made.disposition, "muted")

	local loaded = snapshot.decode(snapshot.encode(s), s.cfg) :: Model
	local copy = loaded.topics[1]
	t.eq(copy.muted_until, due)
	t.eq(topic.expire_muted(loaded, due), 1)
	t.eq(copy.disposition, "archived")
	t.eq(copy.muted_until, nil)
	t.eq(status.settled(copy), true)

	local second = model()
	local open = add_topic(second, "m3")
	topic.set_muted(second, open.id, true, out)
	assert(open.muted_until)
	t.eq(topic.set_muted(second, open.id, false, out), true)
	t.eq(open.muted_until, nil)

	-- Reducer lifecycle expiry: init/tick/wake archive due topics.
	local third = model()
	third.loaded = true
	local due_topic = add_topic(third, "m4")
	topic.set_muted(third, due_topic.id, true, out)
	due_topic.muted_until = third.cfg.now - 1
	update.apply(third, { type = "init" })
	t.eq(due_topic.disposition, "archived")
	t.eq(due_topic.muted_until, nil)
end)

t.test("manual split moves evidence and targets and persists routing constraints", function()
	local s = model()
	local made = add_topic(s, "m1", { time = "2026-11-01 10:00", link = "l1" })
	topic.add_message(made, message("m2", { time = "2026-11-01 10:01", link = "l2", root_id = "root2" }), { trigger = true })
	topic.add_message(made, message("m3", { time = "2026-11-01 10:02", link = "l3" }), { trigger = true })
	judged(made, "reply")
	local first = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m1" })
	local second = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m2" })
	made.analysis.session = "session"
	made.buckets["c1"].watermark = "m3"
	local out: { any } = {}
	local split = topic.split(s, made.id, { "m2" }, out)
	assert(split)
	t.eq(#s.topics, 2)
	t.eq(s.topics[2].id, split.id)
	t.eq(#split.buckets["c1"].message_ids, 1)
	t.eq(split.buckets["c1"].message_ids[1], "m2")
	t.eq(#split.reply_targets, 1)
	t.eq(split.reply_targets[1].target_id, second.target_id)
	t.eq(#made.buckets["c1"].message_ids, 2)
	t.eq(#made.reply_targets, 1)
	t.eq(made.reply_targets[1].target_id, first.target_id)
	t.eq(made.context_epoch, 1)
	t.eq(split.context_epoch, 0)
	t.eq(made.analysis.session, nil)
	t.eq(made.buckets["c1"].watermark, nil)
	t.eq(made.analysis.phase, "queued")
	t.eq(s.split_constraints.pairs[1].a, made.id)
	t.eq(s.split_constraints.pairs[1].b, split.id)
	t.eq(s.split_constraints.thread_route_overrides["c1:root2"], split.id)
end)

t.test("split refuses empty, complete, settled and protected topics", function()
	local s = model()
	local made = add_topic(s, "m1")
	topic.add_message(made, message("m2", { time = "2026-11-01 10:01" }), { trigger = true })
	local out: { any } = {}
	t.eq(topic.split(s, made.id, {}, out), nil)
	t.eq(topic.split(s, made.id, { "m1", "m2" }, out), nil)
	t.eq(topic.split(s, made.id, { "missing" }, out), nil)
	made.disposition = "archived"
	t.eq(topic.split(s, made.id, { "m2" }, out), nil)
	made.disposition = nil
	made.bot_profile = "dedicated"
	t.eq(topic.split(s, made.id, { "m2" }, out), nil)
end)

t.test("manual merge unions evidence and targets, clears auto task and removes the source", function()
	local s = model()
	local dst = add_topic(s, "d1", { time = "2026-11-01 10:00", link = "ld1" })
	topic.add_message(dst, message("d2", { time = "2026-11-01 10:01", link = "ld2" }), { trigger = true })
	local src = add_topic(s, "s1", { time = "2026-11-01 10:02", link = "ls1", sender_id = "u2", sender = "乙" })
	src.buckets["c1"].messages[1].root_id = "root-s"
	dst.bot_profile, dst.auto_task = "dedicated", true
	judged(dst, "reply")
	local dtarget = topic.ensure_target(dst, { chat_id = "c1", chat_name = "群一", reply_to_id = "d1" })
	topic.ensure_target(src, { chat_id = "c1", chat_name = "群一", reply_to_id = "s1" })
	local out: { any } = {}
	t.eq(topic.merge_topics(s, src.id, dst.id, out), true)
	t.eq(#s.topics, 1)
	t.eq(s.topics[1].id, dst.id)
	t.eq(#dst.buckets["c1"].messages, 3)
	t.eq(#dst.reply_targets, 2)
	t.eq(dst.reply_targets[1].target_id, dtarget.target_id)
	t.eq(dst.reply_targets[2].target_id, "target-1-2")
	t.eq(dst.reply_targets[2].reply_to_id, "s1")
	t.eq(dst.auto_task, nil)
	t.eq(dst.context_epoch, 1)
	t.eq(s.split_constraints.thread_route_overrides["c1:root-s"], dst.id)
	t.eq(dst.signals.participants[2], "乙")
end)

t.test("merge refuses settled, task-bearing sources and protected pairs", function()
	local s = model()
	local dst = add_topic(s, "d1")
	local src = add_topic(s, "s1")
	local out: { any } = {}
	t.eq(topic.merge_topics(s, dst.id, dst.id, out), false)
	t.eq(topic.merge_topics(s, "missing", dst.id, out), false)
	src.disposition = "archived"
	t.eq(topic.merge_topics(s, src.id, dst.id, out), false)
	src.disposition = nil
	-- Any task history on the source is refused, even a finished round.
	src.task = { phase = "closed", new_messages = 0, request_id = 7 }
	t.eq(topic.merge_blocker(s, src.id, dst.id), "源 Topic 已有任务记录，请改为合并到它里面")
	t.eq(topic.merge_topics(s, src.id, dst.id, out), false)
	-- The task-owning topic is a valid destination.
	src.task = nil
	dst.task = { phase = "closed", new_messages = 0, request_id = 7 }
	t.eq(topic.merge_blocker(s, src.id, dst.id), nil)
	t.eq(topic.merge_topics(s, src.id, dst.id, out), true)
	assert(dst.task)
	t.eq(dst.task.request_id, 7)
end)

t.test("distinct protected bot topics and bot-to-ordinary merges are refused", function()
	local s = model()
	local bot_a = add_topic(s, "a1")
	local bot_b = add_topic(s, "b1")
	local plain = add_topic(s, "p1")
	bot_a.bot_profile, bot_b.bot_profile = "one", "two"
	local out: { any } = {}
	t.eq(topic.merge_blocker(s, bot_a.id, bot_b.id), "机器人 Topic 不能互相合并")
	t.eq(topic.merge_topics(s, bot_a.id, bot_b.id, out), false)
	t.eq(topic.merge_blocker(s, bot_a.id, plain.id), "机器人 Topic 不能并入普通 Topic")
	t.eq(topic.merge_topics(s, bot_a.id, plain.id, out), false)
	-- Ordinary evidence may still be merged into a protected destination.
	t.eq(topic.merge_topics(s, plain.id, bot_a.id, out), true)
	t.eq(bot_a.auto_task, nil)
end)

t.test("rules hide only when every bucket is blocked; AI gates on any bucket", function()
	local s = model()
	local seed: any = {
		title = "跨群", entities = {}, involvement = "direct",
		buckets = {
			{ chat_id = "c-open", chat_name = "开放", chat_type = "group", messages = { message("m1", { chat_id = "c-open", mention = true }) } },
			{ chat_id = "c-hidden", chat_name = "隐藏", chat_type = "group", messages = { message("m2", { chat_id = "c-hidden", mention = true }) } },
		},
	}
	local made = topic.new(s, seed, s.cfg.now)
	s.cfg.rules["c-hidden"] = { mode = "hide", name = "隐藏" }
	topic.apply_rules(s)
	t.eq(made.hidden, false)
	t.eq(made.no_agent, true)
	s.cfg.rules["c-open"] = { mode = "hide", name = "开放" }
	topic.apply_rules(s)
	t.eq(made.hidden, true)
	made.bot_profile = "dedicated"
	topic.apply_rules(s)
	t.eq(made.hidden, false)
	t.eq(made.no_agent, false)
	made.bot_profile = nil
	s.cfg.rules["c-hidden"] = nil
	s.cfg.rules["c-open"] = { mode = "manual", name = "开放" }
	topic.apply_rules(s)
	t.eq(made.hidden, false)
	t.eq(made.no_agent, true)
end)

t.test("unknown mute preference hides the chat only when hide_muted is on", function()
	local s = model()
	local made = add_topic(s, "m1", { mention = true })
	s.cfg.settings.hide_muted = true
	topic.apply_rules(s)
	t.eq(made.hidden, true)
	t.eq(made.no_agent, true)
	s.chat_settings = { c1 = { is_muted = false, is_mute_at_all = false } }
	topic.apply_rules(s)
	t.eq(made.hidden, false)
	t.eq(made.no_agent, false)
	s.cfg.rules["c1"] = { mode = "hide", name = "群一" }
	topic.apply_rules(s)
	t.eq(made.hidden, true)
	s.cfg.rules = {}
	s.cfg.settings.chat_scope = "all_unmuted"
	local ambient = topic.make(message("m2", { mention = false }), s.cfg.now)
	topic.apply_rules(s)
	t.eq(ambient.signals.mentions_me, false)
end)

t.test("real chunker pending reloads canonically and cluster.apply creates isolated topics", function()
	local s = model()
	s.fetch_gen = 1
	local meta1: any = { chat_id = "c1", chat_name = "群一", chat_type = "group", me = "me", mention = true, generation = s.cluster_gen }
	local meta2: any = { chat_id = "c2", chat_name = "群二", chat_type = "group", me = "me", mention = false, generation = s.cluster_gen }
	local first = chunker.clusters({ raw_message("c1m1", { mentions = { { id = "me" } } }) }, meta1)
	local second = chunker.clusters({ raw_message("c2m1") }, meta2)
	t.eq(#first, 1)
	t.eq(#second, 1)
	update.apply(s, { type = "fetch-page", gen = 1, pending = first, chat_id = "c1", watermark = "2026-11-01 10:00" })
	update.apply(s, { type = "fetch-page", gen = 1, pending = second, chat_id = "c2", watermark = "2026-11-01 10:00" })
	t.eq(count(s.pending_clusters), 2)
	assert(s.seen_message_ids.c1m1)

	-- Restart between collection and clustering.
	local loaded = snapshot.decode(snapshot.encode(s), s.cfg) :: Model
	t.eq(count(loaded.pending_clusters), 2)
	for _, cluster in loaded.pending_clusters do
		local message = cluster.messages[1]
		t.eq(message.sender_name ~= nil, true)
		t.eq(message.chat_id, cluster.chat_id)
		t.eq(message.chat_name, cluster.chat_name)
		t.eq(message.chat_type, cluster.chat_type)
		t.eq(message.images ~= nil, true)
		t.eq((message :: any).sender, nil)
	end

	-- A continued chain arrives as a delta for the same cluster on a later page.
	local meta1b: any = { chat_id = "c1", chat_name = "群一", chat_type = "group", me = "me", mention = true, generation = 1 }
	local delta = chunker.clusters({ raw_message("c1m2", { root_id = "c1m1", mentions = { { id = "me" } } }) }, meta1b, loaded.pending_clusters)
	loaded.fetch_gen = 1
	update.apply(loaded, { type = "fetch-page", gen = 1, pending = delta, chat_id = "c1", watermark = "2026-11-01 10:01" })
	local cid = "c1:c1m1"
	t.eq(#loaded.pending_clusters[cid].messages, 2)
	t.eq(loaded.pending_clusters[cid].generation, 1)
	t.eq(loaded.pending_clusters[cid].mention, true)

	-- Reload again, then run the real planner/validator.
	loaded = snapshot.decode(snapshot.encode(loaded), loaded.cfg) :: Model
	t.eq(loaded.pending_clusters[cid].generation, 1)
	t.eq(loaded.pending_clusters[cid].messages[1].sender_name ~= nil, true)
	local plan = cluster.next(loaded, loaded.cfg)
	assert(plan and plan.batch)
	local routes = {}
	for index, unit in plan.batch.units do
		table.insert(routes, {
			cluster_id = unit.cluster_id, action = "create",
			temp_id = "temp_" .. tostring(index), title = "事件 " .. tostring(index),
		})
	end
	local applied = cluster.apply(loaded, plan.batch, routes,
		{ new_topic = topic.new, cfg = loaded.cfg, now = loaded.cfg.now })
	t.eq(applied.ok, true)
	t.eq(#loaded.topics, 2)
	t.eq(next(loaded.pending_clusters), nil)
	for _, made in loaded.topics do
		t.eq(count(made.buckets), 1)
		t.eq(made.analysis.phase, "queued")
	end

	-- Runtime GC is cluster.prune, wired through a committed history page.
	loaded.fetch_gen = 1
	loaded.cfg.settings.lookback_days = 0
	update.apply(loaded, { type = "fetch-page", gen = 1, pending = {}, chat_id = "c1", watermark = "2026-11-02T00:00:00Z" })
	t.eq(loaded.seen_message_ids.c1m1, nil)
	assert(loaded.seen_message_ids.c2m1)
end)

t.test("queue uses newest evidence across chats before priority, unread or local updates", function()
	local s = model()
	local old = add_topic(s, "old", { time = "2026-11-01 08:00" })
	judged(old, "deep")
	old.is_read, old.updated_at = false, "2026-11-05 12:00"
	local latest = add_topic(s, "latest", { time = "2026-11-01 07:00" })
	topic.add_message(latest, message("later", { chat_id = "c2", time = "2026-11-02 09:00" }))
	judged(latest, "reply")
	latest.is_read = true
	local queue = views.visible(s.topics, { view = "pending" })
	t.eq(queue[1].id, latest.id)
	t.eq(queue[2].id, old.id)
end)

t.test("views keep one observed feed and filter involvement over every lifecycle", function()
	local s = model()
	local direct = add_topic(s, "d", { mention = true })
	local ambient = add_topic(s, "a", { mention = false })
	topic.add_message(direct, message("x", { chat_id = "c2", mention = true }), { trigger = true })
	local muted = add_topic(s, "m", { mention = true })
	muted.disposition = "muted"
	local pending = add_topic(s, "p", { mention = true })
	judged(pending, "reply")
	local self_target = topic.ensure_target(pending, { chat_id = "c1", chat_name = "群一", reply_to_id = "p" })

	local by_id: { [string]: views.Filter } = {}
	for _, filter in views.FILTERS do by_id[filter.id] = filter end
	t.eq(#views.FILTERS, 4)
	t.eq(views.FILTERS[1].id, "all"); t.eq(views.FILTERS[2].id, "mine")
	t.eq(views.FILTERS[3].id, "ambient"); t.eq(views.FILTERS[4].id, "cross")
	t.eq(by_id.all.holds(ambient), true)
	t.eq(by_id.mine.holds(ambient), false)
	t.eq(by_id.ambient.holds(ambient), true)
	t.eq(by_id.cross.holds(direct), true)
	t.eq(by_id.cross.holds(ambient), false)
	t.eq(#views.visible(s.topics, { view = "observed", filter = "mine" }), 3)
	t.eq(#views.visible(s.topics, { view = "observed", filter = "ambient" }), 1)
	local all = views.visible(s.topics, { view = "observed", filter = "all" })
	t.eq(#all, 4)
	t.eq(status.pending(muted), false)
	t.eq(status.needs_me(muted), false)
	local counts = views.counts(s.topics)
	t.eq(counts.observed, 4)
	t.eq(views.tab_name(s.topics, false, nil), "飞书｜观测4")
	t.eq(status.target_action(self_target).key, "copy")
end)

t.test("status target labels, next action and read state are topic-level", function()
	local s = model()
	local made = add_topic(s, "m1", { mention = true })
	judged(made, "reply")
	local target = topic.ensure_target(made, { chat_id = "c1", chat_name = "群一", reply_to_id = "m1" })
	t.eq(status.target_label(target), "待回复")
	t.eq(status.target_action(target).key, "copy")
	target.status = "handoff"
	t.eq(status.target_label(target), "待你发送")
	t.eq(status.target_action(target).key, "confirm-reply")
	target.status = "replied"
	t.eq(status.target_label(target), "已回复")
	t.eq(status.target_action(target).key, "none")
	t.eq(status.settled(made), true)
	target.status = nil
	t.eq(status.settled(made), false)
	t.eq(status.next_action(made).key, "copy")
	made.is_read = true
	t.eq(status.unread(made), false)
	made.is_read = false
	t.eq(status.unread(made), true)
	made.disposition = "muted"
	t.eq(status.unread(made), false)
	t.eq(status.next_action(made).key, "none")
	t.eq(status.next_action(made).label, "已静默")
end)

t.test("progress commits are append-only, ordered, idempotent and source-timed", function()
	local s = model()
	local made = add_topic(s, "m1", { time = "2026-11-01 10:00" })
	topic.add_message(made, message("m0", { time = "2026-11-01 09:59" }), { trigger = true })
	topic.add_message(made, message("m2", { time = "2026-11-01 10:01" }), { trigger = true })
	topic.add_message(made, message("m3", { time = "2026-11-01 10:02" }), { trigger = true })
	local first = { summary = "已复现", evidence = { { chat_id = "c1", message_id = "m1" } } }
	t.eq(topic.commit_progress(made, { first }), 1)
	assert(made.progress)
	t.eq(made.progress[1].at, "2026-11-01 10:00")
	-- A replay of the same summary and evidence is a no-op.
	t.eq(topic.commit_progress(made, { first }), 0)
	t.eq(#made.progress, 1)
	-- Evidence older than the last accepted change cannot rewrite it.
	t.eq(topic.commit_progress(made, {
		{ summary = "更早的记录", evidence = { { chat_id = "c1", message_id = "m0" } } },
	}), 0)
	t.eq(#made.progress, 1)
	-- Out-of-order entries in one call are sorted; a later contradiction appends
	-- without changing the accepted history.
	t.eq(topic.commit_progress(made, {
		{ summary = "错误率回升", evidence = { { chat_id = "c1", message_id = "m3" } } },
		{ summary = "已回滚", evidence = { { chat_id = "c1", message_id = "m2" } } },
	}), 2)
	t.eq(#made.progress, 3)
	t.eq(made.progress[1].summary, "已复现")
	t.eq(made.progress[2].summary, "已回滚")
	t.eq(made.progress[3].summary, "错误率回升")
	local current = topic.current_progress(made)
	assert(current)
	t.eq(current.summary, "错误率回升")
	-- Unsupported or deleted evidence drops the whole entry, never a fragment.
	t.eq(topic.commit_progress(made, {
		{ summary = "编造", evidence = { { chat_id = "c1", message_id = "missing" } } },
	}), 0)
	t.eq(topic.commit_progress(made, {
		{ summary = "半真", evidence = {
			{ chat_id = "c1", message_id = "m1" }, { chat_id = "c1", message_id = "missing" },
		} },
	}), 0)
	made.buckets["c1"].messages[1].deleted = true
	t.eq(topic.commit_progress(made, {
		{ summary = "已删除证据", evidence = { { chat_id = "c1", message_id = "m1" } } },
	}), 0)
	made.buckets["c1"].messages[1].deleted = false
	t.eq(#made.progress, 3)
end)

t.test("progress keeps only the newest bounded trail", function()
	local s = model()
	local made = add_topic(s, "m1", { time = "2026-11-01 10:00" })
	local entries = {}
	for index = 1, 40 do
		table.insert(entries, {
			summary = "变化" .. tostring(index),
			evidence = { { chat_id = "c1", message_id = "m1" } },
		})
	end
	t.eq(topic.commit_progress(made, entries), 40)
	assert(made.progress)
	t.eq(#made.progress, topic.MAX_PROGRESS)
	t.eq(made.progress[1].summary, "变化11")
	t.eq(made.progress[#made.progress].summary, "变化40")
end)

t.test("manual split drops mixed-evidence progress and moves fully supported entries", function()
	local s = model()
	local made = add_topic(s, "m1", { time = "2026-11-01 10:00" })
	topic.add_message(made, message("m2", { time = "2026-11-01 10:01" }), { trigger = true })
	made.progress = {
		{ summary = "只留原处", at = "2026-11-01 10:00", evidence = { { chat_id = "c1", message_id = "m1" } } },
		{ summary = "随消息移动", at = "2026-11-01 10:01", evidence = { { chat_id = "c1", message_id = "m2" } } },
		{ summary = "跨两条消息", at = "2026-11-01 10:01", evidence = {
			{ chat_id = "c1", message_id = "m1" }, { chat_id = "c1", message_id = "m2" },
		} },
	}
	local out: { any } = {}
	local split = topic.split(s, made.id, { "m2" }, out)
	assert(split)
	assert(made.progress)
	t.eq(#made.progress, 1)
	t.eq(made.progress[1].summary, "只留原处")
	assert(split.progress)
	t.eq(#split.progress, 1)
	t.eq(split.progress[1].summary, "随消息移动")
end)

t.test("merge unions progress chronologically and drops replays", function()
	local s = model()
	local dst = add_topic(s, "d1", { time = "2026-11-01 10:00" })
	local src = add_topic(s, "s1", { time = "2026-11-01 10:02" })
	dst.progress = { { summary = "甲", at = "2026-11-01 10:00", evidence = { { chat_id = "c1", message_id = "d1" } } } }
	src.progress = {
		{ summary = "乙", at = "2026-11-01 10:02", evidence = { { chat_id = "c1", message_id = "s1" } } },
		{ summary = "甲", at = "2026-11-01 10:00", evidence = { { chat_id = "c1", message_id = "d1" } } },
	}
	local out: { any } = {}
	t.eq(topic.merge_topics(s, src.id, dst.id, out), true)
	assert(dst.progress)
	t.eq(#dst.progress, 2)
	t.eq(dst.progress[1].summary, "甲")
	t.eq(dst.progress[2].summary, "乙")
end)

t.done()
