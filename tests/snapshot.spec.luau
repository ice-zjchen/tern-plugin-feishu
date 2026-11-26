--!strict
local t = require("./t")
local snapshot = require("../src/core/snapshot")
local types = require("../src/core/types")
local status = require("../src/core/status")
local topic = require("../src/core/topic")
local views = require("../src/core/views")

local function config(): types.Config
	return { settings = { agent_enabled = true, show_images = true }, rules = {}, stars = {}, now = 1794000000 }
end

-- Only synthetic data: never copy a user's queue into migration fixtures.
local function legacy_v1(id: string): any
	return {
		id = id, chat_id = "chat-example", chat = "Example group", chat_type = "group",
		name = "Example sender", sender_id = "sender-example", sender_type = "user",
		time = "2026-01-02 03:04", content = "Synthetic message", deleted = false,
		link = "https://example.invalid/message", mention = true, via = "@我", folded = { "older-example" },
		latest_id = id, is_read = false,
		agent = "done",
		analysis = {
			state = "reply", pri = "P1", summary = "Synthetic summary", why = "Synthetic reason",
			draft = "Synthetic draft", risk = "", task = { title = "Synthetic title", prompt = "Synthetic task" },
		},
		triage = "handoff", handoff_at = 100, spoken = "Synthetic reply",
		edited = "User reply", task_edited = "User task",
		revision = 0,
		session = "session-example", analyzed_through = "latest-example",
		backlog = true, force = true, settle_at = 999,
		talk = { { me = true, text = "User question" }, { text = "Agent answer" } },
		thread = { { id = "thread-example", sender = "Example", time = "2026-01-02 03:00", content = "Thread context", deleted = false } },
		thread_error = "Synthetic fetch error", reopened = "Synthetic follow-up",
		run = { steps = { { tool = "read", target = "synthetic.txt" } }, more_steps = 0, seconds = 2, cost = 0.1 },
	}
end

local function legacy_v3(id: string): any
	return {
		id = id, chat_id = "chat-three", chat = "Group three", chat_type = "group",
		name = "Third sender", sender_id = "sender-three", sender_type = "user",
		time = "2026-02-03 04:05", content = "Third message", deleted = false,
		link = "https://example.invalid/three", mention = true, via = "@我", folded = {},
		revision = 4, is_read = true,
		analysis = {
			phase = "done",
			judgment = {
				kind = "deep", pri = "P0", summary = "Third summary", why = "", draft = "", risk = "Publish",
				task = { title = "Third task", prompt = "Inspect", workspace = "/target" }, manual = false,
			},
			error = nil, session = "session-three", through = "through-three", settle_at = 50,
			backlog = false, force = true, run = { cwd = "/work" },
		},
		disposition = "archived",
		edits = { task = "Edited task", workspace = "/edited" },
		talk = {},
	}
end

local function restored(stored: any, cfg: types.Config?): types.Model
	local model = snapshot.decode(stored, cfg or config())
	assert(model)
	return model
end

local function migrated(stored: any): types.Topic
	return restored(stored).topics[1]
end

local function valid_message(id: string, chat_id: string): any
	return {
		id = id, sender = "Example sender", sender_id = "sender-example", sender_type = "user",
		time = "2026-01-02 03:04", content = "Synthetic message", deleted = false, mine = false,
		chat_id = chat_id, mention = true, trigger = true, link = "https://example.invalid/" .. id,
	}
end

local function valid_topic(id: string): any
	return {
		id = id, revision = 3, context_epoch = 2, title = "Synthetic topic",
		created_at = "2026-01-02 03:04", updated_at = "2026-01-02 03:05",
		buckets = {
			["chat-example"] = {
				chat_id = "chat-example", chat_name = "Example group", chat_type = "group",
				message_ids = { "message-one", "message-two" }, trigger_ids = { "message-two" },
				latest_time = "2026-01-02 03:05", latest_link = "https://example.invalid/two",
				unread_count = 1, watermark = "message-one",
				messages = { valid_message("message-one", "chat-example"), valid_message("message-two", "chat-example") },
			},
		},
		signals = {
			mentions_me = true, has_dm = false, has_bot_cmd = false, at_all = false, starred_count = 0,
			participants = { "Example sender" }, participant_ids = { "sender-example" }, entities = { "DOC-1" },
		},
		involvement = "direct",
		related_topics = { { id = "older-topic", title = "Older", settled_at = "2026-01-01 00:00", reason = "history" } },
		resolution_hint = "Someone may have answered",
		reply_targets = {
			{
				target_id = "target-1", chat_id = "chat-example", chat_name = "Example group",
				reply_to_id = "message-two", link = "https://example.invalid/two", draft = "Draft",
				edit = "Manual", cited_chat_ids = { "chat-example" }, status = "handoff", handoff_at = 10,
				spoken = "Maybe replied", based_on_revision = 2,
			},
		},
		analysis = {
			phase = "done",
			judgment = {
				kind = "reply", pri = "P1", summary = "Synthetic summary", why = "", draft = "Legacy draft", risk = "",
				task = { title = "Task", prompt = "Prompt", workspace = "/target" }, manual = false,
			},
			error = nil, session = "session-example", settle_at = 100, backlog = false, force = false, run = { cwd = "/work" },
		},
		disposition = "handoff",
		task = { phase = "working", result = nil, raw = nil, new_messages = 0, request_id = 7, revision = 2,
			workspace = "/target", default_workspace = "/default", task_text = "Task text", title = "Task", auto = false },
		edits = { task = "Edited task", workspace = "/edited" },
		task_workspace_unconfirmed = true,
		talk = { { me = true, text = "Question" } },
		is_read = false, reopened = "Follow-up", bot_profile = "dedicated", instruction = "Inspect", auto_task = true,
	}
end

local function packed(): any
	local model = restored({ version = 3, items = { legacy_v3("message-three") } })
	return snapshot.encode(model)
end

t.test("only an absent snapshot is no data", function()
	t.eq(snapshot.decode(nil, config()), nil)
	for _, value in { false, 0, "", {} } do
		t.errors(function() snapshot.decode(value, config()) end, "snapshot")
	end
	for _, version in { 0, 5, "4" } do
		t.errors(function() snapshot.decode({ version = version, topics = {} }, config()) end, "Unsupported inbox snapshot version")
	end
end)

t.test("empty models use the supplied config and fresh runtime defaults", function()
	local cfg = config()
	local first, second = snapshot.empty(cfg), snapshot.empty(cfg)
	t.eq(first.cfg, cfg)
	t.eq(first.view, "observed"); t.eq(first.filter, "all"); t.eq(first.thread_view, "chat"); t.eq(first.target, nil)
	t.eq(first.command, ""); t.eq(first.settings_cursor, "agent_enabled")
	t.eq(first.loaded, false); t.eq(first.loading, false); t.eq(first.loading_more, false); t.eq(first.gen, 0)
	t.eq(first.wake_at, nil); t.eq(first.talking, nil)
	t.eq(first.topics == second.topics, false)
	t.eq(first.images == second.images, false)
	t.eq(first.cursors == second.cursors, false)
	t.eq(first.pending_clusters == second.pending_clusters, false)
	t.eq(first.seen_message_ids == second.seen_message_ids, false)
	t.eq(first.split_constraints == second.split_constraints, false)
	t.eq(first.noise_receipts == second.noise_receipts, false)
	t.eq(first.bot_pending == second.bot_pending, false)
end)

t.test("v1 migrates one matter into one topic, one bucket and at most one target", function()
	local model = restored({ version = 1, items = { legacy_v1("message-example") } })
	local topic = model.topics[1]
	t.eq(#model.topics, 1)
	t.eq((topic :: any).items, nil)
	t.eq(topic.id, "message-example")
	t.eq(topic.revision, 0)
	t.eq(topic.context_epoch, 0)
	t.eq(topic.title, "Synthetic summary")
	t.eq(topic.created_at, "2026-01-02 03:04")
	t.eq(topic.updated_at, "2026-01-02 03:04")
	local bucket = topic.buckets["chat-example"]
	assert(bucket)
	t.eq(bucket.chat_name, "Example group")
	t.eq(bucket.chat_type, "group")
	t.eq(#bucket.message_ids, 2)
	t.eq(bucket.message_ids[1], "message-example")
	t.eq(bucket.message_ids[2], "older-example")
	t.eq(#bucket.trigger_ids, 2)
	t.eq(bucket.latest_time, "2026-01-02 03:04")
	t.eq(bucket.unread_count, 1)
	t.eq(bucket.watermark, "latest-example")
	t.eq(#bucket.messages, 2)
	t.eq(bucket.messages[1].id, "message-example")
	t.eq(bucket.messages[1].mention, true)
	t.eq(bucket.messages[1].trigger, true)
	t.eq(bucket.messages[2].id, "thread-example")
	t.eq(topic.signals.mentions_me, true)
	t.eq(topic.signals.has_dm, false)
	t.eq(topic.involvement, "direct")
	t.eq(topic.disposition, "handoff")
	t.eq(topic.analysis.phase, "done")
	t.eq(topic.analysis.session, "session-example")
	t.eq(topic.analysis.backlog, true)
	t.eq(topic.analysis.force, true)
	t.eq(topic.analysis.settle_at, 999)
	t.eq(topic.analysis.run.steps[1].tool, "read")
	t.eq(topic.edits.task, "User task")
	t.eq(topic.reopened, "Synthetic follow-up")
	t.eq(#topic.talk, 2)
	t.eq(topic.is_read, false)
	local target = topic.reply_targets[1]
	assert(target)
	t.eq(#topic.reply_targets, 1)
	t.eq(target.chat_id, "chat-example")
	t.eq(target.reply_to_id, "message-example")
	t.eq(target.link, "https://example.invalid/message")
	t.eq(target.draft, "Synthetic draft")
	t.eq(target.edit, "User reply")
	t.eq(target.status, "handoff")
	t.eq(target.handoff_at, 100)
	t.eq(target.spoken, "Synthetic reply")
	t.eq((target :: any).created_at, nil)
	t.eq((topic.analysis :: any).through, nil)
	t.eq((topic.buckets["chat-example"] :: any).thread, nil)
	t.eq((topic :: any).thread_error, nil)
end)

t.test("legacy Feishu topic-mode chats restore as group evidence through v4 reload", function()
	local old = legacy_v3("om_topic_group")
	old.chat_type = "topic"
	local model = restored(snapshot.encode(restored({ version = 3, items = { old } })))
	local item = model.topics[1]
	t.eq(item.id, old.id)
	t.eq(item.buckets[old.chat_id].chat_type, "group")
	t.eq(item.signals.has_dm, false)
end)

t.test("v3 analysis, task and disposition survive without rewriting history", function()
	local topic = migrated({ version = 3, items = { legacy_v3("message-three") } })
	t.eq(topic.id, "message-three")
	t.eq(topic.revision, 4)
	t.eq(topic.title, "Third summary")
	t.eq(topic.disposition, "archived")
	t.eq(status.settled(topic), true)
	t.eq(topic.analysis.phase, "done")
	t.eq(topic.analysis.session, "session-three")
	t.eq(topic.edits.task, "Edited task")
	t.eq(topic.edits.workspace, "/edited")
	t.eq(topic.buckets["chat-three"].watermark, "through-three")
	t.eq(topic.buckets["chat-three"].unread_count, 0)
	assert(topic.analysis.judgment)
	t.eq(topic.analysis.judgment.kind, "deep")
	t.eq(topic.analysis.judgment.task.workspace, "/target")
	assert(topic.analysis.judgment.risk == "Publish")
end)

t.test("v1 sent becomes replied and its undo migrates", function()
	local old = legacy_v1("message-example")
	old.triage = "sent"
	old.edited = nil
	local stored = { version = 1, items = { old }, undo = { kind = "triage", id = old.id, previous = "sent" } }
	local model = restored(stored)
	t.eq(model.topics[1].disposition, "replied")
	assert(model.undo and model.undo.kind == "triage")
	t.eq(model.undo.previous, "replied")
	t.eq(old.triage, "sent")
	t.eq(stored.undo.previous, "sent")
end)

t.test("running analysis restores failed and an interrupted conversation gets one notice", function()
	local old = legacy_v1("running-example")
	old.agent, old.session = "running", "session-example"
	local stored = { version = 1, items = { old }, interrupted_chat = old.id }
	local model = restored(stored)
	local topic = model.topics[1]
	t.eq(topic.analysis.phase, "failed")
	t.eq(topic.analysis.session, "session-example")
	t.eq(topic.analysis.gen, 0)
	t.eq(topic.analysis.reanalyze, false)
	t.eq(topic.analysis.error, "分析在重载时中断，未自动重试。按 r 手动重试。")
	t.eq(model.talking, nil)
	t.eq(#topic.talk, 3)
	t.eq(topic.talk[3].text, "对话在重载时中断，未自动续跑。请检查会话后重新发起。")
	t.eq(old.agent, "running")
	local again = restored(snapshot.encode(model))
	t.eq(again.topics[1].analysis.phase, "failed")
	t.eq(#again.topics[1].talk, 3)
end)

t.test("v1 undated context is discarded without discarding durable analysis", function()
	local old = legacy_v1("message-example")
	old.thread = { { id = "thread-example", sender = "Example", time = "03:00", content = "Undated context" } }
	old.session = "session-example"
	local topic = migrated({ version = 1, items = { old } })
	t.eq(topic.buckets["chat-example"].messages[1].id, "message-example")
	t.eq(#topic.buckets["chat-example"].messages, 1)
	t.eq(topic.analysis.session, "session-example")
	t.eq(old.thread[1].time, "03:00")
end)

t.test("v2 ambiguous Markdown routing is quarantined once", function()
	local old = legacy_v3("message-three")
	old.edits = { task = nil, workspace = nil }
	old.analysis.judgment.task.prompt = "执行 Workspace：/target\nInspect the change"
	old.analysis.judgment.task.workspace = nil
	local topic = migrated({ version = 2, items = { old } })
	t.eq(status.task_workspace(topic), "/target")
	t.eq(status.task_text(topic), "Inspect the change")
	topic.edits.task, topic.edits.workspace = "执行 Workspace：/not-a-route\nBusiness text", ""
	local current = restored(snapshot.encode(restored({ version = 3, items = { legacy_v3("message-three") } })))
	t.eq(status.task_workspace(current.topics[1]), "/edited")
	local old_saved = "执行 Workspace：/target\nInspect the change"
	t.eq(old.analysis.judgment.task.prompt, old_saved)
end)

t.test("v4 round-trips topics, reply targets, collection state and transient exclusions", function()
	local model = restored({ version = 3, items = { legacy_v3("message-three") } })
	local topic = model.topics[1]
	topic.context_epoch = 4
	topic.related_topics = { { id = "older", title = "Older", settled_at = "2026-01-01 00:00", reason = "history" } }
	topic.resolution_hint = "Maybe solved"
	topic.signals.entities = { "DOC-2" }
	topic.reply_targets = { valid_topic("message-three").reply_targets[1] }
	topic.talk = { { me = true, text = "Question" }, { text = "Answer" } }
	model.filter, model.thread_view, model.target = "mine", "timeline", "target-1"
	model.chat_watermarks = { ["chat-three"] = "2026-02-03 04:05" }
	model.chat_rotation = "page-token"
	model.topic_seq = 9
	model.pending_clusters = { ["c1:root"] = {
		cluster_id = "c1:root", chat_id = "chat-three", chat_name = "Group three", chat_type = "group",
		messages = { {
			id = "pending-one", chat_id = "chat-three", chat_name = "Group three", chat_type = "group",
			sender_id = "sender-example", sender_name = "Example", sender_type = "user",
			time = "2026-02-03 04:06", content = "Pending", mention = true, mine = false,
			deleted = false, at_all = false, starred = false, link = "https://example.invalid/p", images = { "img_1" },
		} },
		entities = { "PAY-1" }, root_id = "root", mention = true, generation = 3,
	} }
	model.split_constraints = {
		pairs = { { a = "topic-a", b = "topic-b", reason = "manual split" } },
		thread_route_overrides = { ["chat-three:root"] = "topic-a" },
	}
	model.seen_message_ids = { message = { chat_id = "chat-three", time = "2026-02-03 04:05" } }
	model.noise_receipts = { noise = "2026-02-03 04:04" }
	model.cluster_gen = 3
	model.cluster_request = { gen = 3 }
	model.drafting = { target = { gen = 1 } }
	model.bot_pending = { message = { instruction = "x" } }
	model.marked = { message = true }
	model.bot_seen = { ["dedicated:command"] = true }
	local encoded = snapshot.encode(model)
	t.eq(encoded.version, 4)
	t.eq(encoded.items, nil)
	t.eq(encoded.topics[1].context_epoch, 4)
	t.eq(encoded.pending_clusters["c1:root"].generation, 3)
	t.eq(encoded.split_constraints.pairs[1].a, "topic-a")
	t.eq(encoded.cluster_request, nil)
	t.eq(encoded.drafting, nil)
	t.eq(encoded.bot_pending, nil)
	t.eq(encoded.marked, nil)
	t.eq(encoded.topics[1].hidden, nil)
	t.eq(encoded.topics[1].analysis.gen, nil)
	t.eq(encoded.topics[1].analysis.reanalyze, nil)
	local config_after = config()
	config_after.settings.agent_enabled = false
	local loaded = restored(encoded, config_after)
	local copy = loaded.topics[1]
	t.eq(loaded.cfg, config_after)
	t.eq(loaded.filter, "mine")
	t.eq(loaded.thread_view, "timeline")
	-- Reply drafting and command input never resume on load: observation is read-only.
	t.eq(loaded.target, nil)
	t.eq(loaded.mode, nil)
	t.eq(loaded.command, "")
	t.eq(loaded.command_cursor, 0)
	t.eq(loaded.draft_cursor, 0)
	t.eq(loaded.chat_watermarks["chat-three"], "2026-02-03 04:05")
	t.eq(loaded.chat_rotation, "page-token")
	t.eq(loaded.topic_seq, 9)
	t.eq(loaded.pending_clusters["c1:root"].messages[1].link, "https://example.invalid/p")
	t.eq((loaded.pending_clusters["c1:root"].messages[1].images :: any)[1], "img_1")
	t.eq(loaded.split_constraints.thread_route_overrides["chat-three:root"], "topic-a")
	t.eq(loaded.seen_message_ids.message.chat_id, "chat-three")
	t.eq(loaded.noise_receipts.noise, "2026-02-03 04:04")
	t.eq(loaded.cluster_gen, 3)
	t.eq(loaded.cluster_request, nil)
	t.eq(loaded.marked, nil)
	t.eq(copy.context_epoch, 4)
	t.eq(copy.reply_targets[1].target_id, "target-1")
	t.eq(copy.reply_targets[1].edit, "Manual")
	t.eq(copy.analysis.gen, 0)
	t.eq(copy.analysis.reanalyze, false)
	t.eq(copy.hidden, false)
	t.eq(copy.no_agent, false)
	t.eq(copy.is_read, true)
	local head = copy.buckets["chat-three"].messages[1]
	t.eq(head.link, "https://example.invalid/three")
	t.eq(head.sender_type, "user")
	t.eq(head.at_all, false)
	t.eq(head.trigger, true)
	-- Detached copies: mutating the loaded model never changes the encoded input.
	copy.buckets["chat-three"].messages[1].content = "changed"
	t.eq(encoded.topics[1].buckets["chat-three"].messages[1].content, "Third message")
	loaded.pending_clusters["c1:root"].messages[1].content = "changed"
	t.eq(encoded.pending_clusters["c1:root"].messages[1].content, "Pending")
end)

t.test("v4 accepts the legacy forbid alias on read but writes pairs", function()
	local stored = packed()
	stored.topics = { valid_topic("topic-a") }
	stored.split_constraints = { forbid = { { a = "topic-a", b = "topic-b", reason = "old" } }, thread_route_overrides = {} }
	local loaded = restored(stored)
	t.eq(loaded.split_constraints.pairs[1].a, "topic-a")
	t.eq(snapshot.encode(loaded).split_constraints.forbid, nil)
	t.eq(snapshot.encode(loaded).split_constraints.pairs[1].b, "topic-b")
end)

t.test("schema errors identify invalid durable fields instead of returning an empty model", function()
	local base = function(): any
		local stored = {
			version = 4, topics = { valid_topic("topic-a") }, filter = "all", thread_view = "chat",
			chat_watermarks = {}, pending_clusters = {}, split_constraints = { pairs = {}, thread_route_overrides = {} },
			seen_message_ids = {}, noise_receipts = {}, cluster_gen = 0, topic_seq = 0,
		}
		return stored
	end
	local cases: { { path: string, corrupt: (any) -> () } } = {
		{ path = "topics", corrupt = function(s) s.topics = nil end },
		{ path = "topics", corrupt = function(s) s.topics = { [2] = s.topics[1] } end },
		{ path = "topics[1].id", corrupt = function(s) s.topics[1].id = "" end },
		{ path = "topics[1].id", corrupt = function(s) s.topics[1].id = "has space" end },
		{ path = "topics[2].id", corrupt = function(s) s.topics[2] = valid_topic("topic-a") end },
		{ path = "buckets", corrupt = function(s) s.topics[1].buckets = {} end },
		{ path = "buckets.chat-example.chat_id", corrupt = function(s) s.topics[1].buckets["chat-example"].chat_id = "other" end },
		{ path = "buckets.chat-example.message_ids", corrupt = function(s) s.topics[1].buckets["chat-example"].message_ids = {} end },
		{ path = "buckets.chat-example.chat_type", corrupt = function(s) s.topics[1].buckets["chat-example"].chat_type = "dm" end },
		{ path = "buckets.chat-example.messages[1].id", corrupt = function(s) s.topics[1].buckets["chat-example"].messages[1].id = "" end },
		{ path = "signals", corrupt = function(s) s.topics[1].signals = nil end },
		{ path = "involvement", corrupt = function(s) s.topics[1].involvement = "none" end },
		{ path = "disposition", corrupt = function(s) s.topics[1].disposition = "sent" end },
		{ path = "reply_targets[1].status", corrupt = function(s) s.topics[1].reply_targets[1].status = "waiting" end },
		{ path = "reply_targets[2].target_id", corrupt = function(s) table.insert(s.topics[1].reply_targets, s.topics[1].reply_targets[1]) end },
		{ path = "analysis.phase", corrupt = function(s) s.topics[1].analysis.phase = "unknown" end },
		{ path = "analysis.judgment.kind", corrupt = function(s) s.topics[1].analysis.judgment.kind = "unknown" end },
		{ path = "analysis.judgment.manual", corrupt = function(s) s.topics[1].analysis.judgment.manual = "false" end },
		{ path = "edits", corrupt = function(s) s.topics[1].edits = nil end },
		{ path = "edits.task", corrupt = function(s) s.topics[1].edits.task = 1 end },
		{ path = "is_read", corrupt = function(s) s.topics[1].is_read = "false" end },
		{ path = "filter", corrupt = function(s) s.filter = "direct" end },
		{ path = "thread_view", corrupt = function(s) s.thread_view = "bad" end },
		{ path = "chat_watermarks", corrupt = function(s) s.chat_watermarks = { chat = 1 } end },
		{ path = "chat_rotation", corrupt = function(s) s.chat_rotation = 1 end },
		{ path = "topic_seq", corrupt = function(s) s.topic_seq = -1 end },
		{ path = "pending_clusters.c1:root.cluster_id", corrupt = function(s)
			s.pending_clusters = { ["c1:root"] = { cluster_id = "other", chat_id = "chat", chat_name = "Chat", chat_type = "group",
				messages = { { id = "m", chat_id = "chat", chat_name = "Chat", chat_type = "group",
					sender_id = "u", sender_name = "S", sender_type = "user", time = "", content = "",
					mention = false, deleted = false, mine = false, at_all = false, images = {} } },
				entities = {}, mention = false, generation = 0 } }
		end },
		{ path = "pending_clusters.c1:root.messages", corrupt = function(s)
			s.pending_clusters = { ["c1:root"] = { cluster_id = "c1:root", chat_id = "chat", chat_name = "Chat", chat_type = "group",
				messages = {}, entities = {}, mention = false, generation = 0 } }
		end },
		{ path = "split_constraints.pairs[1]", corrupt = function(s) s.split_constraints.pairs = { { a = "x", b = "x" } } end },
		{ path = "split_constraints.thread_route_overrides", corrupt = function(s) s.split_constraints.thread_route_overrides = { key = 1 } end },
		{ path = "seen_message_ids", corrupt = function(s) s.seen_message_ids = { message = true } end },
		{ path = "noise_receipts", corrupt = function(s) s.noise_receipts = { noise = 1 } end },
		{ path = "settings_cursor", corrupt = function(s) s.settings_cursor = 1 end },
	}
	for _, case in cases do
		local stored = base()
		case.corrupt(stored)
		t.errors(function() snapshot.decode(stored, config()) end, case.path)
	end
end)

t.test("nonserializable and cyclic dynamic data are explicit errors", function()
	local model = restored({ version = 3, items = { legacy_v3("message-three") } })
	model.agenda = { callback = function() end }
	t.errors(function() snapshot.encode(model) end, "JSON data")
	local cycle: any = {}
	cycle.self = cycle
	local stored = packed()
	stored.agenda = cycle
	t.errors(function() snapshot.decode(stored, config()) end, "acyclic JSON data")
	local bad_seen = restored({ version = 3, items = { legacy_v3("message-three") } })
	bad_seen.seen_message_ids = { message = { chat_id = "chat", time = function() end } :: any }
	t.errors(function() snapshot.encode(bad_seen) end, "JSON data")
end)

t.test("progress round-trips only fully supported evidence and migration invents none", function()
	local model = restored({ version = 1, items = { legacy_v1("message-example") } })
	local topic = model.topics[1]
	t.eq(topic.progress, nil)
	topic.progress = { {
		summary = "已确认", at = "2026-01-02 03:10",
		evidence = { { chat_id = "chat-example", message_id = "message-example" } },
	} }
	local stored = snapshot.encode(model)
	t.eq(stored.topics[1].progress[1].summary, "已确认")
	local loaded = restored(stored)
	local loaded_progress = loaded.topics[1].progress
	assert(loaded_progress)
	t.eq(loaded_progress[1].summary, "已确认")
	t.eq(loaded_progress[1].at, "2026-01-02 03:04")
	t.eq(loaded_progress[1].evidence[1].message_id, "message-example")

	-- A v4 topic without progress loads with none.
	stored.topics[1].progress = nil
	t.eq(restored(stored).topics[1].progress, nil)
end)

t.test("progress with missing, partial or deleted evidence is dropped whole", function()
	local stored = packed()
	local path = stored.topics[1].buckets["chat-three"].message_ids[1]
	stored.topics[1].progress = { {
		summary = "只剩部分证据", at = "2026-02-03 04:05",
		evidence = {
			{ chat_id = "chat-three", message_id = path },
			{ chat_id = "chat-three", message_id = "missing-example" },
		},
	} }
	t.eq(restored(stored).topics[1].progress, nil)

	stored = packed()
	stored.topics[1].progress = { {
		summary = "已删除证据", at = "2026-02-03 04:05",
		evidence = { { chat_id = "chat-three", message_id = path } },
	} }
	stored.topics[1].buckets["chat-three"].messages[1].deleted = true
	t.eq(restored(stored).topics[1].progress, nil)
end)

t.test("stored progress is normalized to chronological order without replays", function()
	local stored = packed()
	local bucket = stored.topics[1].buckets["chat-three"]
	local early_id = bucket.message_ids[1]
	table.insert(bucket.message_ids, "later-example")
	table.insert(bucket.messages, {
		id = "later-example", sender = "Example", time = "2026-02-03 06:00", content = "Later",
		deleted = false, mine = false, chat_id = "chat-three",
	})
	local early = { { chat_id = "chat-three", message_id = early_id } }
	local late = { { chat_id = "chat-three", message_id = "later-example" } }
	stored.topics[1].progress = {
		{ summary = "较晚", at = "2026-02-03 06:00", evidence = late },
		{ summary = "较早", at = "2026-02-03 04:05", evidence = early },
		{ summary = "较晚", at = "2026-02-03 06:00", evidence = late },
	}
	local loaded = restored(stored)
	local trail = loaded.topics[1].progress
	assert(trail)
	t.eq(#trail, 2)
	t.eq(trail[1].summary, "较早")
	t.eq(trail[1].at, "2026-02-03 04:05")
	t.eq(trail[2].summary, "较晚")
	t.eq(trail[2].at, "2026-02-03 06:00")
end)

t.test("a removed settings cursor opens the first observer field read-only", function()
	local stored = packed()
	stored.settings_cursor = "thread_size"
	stored.field_cursor = 7
	stored.mode = "setting"
	stored.view = "doing"
	stored.target = "target-1"
	stored.command = "old command"
	stored.command_cursor = 4
	stored.draft_cursor = 3
	stored.view = "bot"
	local loaded = restored(stored)
	t.eq(loaded.settings_cursor, "agent_enabled")
	t.eq(loaded.field_cursor, 0)
	t.eq(loaded.mode, nil)
	t.eq(loaded.view, "observed")
	t.eq(loaded.target, nil)
	t.eq(loaded.command, "")
	t.eq(loaded.command_cursor, 0)
	t.eq(loaded.draft_cursor, 0)

	-- A still-valid cursor keeps its position.
	stored.settings_cursor = "chat_scope"
	stored.field_cursor = 2
	stored.mode = "setting"
	loaded = restored(stored)
	t.eq(loaded.settings_cursor, "chat_scope")
	t.eq(loaded.field_cursor, 2)
	t.eq(loaded.mode, "setting")
end)

t.test("shelf bookmarks and reader checkpoints round-trip and clamp", function()
	local stored = packed()
	local bucket = stored.topics[1].buckets["chat-three"]
	local early = bucket.message_ids[1]
	table.insert(bucket.message_ids, "progress-example")
	table.insert(bucket.messages, {
		id = "progress-example", sender = "Example", time = "2026-02-03 05:00", content = "Later",
		deleted = false, mine = false, chat_id = "chat-three",
	})
	stored.topics[1].progress = {
		{ summary = "较早", at = "2026-02-03 04:05",
			evidence = { { chat_id = "chat-three", message_id = early } }, seq = 2 },
		{ summary = "同刻", at = "2026-02-03 05:00",
			evidence = { { chat_id = "chat-three", message_id = "progress-example" } }, seq = 5 },
	}
	stored.topics[1].progress_seq = 7
	stored.topics[1].read_progress = 5
	stored.topics[1].followed = true
	stored.topics[1].shelved = "always"
	stored.shelf = "shelved"

	local loaded = restored(stored)
	local it = loaded.topics[1]
	t.eq(loaded.shelf, "shelved")
	t.eq(it.followed, true)
	t.eq(it.shelved, "always")
	t.eq(it.progress_seq, 7)
	t.eq(it.read_progress, 5)
	local trail = it.progress
	assert(trail)
	t.eq(#trail, 2)
	t.eq(trail[2].seq, 5)
	t.eq(views.has_new_progress(it), false)

	-- The progress expansion is handling state; it is never written.
	loaded.more_for = it.id
	local again = snapshot.encode(loaded)
	t.eq(again.more_for, nil)
	t.eq(again.shelf, "shelved")
	t.eq(again.topics[1].followed, true)
	t.eq(again.topics[1].shelved, "always")
	t.eq(again.topics[1].progress_seq, 7)
	t.eq(again.topics[1].read_progress, 5)
	t.eq(again.topics[1].progress[2].seq, 5)

	-- A checkpoint beyond the high-water mark is clamped, never trusted.
	stored.topics[1].read_progress = 99
	local clamped = restored(stored)
	t.eq(clamped.topics[1].read_progress, 7)
	-- A later accepted change (same source minute allowed) is real progress.
	t.eq(topic.commit_progress(clamped.topics[1], {
		{ summary = "后续", evidence = { { chat_id = "chat-three", message_id = "progress-example" } } },
	}), 1)
	t.eq(clamped.topics[1].progress_seq, 8)
	t.eq(views.has_new_progress(clamped.topics[1]), true)
	t.eq(clamped.topics[1].shelved, "always")
end)

t.test("a stored trail without a checkpoint loads read, not as an unread burst", function()
	local stored = packed()
	local bucket = stored.topics[1].buckets["chat-three"]
	local id = bucket.message_ids[1]
	stored.topics[1].progress = {
		{ summary = "已有进展", at = "2026-02-03 04:05",
			evidence = { { chat_id = "chat-three", message_id = id } } },
	}
	stored.topics[1].progress_seq = nil
	stored.topics[1].read_progress = nil
	-- A legacy unread hint never turns the stored trail into a new-progress burst.
	stored.topics[1].is_read = false
	local loaded = restored(stored)
	local it = loaded.topics[1]
	local trail = it.progress
	assert(trail)
	t.eq(#trail, 1)
	t.eq(trail[1].seq, 1)
	t.eq(it.progress_seq, 1)
	t.eq(it.read_progress, 1)
	t.eq(views.has_new_progress(it), false)
	-- The baseline is the stored trail; only a later accepted change wakes.
	t.eq(topic.commit_progress(it, {
		{ summary = "新进展", evidence = { { chat_id = "chat-three", message_id = id } } },
	}), 1)
	t.eq(it.progress_seq, 2)
	t.eq(views.has_new_progress(it), true)
end)

t.test("shelf validation is stable and an absent shelf defaults to all", function()
	local stored = packed()
	stored.shelf = nil
	t.eq(restored(stored).shelf, "all")
	-- Unsupported shelf names are refused, never silently widened.
	for _, bad in { "later", "全部", 1 } do
		stored.shelf = bad
		t.errors(function() snapshot.decode(stored, config()) end, "shelf")
	end
	-- An unknown stored collapse is refused as well.
	stored.shelf = "all"
	stored.topics[1].shelved = "forever"
	t.errors(function() snapshot.decode(stored, config()) end, "shelved")
	stored.topics[1].shelved = nil

	-- A saved bookmark never returns a blocked topic to any shelf.
	stored.shelf = "following"
	local loaded = restored(stored)
	local it = loaded.topics[1]
	it.hidden, it.followed = true, true
	t.eq(#views.visible(loaded.topics, { view = "observed", filter = "all", shelf = "following" }), 0)
	t.eq(#views.visible(loaded.topics, { view = "observed", filter = "all", shelf = "all" }), 0)
	t.eq(views.shelf_counts(loaded.topics, { view = "observed", filter = "all" }).following, 0)
end)

t.done()
