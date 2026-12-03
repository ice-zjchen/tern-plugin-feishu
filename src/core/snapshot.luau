--!strict
-- The durable workbench format (v4: Topic). Migration and validation are pure:
-- restoring never starts work, reads settings, downloads images, or changes the
-- input. v1/v2/v3 matters migrate losslessly to one-bucket topics without
-- reopening settled history.
local types = require("./types")
local schema = require("../shared/schema")
local task_rules = require("./task")
local topic_lib = require("./topic")
local views = require("./views")
local chunker = require("./chunker")

type Model = types.Model
type Topic = types.Topic
type ChatBucket = types.ChatBucket
type ReplyTarget = types.ReplyTarget
type Config = types.Config
type ThreadMessage = types.ThreadMessage
type ProgressEntry = types.ProgressEntry
type CheckedMessage = types.CheckedMessage

local snapshot = {}
local ANALYSIS_INTERRUPTED = "分析在重载时中断，未自动重试。按 r 手动重试。"
local CHAT_INTERRUPTED = "对话在重载时中断，未自动续跑。请检查会话后重新发起。"
local BOT_VIA = "@机器人"

local function invalid(path: string, expected: string): never
	error("Invalid inbox snapshot at " .. path .. ": expected " .. expected, 0)
end

local function object(value: any, path: string): any
	if type(value) ~= "table" then
		invalid(path, "table")
	end
	return value
end

local function array(value: any, path: string): any
	object(value, path)
	local count = 0
	for key in value do
		if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
			invalid(path, "dense array")
		end
		count += 1
	end
	for i = 1, count do
		if value[i] == nil then
			invalid(path, "dense array")
		end
	end
	return value
end

local function string_value(value: any, path: string, fallback: string?): string
	if value == nil and fallback ~= nil then
		return fallback
	elseif type(value) ~= "string" then
		invalid(path, "string")
	end
	return value
end

local function optional_string(value: any, path: string): string?
	return if value == nil then nil else string_value(value, path)
end

-- A persisted identity: nonempty and free of whitespace/control characters.
-- Protocol-safe linkability is checked separately by topic.linkable_id.
local function identity(value: any, path: string): string
	local id = string_value(value, path)
	if id == "" or string.find(id, "[%s%c]") then
		invalid(path, "nonempty identity without whitespace or control characters")
	end
	return id
end

local function boolean_value(value: any, path: string, fallback: boolean?): boolean
	if value == nil and fallback ~= nil then
		return fallback
	elseif type(value) ~= "boolean" then
		invalid(path, "boolean")
	end
	return value
end

local function optional_boolean(value: any, path: string): boolean?
	return if value == nil then nil else boolean_value(value, path)
end

local function number_value(value: any, path: string): number
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		invalid(path, "finite number")
	end
	return value
end

local function optional_number(value: any, path: string): number?
	return if value == nil then nil else number_value(value, path)
end

local function count_value(value: any, path: string, fallback: number?): number
	local n = if value == nil and fallback ~= nil then fallback else number_value(value, path)
	if n < 0 or n % 1 ~= 0 then
		invalid(path, "nonnegative integer")
	end
	return n
end

local function optional_count(value: any, path: string): number?
	return if value == nil then nil else count_value(value, path)
end

local function choice(value: any, path: string, choices: { string }, fallback: string?): any
	local s = string_value(value, path, fallback)
	if not table.find(choices, s) then
		invalid(path, table.concat(choices, " | "))
	end
	return s
end

-- Dynamic service payloads (agenda, notification preferences and run metadata)
-- are JSON data too, never shared mutable references or executable handles.
local function copy_data(value: any, path: string, visiting: { [any]: boolean }?): any
	local kind = type(value)
	if value == nil or kind == "string" or kind == "boolean" then
		return value
	elseif kind == "number" then
		return number_value(value, path)
	elseif kind ~= "table" then
		invalid(path, "JSON data")
	end
	local seen = visiting or {}
	if seen[value] then
		invalid(path, "acyclic JSON data")
	end
	seen[value] = true
	local copied = {}
	local numeric, named = 0, 0
	for key, child in value do
		if type(key) == "number" and key >= 1 and key % 1 == 0 then
			numeric += 1
		elseif type(key) == "string" then
			named += 1
		else
			invalid(path, "string keys or dense array")
		end
		copied[key] = copy_data(child, path .. "." .. tostring(key), seen)
	end
	if numeric > 0 then
		if named > 0 then
			invalid(path, "object or dense array, not both")
		end
		array(copied, path)
	end
	seen[value] = nil
	return copied
end

local function string_array(value: any, path: string): { string }
	local out = {}
	for i, raw in array(value or {}, path) do
		table.insert(out, string_value(raw, path .. "[" .. tostring(i) .. "]"))
	end
	return out
end

local function identity_array(value: any, path: string): { string }
	local out, seen = {}, {}
	for i, raw in array(value or {}, path) do
		local id = identity(raw, path .. "[" .. tostring(i) .. "]")
		if not seen[id] then
			seen[id] = true
			table.insert(out, id)
		end
	end
	return out
end

-- Whether a stored snapshot predates the P0 observation workbench. Versions 1-3
-- are always legacy; a v4 snapshot written before P0 lacks the explicit
-- `onboarding_done` marker. New v4 snapshots always write that marker (false
-- before onboarding, true after), so absence is unambiguous. This is the same
-- predicate the service uses for the one-time migration backup and for telling
-- runtime to preserve legacy `mentions_only` scope semantics.
function snapshot.pre_p0(value: any): boolean
	if type(value) ~= "table" then
		return false
	end
	local version = value.version
	if version == 1 or version == 2 or version == 3 then
		return true
	end
	return version == 4 and value.onboarding_done == nil
end

function snapshot.empty(cfg: Config): Model
	return {
		cfg = cfg, topics = {}, view = "observed", filter = "all", shelf = "all", thread_view = "chat",
		command = "", command_cursor = 0, draft_cursor = 0,
		settings_cursor = schema.FIELDS[1].id, field_cursor = 0,
		log = {}, loading = false, loading_more = false,
		backlog_marked = false, cursors = {}, images = {}, gen = 0, loaded = false,
		chat_watermarks = {}, chat_rotation = nil, topic_seq = 0, pending_clusters = {},
		split_constraints = { pairs = {}, thread_route_overrides = {} },
		seen_message_ids = {}, noise_receipts = {}, cluster_gen = 0, cluster_request = nil, drafting = {}, bot_pending = {},
		-- A new install has not chosen its sources yet; older snapshots migrate as done.
		onboarding_done = false,
		-- Transient review state; deliberately absent from encode/decode.
		review_gen = 0, review_requests = {}, review_bodies = {},
	}
end

local function read_judgment(value: any, path: string, legacy: boolean, old_workspace: boolean): types.Judgment?
	if value == nil then
		return nil
	end
	local j = object(value, path)
	local task = object(if legacy and j.task == nil then {} else j.task, path .. ".task")
	local fallback = if legacy then "" else nil
	local targets: { types.ReplyTargetHint }? = nil
	if j.targets ~= nil then
		targets = {}
		for i, raw in array(j.targets, path .. ".targets") do
			local p = path .. ".targets[" .. tostring(i) .. "]"
			local hint = object(raw, p)
			table.insert(targets :: { types.ReplyTargetHint }, {
				chat_id = string_value(hint.chat_id, p .. ".chat_id", fallback),
				reply_to_id = string_value(hint.reply_to_id, p .. ".reply_to_id", fallback),
				why = string_value(hint.why, p .. ".why", fallback),
			})
		end
	end
	return {
		kind = choice(if legacy then j.state else j.kind, path .. ".kind", { "fyi", "reply", "deep" }),
		pri = choice(j.pri, path .. ".pri", { "P0", "P1", "P2", "P3" }),
		summary = string_value(j.summary, path .. ".summary", fallback),
		why = string_value(j.why, path .. ".why", fallback),
		draft = string_value(j.draft, path .. ".draft", fallback),
		risk = string_value(j.risk, path .. ".risk", fallback),
		task = {
			title = string_value(task.title, path .. ".task.title", fallback),
			prompt = string_value(task.prompt, path .. ".task.prompt", fallback),
			workspace = string_value(task.workspace, path .. ".task.workspace", if old_workspace then "" else nil),
		},
		manual = boolean_value(j.manual, path .. ".manual", if legacy then false else nil),
		targets = targets,
	}
end

local function disposition(value: any, path: string, legacy: boolean): types.Disposition?
	if value == nil then
		return nil
	end
	return choice(if legacy and value == "sent" then "replied" else value,
		path, { "handoff", "snoozed", "doing", "archived", "replied", "muted" })
end

local function read_shelved(value: any, path: string): types.Shelved?
	if value == nil then
		return nil
	end
	return choice(value, path, { "until_progress", "always" }) :: types.Shelved
end

local function read_message(value: any, path: string, legacy: boolean): ThreadMessage
	local message = object(value, path)
	return {
		id = identity(message.id, path .. ".id"),
		sender = string_value(message.sender, path .. ".sender"),
		time = string_value(message.time, path .. ".time"),
		content = string_value(message.content, path .. ".content"),
		deleted = boolean_value(message.deleted, path .. ".deleted", if legacy then false else nil),
		mine = boolean_value(message.mine, path .. ".mine", if legacy then false else nil),
		chat_id = optional_string(message.chat_id, path .. ".chat_id"),
		sender_id = optional_string(message.sender_id, path .. ".sender_id"),
		sender_type = if message.sender_type == nil then nil else choice(message.sender_type, path .. ".sender_type", { "user", "bot", "unknown" }),
		mention = optional_boolean(message.mention, path .. ".mention"),
		trigger = optional_boolean(message.trigger, path .. ".trigger"),
		at_all = optional_boolean(message.at_all, path .. ".at_all"),
		starred = optional_boolean(message.starred, path .. ".starred"),
		link = optional_string(message.link, path .. ".link"),
		images = if message.images == nil then nil else string_array(message.images, path .. ".images"),
		root_id = optional_string(message.root_id, path .. ".root_id"),
		parent_id = optional_string(message.parent_id, path .. ".parent_id"),
	}
end

local function read_thread(value: any, path: string, legacy: boolean): { ThreadMessage }
	if value == nil then
		return {}
	end
	local thread, seen = {}, {}
	local undated = false
	for i, raw in array(value, path) do
		local message = read_message(raw, path .. "[" .. tostring(i) .. "]", legacy)
		undated = undated or (legacy and string.match(message.time, "^%d%d:%d%d$") ~= nil)
		if not seen[message.id] then
			seen[message.id] = true
			table.insert(thread, message)
		end
	end
	-- Old HH:MM-only context has no trustworthy date. Runtime may fetch it when
	-- explicitly requested, just as the old restore did; it is not fetched here.
	return if undated then {} else thread
end

local function read_bucket(value: any, path: string, key: string?): ChatBucket
	local bucket = object(value, path)
	local chat_id = identity(if key ~= nil then key else bucket.chat_id, path .. ".chat_id")
	if key ~= nil and bucket.chat_id ~= nil and identity(bucket.chat_id, path .. ".chat_id") ~= key then
		invalid(path .. ".chat_id", "the bucket key")
	end
	local ids = identity_array(bucket.message_ids, path .. ".message_ids")
	local messages = read_thread(bucket.messages, path .. ".messages", false)
	if #ids == 0 then
		invalid(path .. ".message_ids", "at least one message id")
	end
	return {
		chat_id = chat_id,
		chat_name = string_value(bucket.chat_name, path .. ".chat_name"),
		chat_type = choice(bucket.chat_type, path .. ".chat_type", { "group", "p2p" }),
		message_ids = ids,
		trigger_ids = identity_array(bucket.trigger_ids, path .. ".trigger_ids"),
		latest_time = string_value(bucket.latest_time, path .. ".latest_time"),
		latest_link = optional_string(bucket.latest_link, path .. ".latest_link"),
		unread_count = count_value(bucket.unread_count, path .. ".unread_count", 0),
		watermark = optional_string(bucket.watermark, path .. ".watermark"),
		messages = messages,
	}
end

local function read_signals(value: any, path: string): types.TopicSignals
	local s = object(value, path)
	return {
		mentions_me = boolean_value(s.mentions_me, path .. ".mentions_me", false),
		has_dm = boolean_value(s.has_dm, path .. ".has_dm", false),
		has_bot_cmd = boolean_value(s.has_bot_cmd, path .. ".has_bot_cmd", false),
		at_all = boolean_value(s.at_all, path .. ".at_all", false),
		starred_count = count_value(s.starred_count, path .. ".starred_count", 0),
		participants = string_array(s.participants, path .. ".participants"),
		participant_ids = string_array(s.participant_ids, path .. ".participant_ids"),
		entities = string_array(s.entities, path .. ".entities"),
	}
end

local function read_related(value: any, path: string): { types.RelatedTopic }
	local out = {}
	for i, raw in array(value or {}, path) do
		local p = path .. "[" .. tostring(i) .. "]"
		local item = object(raw, p)
		table.insert(out, {
			id = identity(item.id, p .. ".id"),
			title = string_value(item.title, p .. ".title"),
			settled_at = string_value(item.settled_at, p .. ".settled_at"),
			reason = string_value(item.reason, p .. ".reason"),
		})
	end
	return out
end

local function read_target(value: any, path: string): ReplyTarget
	local t = object(value, path)
	local status = if t.status == nil then nil else choice(t.status, path .. ".status", { "handoff", "replied", "dismissed" })
	return {
		target_id = identity(t.target_id, path .. ".target_id"),
		chat_id = identity(t.chat_id, path .. ".chat_id"),
		chat_name = string_value(t.chat_name, path .. ".chat_name"),
		reply_to_id = identity(t.reply_to_id, path .. ".reply_to_id"),
		link = optional_string(t.link, path .. ".link"),
		draft = string_value(t.draft, path .. ".draft", ""),
		edit = optional_string(t.edit, path .. ".edit"),
		cited_chat_ids = identity_array(t.cited_chat_ids, path .. ".cited_chat_ids"),
		status = status,
		handoff_at = optional_number(t.handoff_at, path .. ".handoff_at"),
		spoken = optional_string(t.spoken, path .. ".spoken"),
		based_on_revision = optional_number(t.based_on_revision, path .. ".based_on_revision"),
	}
end

local function read_targets(value: any, path: string): { ReplyTarget }
	local out, seen = {}, {}
	for i, raw in array(value or {}, path) do
		local target = read_target(raw, path .. "[" .. tostring(i) .. "]")
		if seen[target.target_id] then
			invalid(path .. "[" .. tostring(i) .. "].target_id", "unique target id")
		end
		seen[target.target_id] = true
		table.insert(out, target)
	end
	return out
end

local function read_task(value: any, path: string): types.Task?
	if value == nil then
		return nil
	end
	local task = object(value, path)
	return {
		phase = choice(task.phase, path .. ".phase", { "starting", "working", "waiting", "done", "closed" }),
		result = optional_string(task.result, path .. ".result"),
		raw = optional_string(task.raw, path .. ".raw"),
		new_messages = count_value(task.new_messages, path .. ".new_messages"),
		request_id = optional_number(task.request_id, path .. ".request_id"),
		revision = optional_number(task.revision, path .. ".revision"),
		workspace = optional_string(task.workspace, path .. ".workspace"),
		default_workspace = optional_string(task.default_workspace, path .. ".default_workspace"),
		task_text = optional_string(task.task_text, path .. ".task_text"),
		title = optional_string(task.title, path .. ".title"),
		auto = optional_boolean(task.auto, path .. ".auto"),
	}
end

local function read_talk(value: any, path: string): { types.Talk }
	local talk = {}
	for i, raw in array(value or {}, path) do
		local p = path .. "[" .. tostring(i) .. "]"
		local entry = object(raw, p)
		table.insert(talk, { text = string_value(entry.text, p .. ".text"), me = optional_boolean(entry.me, p .. ".me") })
	end
	return talk
end

local function read_analysis(value: any, path: string, legacy: boolean, old_workspace: boolean): types.Analysis
	local a = if legacy then value else object(value, path)
	local phase = choice(if legacy then a.agent else a.phase, path .. ".phase",
		{ "queued", "running", "failed", "done" }, if legacy then (if a.analysis then "done" else "queued") else nil)
	local interrupted = phase == "running"
	local analysis_error = optional_string(if legacy then a.agent_error else a.error, path .. ".error")
	return {
		phase = if interrupted then "failed" else phase, gen = 0,
		judgment = read_judgment(if legacy then a.analysis else a.judgment, path .. ".judgment", legacy, old_workspace),
		error = if interrupted then ANALYSIS_INTERRUPTED else analysis_error,
		session = optional_string(a.session, path .. ".session"),
		settle_at = optional_number(a.settle_at, path .. ".settle_at"),
		backlog = boolean_value(a.backlog, path .. ".backlog", if legacy then false else nil),
		force = boolean_value(a.force, path .. ".force", if legacy then false else nil),
		reanalyze = false, run = copy_data(a.run, path .. ".run"),
	}
end

-- One historical Matter becomes one single-bucket Topic and at most one reply
-- target. Ids, revision, analysis, disposition, task, edits, talk, bot profile
-- and linked records are preserved; nothing reopens or rewrites history.
local function migrate_item(item: any, path: string, version: number): any
	local legacy = version == 1
	local old_workspace = version < 3
	local o = object(item, path)
	local fallback = if legacy then "" else nil
	local id = identity(o.id, path .. ".id")
	local revision = count_value(o.revision, path .. ".revision", if legacy then 0 else nil)
	local chat_id = string_value(o.chat_id, path .. ".chat_id", fallback)
	local chat = string_value(o.chat, path .. ".chat", fallback)
	-- Feishu's topic-mode chats are groups, not private conversations.
	local chat_type = choice(if o.chat_type == "topic" then "group" else o.chat_type,
		path .. ".chat_type", { "group", "p2p" }, if legacy then "group" else nil)
	local name = string_value(o.name, path .. ".name", "未知发送者")
	local sender_id = string_value(o.sender_id, path .. ".sender_id", fallback)
	local time = string_value(o.time, path .. ".time", fallback)
	local content = string_value(o.content, path .. ".content", fallback)
	local link = optional_string(o.link, path .. ".link")
	local mention = boolean_value(o.mention, path .. ".mention", if legacy then false else nil)
	local via = string_value(o.via, path .. ".via", if legacy then "群聊" else nil)
	local is_read = optional_boolean(o.is_read, path .. ".is_read")
	local analysis = read_analysis(if legacy then o else object(o.analysis, path .. ".analysis"), path .. ".analysis", legacy, old_workspace)
	local disposition_value = disposition(if legacy then o.triage else o.disposition, path .. ".disposition", legacy)
	local edits = if legacy then { reply = o.edited, task = o.task_edited } else object(o.edits, path .. ".edits")
	local raw_task = if legacy then
		(if o.triage == "doing" or o.task_state ~= nil or o.result ~= nil or o.task_raw ~= nil or o.task_new ~= nil then
			{ phase = if o.task_state == nil then "closed" else o.task_state, result = o.result, raw = o.task_raw,
				new_messages = if o.task_new == nil then 0 else o.task_new }
		else nil)
	else o.task
	local task = if raw_task == nil then nil else read_task(raw_task, path .. ".task")
	local folded = identity_array(o.folded, path .. ".folded")
	local ids, seen = {}, {}
	local function add_id(value: string)
		if not seen[value] then seen[value] = true; table.insert(ids, value) end
	end
	add_id(id)
	for _, folded_id in folded do add_id(folded_id) end

	local messages = read_thread(o.thread, path .. ".thread", legacy)
	local has_head = false
	for _, message in messages do has_head = has_head or message.id == id end
	if not has_head then
		local sender_kind: "user" | "bot" | "unknown" =
			if o.sender_type == "bot" or o.sender_type == "app" then "bot"
			elseif o.sender_type == "user" then "user"
			else "unknown"
		table.insert(messages, 1, {
			id = id, sender = name, time = time, content = content,
			deleted = boolean_value(o.deleted, path .. ".deleted", if legacy then false else nil),
			mine = false, chat_id = if chat_id ~= "" then chat_id else nil,
			sender_id = if sender_id ~= "" then sender_id else nil,
			sender_type = sender_kind,
			mention = mention, trigger = true, at_all = via == "@所有人", link = link,
		})
	end
	local participants, participant_ids, seen_name, seen_sender = {}, {}, {}, {}
	local function add_participant(who: string)
		if who == "" or seen_name[who] then return end
		seen_name[who] = true
		table.insert(participants, who)
	end
	local function add_sender(who: string)
		if who == "" or seen_sender[who] then return end
		seen_sender[who] = true
		table.insert(participant_ids, who)
	end
	add_participant(name)
	add_sender(sender_id)
	for _, message in messages do add_participant(message.sender); add_sender(message.sender_id or "") end

	local targets: { any } = {}
	local j = analysis.judgment
	local old_reply = optional_string(edits.reply, path .. ".edits.reply")
	local should_target = chat_id ~= "" and (j ~= nil or old_reply ~= nil or disposition_value == "handoff"
		or disposition_value == "replied" or o.handoff_at ~= nil or o.spoken ~= nil)
	if should_target then
		table.insert(targets, {
			target_id = "target:" .. chat_id .. ":" .. identity(o.latest_id or id, path .. ".latest_id"),
			chat_id = chat_id,
			chat_name = if chat_type == "p2p" then name else chat,
			reply_to_id = identity(o.latest_id or id, path .. ".latest_id"),
			link = link,
			draft = if j then j.draft else "",
			edit = old_reply,
			cited_chat_ids = {},
			status = if disposition_value == "handoff" then "handoff" elseif disposition_value == "replied" then "replied" else nil,
			handoff_at = optional_number(o.handoff_at, path .. ".handoff_at"),
			spoken = optional_string(o.spoken, path .. ".spoken"),
			based_on_revision = revision,
		})
	end
	local signal_mentions = mention or via == "@我"
	local bot_profile = optional_string(o.bot_profile, path .. ".bot_profile")
	local title = if j and j.summary ~= "" then j.summary else if content ~= "" then content else id
	local t: any = {
		id = id, revision = revision, context_epoch = 0, title = title,
		created_at = time, updated_at = time,
		buckets = { [chat_id] = {
			chat_id = chat_id,
			chat_name = if chat_type == "p2p" then name else chat,
			chat_type = chat_type,
			message_ids = ids,
			trigger_ids = ids,
			latest_time = time,
			latest_link = link,
			unread_count = if is_read == false then 1 else 0,
			watermark = analysis.session ~= nil and (optional_string(o.analyzed_through, path .. ".through")
				or optional_string(o.analysis and o.analysis.through, path .. ".analysis.through")) or nil,
			messages = messages,
		} },
		signals = {
			mentions_me = signal_mentions,
			has_dm = chat_type == "p2p",
			has_bot_cmd = bot_profile ~= nil or via == BOT_VIA,
			at_all = via == "@所有人",
			starred_count = if string.sub(via, 1, 2) == "★ " then 1 else 0,
			participants = participants,
			participant_ids = participant_ids,
			entities = {},
		},
		involvement = if signal_mentions or chat_type == "p2p" or bot_profile ~= nil or via == BOT_VIA
			or string.sub(via, 1, 2) == "★ " then "direct" else "ambient",
		related_topics = {},
		resolution_hint = nil,
		reply_targets = targets,
		progress_seq = 0, read_progress = 0,
		analysis = analysis,
		disposition = disposition_value,
		task = task,
		edits = {
			task = optional_string(edits.task, path .. ".edits.task"),
			workspace = optional_string(edits.workspace, path .. ".edits.workspace"),
		},
		task_workspace_unconfirmed = optional_boolean(o.task_workspace_unconfirmed, path .. ".task_workspace_unconfirmed"),
		talk = read_talk(o.talk, path .. ".talk"),
		is_read = is_read,
		reopened = optional_string(o.reopened, path .. ".reopened"),
		bot_profile = bot_profile,
		instruction = optional_string(o.instruction, path .. ".instruction"),
		auto_task = optional_boolean(o.auto_task, path .. ".auto_task"),
		hidden = false, no_agent = false,
	}
	if old_workspace then
		-- Historical routing is interpreted once, never by execution or model-output consumers.
		local function migrate(body: string): (string, string, boolean)
			local first, rest = string.match(body, "^([^\n]*)\n?(.*)$")
			local workspace = first and string.match(first, "^执行 Workspace：%s*(.-)%s*$")
			if workspace and workspace ~= "" and task_rules.valid_workspace(workspace) then return rest or "", workspace, false end
			local unsafe = first ~= nil and (string.match(first, "^执行 Workspace：") ~= nil or string.match(first, "^附加仓库：") ~= nil)
			return if unsafe then rest or "" else body, "", unsafe
		end
		if j then
			local body, workspace, unsafe = migrate(j.task.prompt)
			j.task.prompt, j.task.workspace = body, workspace
			t.task_workspace_unconfirmed = unsafe or nil
		end
		if t.edits.task then
			local body, workspace, unsafe = migrate(t.edits.task)
			t.edits.task, t.edits.workspace = body, workspace
			t.task_workspace_unconfirmed = unsafe or nil
		end
	end
	return t
end

local function read_progress(value: any, path: string, present: { [string]: { [string]: boolean } }): { ProgressEntry }?
	if value == nil then
		return nil
	end
	local out: { ProgressEntry } = {}
	for i, raw in array(value, path) do
		local p = path .. "[" .. tostring(i) .. "]"
		local entry = object(raw, p)
		local summary = string_value(entry.summary, p .. ".summary")
		if summary == "" then
			invalid(p .. ".summary", "nonempty summary")
		end
		local at = string_value(entry.at, p .. ".at")
		if at == "" then
			invalid(p .. ".at", "nonempty source time")
		end
		local evidence: { types.ProgressEvidence } = {}
		local supported = true
		for j, pair_raw in array(entry.evidence, p .. ".evidence") do
			local pp = p .. ".evidence[" .. tostring(j) .. "]"
			local pair = object(pair_raw, pp)
			local chat_id = identity(pair.chat_id, pp .. ".chat_id")
			local message_id = identity(pair.message_id, pp .. ".message_id")
			-- A partially surviving claim may no longer support its summary, so
			-- the entry is dropped whole rather than narrowed.
			if present[chat_id] == nil or not present[chat_id][message_id] then
				supported = false
			else
				table.insert(evidence, { chat_id = chat_id, message_id = message_id })
			end
		end
		if supported and #evidence > 0 then
			table.insert(out, {
				summary = summary, at = at, evidence = evidence,
				seq = optional_count(entry.seq, p .. ".seq"),
			})
		end
	end
	return if #out > 0 then out else nil
end

local function read_checked(value: any, path: string): { CheckedMessage }?
	if value == nil then return nil end
	local out: { CheckedMessage } = {}
	local seen: { [string]: boolean } = {}
	for i, raw in array(value, path) do
		local p = path .. "[" .. tostring(i) .. "]"
		local entry = object(raw, p)
		local id = identity(entry.id, p .. ".id")
		if not seen[id] then
			seen[id] = true
			table.insert(out, {
				id = id,
				chat_id = identity(entry.chat_id, p .. ".chat_id"),
				chat_name = string_value(entry.chat_name, p .. ".chat_name", ""),
				time = string_value(entry.time, p .. ".time", ""),
				link = optional_string(entry.link, p .. ".link"),
				sender_name = optional_string(entry.sender_name, p .. ".sender_name"),
				judged_at = number_value(entry.judged_at, p .. ".judged_at"),
			})
		end
	end
	return out
end

local function read_topic(value: any, path: string): Topic
	local t = object(value, path)
	local buckets: { [string]: ChatBucket } = {}
	local present: { [string]: { [string]: boolean } } = {}
	local bucket_count = 0
	for key, raw in object(t.buckets, path .. ".buckets") do
		local chat_id = identity(key, path .. ".buckets key")
		local bucket = read_bucket(raw, path .. ".buckets." .. chat_id, chat_id)
		buckets[chat_id] = bucket
		local ids: { [string]: boolean } = {}
		for _, id in bucket.message_ids do ids[id] = true end
		for _, message in bucket.messages do
			ids[message.id] = if message.deleted == true then nil else true
		end
		present[chat_id] = ids
		bucket_count += 1
	end
	if bucket_count == 0 then
		invalid(path .. ".buckets", "at least one chat bucket")
	end
	local edits = object(t.edits, path .. ".edits")
	local topic: Topic = {
		id = identity(t.id, path .. ".id"),
		revision = count_value(t.revision, path .. ".revision"),
		context_epoch = count_value(t.context_epoch, path .. ".context_epoch", 0),
		title = string_value(t.title, path .. ".title"),
		created_at = string_value(t.created_at, path .. ".created_at", ""),
		updated_at = string_value(t.updated_at, path .. ".updated_at", ""),
		buckets = buckets,
		signals = read_signals(t.signals, path .. ".signals"),
		involvement = choice(t.involvement, path .. ".involvement", { "direct", "ambient" }, "ambient"),
		related_topics = read_related(t.related_topics, path .. ".related_topics"),
		progress = read_progress(t.progress, path .. ".progress", present),
		checked = read_checked(t.checked, path .. ".checked"),
		followed = optional_boolean(t.followed, path .. ".followed"),
		shelved = read_shelved(t.shelved, path .. ".shelved"),
		resolution_hint = optional_string(t.resolution_hint, path .. ".resolution_hint"),
		reply_targets = read_targets(t.reply_targets, path .. ".reply_targets"),
		analysis = read_analysis(t.analysis, path .. ".analysis", false, false),
		disposition = disposition(t.disposition, path .. ".disposition", false),
		task = read_task(t.task, path .. ".task"),
		muted_until = optional_number(t.muted_until, path .. ".muted_until"),
		edits = {
			task = optional_string(edits.task, path .. ".edits.task"),
			workspace = optional_string(edits.workspace, path .. ".edits.workspace"),
		},
		task_workspace_unconfirmed = optional_boolean(t.task_workspace_unconfirmed, path .. ".task_workspace_unconfirmed"),
		talk = read_talk(t.talk, path .. ".talk"),
		is_read = optional_boolean(t.is_read, path .. ".is_read"),
		reopened = optional_string(t.reopened, path .. ".reopened"),
		bot_profile = optional_string(t.bot_profile, path .. ".bot_profile"),
		instruction = optional_string(t.instruction, path .. ".instruction"),
		auto_task = optional_boolean(t.auto_task, path .. ".auto_task"),
		hidden = false, no_agent = false,
	}
	-- De-duplicates replays, restores chronology and enforces that every entry is
	-- still fully supported by this topic's own evidence.
	topic_lib.normalize_progress(topic)
	-- The high-water mark never goes backwards: trimming may hide older entries,
	-- but their acceptance identity stays meaningful for the reader checkpoint.
	local high = math.max(topic_lib.latest_progress_seq(topic), count_value(t.progress_seq, path .. ".progress_seq", 0))
	topic.progress_seq = high
	-- A snapshot without a checkpoint treats everything it holds as read: loading
	-- never manufactures an unread burst for prior topics.
	local seen = optional_count(t.read_progress, path .. ".read_progress")
	topic.read_progress = if seen == nil then topic_lib.latest_progress_seq(topic) else math.min(seen, high)
	topic.dormant_at = optional_string(t.dormant_at, path .. ".dormant_at")
	topic.observation_stopped = optional_boolean(t.observation_stopped, path .. ".observation_stopped")
	if t.category ~= nil then
		topic.category = choice(t.category, path .. ".category", views.CATEGORY_IDS) :: types.TopicCategory
	end
	if t.pending_reeval ~= nil then
		local reeval: { [string]: string } = {}
		for cid, mid in object(t.pending_reeval, path .. ".pending_reeval") do
			reeval[identity(cid, path .. ".pending_reeval key")] = identity(mid, path .. ".pending_reeval." .. tostring(cid))
		end
		if next(reeval) ~= nil then topic.pending_reeval = reeval end
	end
	return topic
end

local function read_cluster_message(value: any, path: string): types.ClusterMessage
	local m = object(value, path)
	array(m.images, path .. ".images")
	return {
		id = identity(m.id, path .. ".id"),
		chat_id = identity(m.chat_id, path .. ".chat_id"),
		chat_name = string_value(m.chat_name, path .. ".chat_name"),
		chat_type = choice(m.chat_type, path .. ".chat_type", { "group", "p2p" }),
		sender_id = string_value(m.sender_id, path .. ".sender_id"),
		sender_name = string_value(m.sender_name, path .. ".sender_name"),
		sender_type = choice(m.sender_type, path .. ".sender_type", { "user", "bot", "unknown" }),
		time = string_value(m.time, path .. ".time"),
		content = string_value(m.content, path .. ".content"),
		mention = boolean_value(m.mention, path .. ".mention"),
		deleted = boolean_value(m.deleted, path .. ".deleted"),
		mine = boolean_value(m.mine, path .. ".mine"),
		at_all = boolean_value(m.at_all, path .. ".at_all"),
		starred = optional_boolean(m.starred, path .. ".starred"),
		root_id = optional_string(m.root_id, path .. ".root_id"),
		parent_id = optional_string(m.parent_id, path .. ".parent_id"),
		link = optional_string(m.link, path .. ".link"),
		images = string_array(m.images, path .. ".images"),
	}
end

local function read_cluster(value: any, path: string): types.MessageCluster
	local c = object(value, path)
	local cluster_chat = identity(c.chat_id, path .. ".chat_id")
	local cluster_name = string_value(c.chat_name, path .. ".chat_name")
	local cluster_type = choice(c.chat_type, path .. ".chat_type", { "group", "p2p" })
	local messages = {}
	for i, raw in array(c.messages, path .. ".messages") do
		local message = read_cluster_message(raw, path .. ".messages[" .. tostring(i) .. "]")
		-- Names are mutable display metadata: replies fetched after a rename
		-- may carry a different name within the same durable reply chain.
		if message.chat_id ~= cluster_chat or message.chat_type ~= cluster_type then
			invalid(path .. ".messages[" .. tostring(i) .. "]", "the cluster's chat identity")
		end
		table.insert(messages, message)
	end
	if #messages == 0 then
		invalid(path .. ".messages", "at least one message")
	end
	array(c.entities, path .. ".entities")
	local readonly_context: { types.ClusterMessage }? = nil
	if c.readonly_context ~= nil then
		readonly_context = {}
		for i, raw in array(c.readonly_context, path .. ".readonly_context") do
			table.insert(readonly_context :: { types.ClusterMessage }, read_cluster_message(raw, path .. ".readonly_context[" .. tostring(i) .. "]"))
		end
	end
	return {
		cluster_id = identity(c.cluster_id, path .. ".cluster_id"),
		chat_id = cluster_chat,
		chat_name = cluster_name,
		chat_type = cluster_type,
		messages = messages,
		entities = string_array(c.entities, path .. ".entities"),
		root_id = optional_string(c.root_id, path .. ".root_id"),
		mention = boolean_value(c.mention, path .. ".mention"),
		generation = count_value(c.generation, path .. ".generation"),
		readonly_context = readonly_context,
		pinned_topic_id = optional_string(c.pinned_topic_id, path .. ".pinned_topic_id"),
		correction_id = optional_string(c.correction_id, path .. ".correction_id"),
		last_scheduled_at = optional_number(c.last_scheduled_at, path .. ".last_scheduled_at"),
	}
end

local function read_pending(value: any, path: string): { [string]: types.MessageCluster }
	local clusters: { [string]: types.MessageCluster } = {}
	for key, raw in object(value or {}, path) do
		local cluster = read_cluster(raw, path .. "." .. tostring(key))
		if cluster.cluster_id ~= key then
			invalid(path .. "." .. tostring(key) .. ".cluster_id", "the pending-cluster key")
		end
		clusters[cluster.cluster_id] = cluster
	end
	return clusters
end

-- Parked service retries keep candidate cards, evidence boundaries and routing
-- constraints frozen. Bodies already live in pending_clusters; reference them
-- by ID and version, so a growing thread is not silently added to the retry.
local function encode_retry(batch: any): any
	if not batch then return nil end
	local stored = table.clone(batch)
	stored.units = {}
	for _, unit in batch.units do
		local header = table.clone(unit)
		header.messages, header.readonly_context = nil, nil
		table.insert(stored.units, header)
	end
	return copy_data(stored, "cluster_retry_batch")
end

local function decode_retry(raw: any, pending: { [string]: types.MessageCluster }): any
	if raw == nil then return nil end
	local path = "cluster_retry_batch"
	local batch = copy_data(object(raw, path), path)
	local keys = object(batch.frozen_keys, path .. ".frozen_keys")
	object(batch.snapshot, path .. ".snapshot")
	object(batch.allowed_by_unit, path .. ".allowed_by_unit")
	local units = array(batch.units, path .. ".units")
	local keep = 0
	for _, unit in units do
		local id = identity(unit.cluster_id, path .. ".cluster_id")
		local source = pending[id]
		local mids = string_array(unit.message_ids, path .. ".message_ids")
		local messages = {}
		if source and source.chat_id == unit.chat_id then
			local by_id: { [string]: types.ClusterMessage } = {}
			for _, msg in source.messages do by_id[msg.id] = msg end
			for _, mid in mids do
				local msg = by_id[mid]
				if not msg then break end
				table.insert(messages, msg)
			end
		end
		if source and #messages == #mids and #messages > 0 and chunker.frozen_key(messages) == keys[id] then
			unit.messages, unit.readonly_context = messages, source.readonly_context
			keep += 1
			units[keep] = unit
		else
			keys[id], batch.allowed_by_unit[id], batch.forced[id] = nil, nil, nil
		end
	end
	for i = #units, keep + 1, -1 do units[i] = nil end
	return if keep > 0 then batch else nil
end

local function read_constraints(value: any, path: string): types.SplitConstraints
	if value == nil then
		return { pairs = {}, thread_route_overrides = {} }
	end
	local c = object(value, path)
	local pairs = {}
	for i, raw in array(c.pairs or c.forbid or {}, path .. ".pairs") do
		local p = path .. ".pairs[" .. tostring(i) .. "]"
		local pair = object(raw, p)
		local a, b = identity(pair.a, p .. ".a"), identity(pair.b, p .. ".b")
		if a == b then invalid(p, "two different topic ids") end
		table.insert(pairs, { a = a, b = b, reason = optional_string(pair.reason, p .. ".reason") })
	end
	local overrides: { [string]: string } = {}
	for key, raw in object(c.thread_route_overrides or {}, path .. ".thread_route_overrides") do
		overrides[identity(key, path .. ".thread_route_overrides key")] = identity(raw, path .. ".thread_route_overrides." .. tostring(key))
	end
	return { pairs = pairs, thread_route_overrides = overrides }
end

local function read_seen(value: any, path: string): { [string]: types.SeenMessage }
	local seen: { [string]: types.SeenMessage } = {}
	for id, raw in object(value or {}, path) do
		local p = path .. "." .. tostring(id)
		local entry = object(raw, p)
		seen[identity(id, path .. " key")] = {
			chat_id = identity(entry.chat_id, p .. ".chat_id"),
			time = string_value(entry.time, p .. ".time"),
		}
	end
	return seen
end

local function read_watermarks(value: any, path: string): { [string]: string }
	local out: { [string]: string } = {}
	for chat_id, boundary in object(value or {}, path) do
		out[identity(chat_id, path .. " key")] = string_value(boundary, path .. "." .. tostring(chat_id))
	end
	return out
end

local function read_undo(value: any, legacy: boolean): types.Undo?
	if value == nil then
		return nil
	end
	local undo = object(value, "undo")
	local kind = choice(undo.kind, "undo.kind", { "triage", "rule" })
	local id = identity(undo.id, "undo.id")
	if kind == "triage" then
		return { kind = "triage", id = id, previous = disposition(undo.previous, "undo.previous", legacy) }
	end
	local previous = nil
	if undo.previous ~= nil then
		local rule = object(undo.previous, "undo.previous")
		previous = { mode = string_value(rule.mode, "undo.previous.mode"), name = string_value(rule.name, "undo.previous.name") }
	end
	return { kind = "rule", id = id, chat_id = identity(undo.chat_id, "undo.chat_id"), previous = previous }
end

function snapshot.decode(value: any, cfg: Config): Model?
	if value == nil then
		return nil
	end
	local stored = object(value, "root")
	local version = stored.version
	if version ~= 1 and version ~= 2 and version ~= 3 and version ~= 4 then
		error("Unsupported inbox snapshot version: " .. tostring(version), 0)
	end
	local legacy = version < 4
	local model = snapshot.empty(cfg)
	local seen_topics: { [string]: boolean } = {}
	if legacy then
		for i, raw in array(stored.items, "items") do
			local topic = migrate_item(raw, "items[" .. tostring(i) .. "]", version) :: Topic
			if seen_topics[topic.id] then
				invalid("items[" .. tostring(i) .. "].id", "unique nonempty message id")
			end
			seen_topics[topic.id] = true
			table.insert(model.topics, topic)
		end
	else
		for i, raw in array(stored.topics, "topics") do
			local topic = read_topic(raw, "topics[" .. tostring(i) .. "]")
			if seen_topics[topic.id] then
				invalid("topics[" .. tostring(i) .. "].id", "unique topic id")
			end
			seen_topics[topic.id] = true
			table.insert(model.topics, topic)
		end
		model.chat_watermarks = read_watermarks(stored.chat_watermarks, "chat_watermarks")
		model.chat_rotation = optional_string(stored.chat_rotation, "chat_rotation")
		model.topic_seq = count_value(stored.topic_seq, "topic_seq", 0)
		model.pending_clusters = read_pending(stored.pending_clusters, "pending_clusters")
		model.split_constraints = read_constraints(stored.split_constraints, "split_constraints")
		model.seen_message_ids = read_seen(stored.seen_message_ids, "seen_message_ids")
		if stored.noise_receipts ~= nil then
			for id, raw in object(stored.noise_receipts, "noise_receipts") do
				local key = identity(id, "noise_receipts key")
				if type(raw) == "string" then
					model.noise_receipts[key] = raw
				elseif type(raw) == "table" then
					local p = "noise_receipts." .. key
					model.noise_receipts[key] = {
						id = identity(raw.id or key, p .. ".id"),
						chat_id = identity(raw.chat_id, p .. ".chat_id"),
						chat_name = optional_string(raw.chat_name, p .. ".chat_name"),
						chat_type = optional_string(raw.chat_type, p .. ".chat_type"),
						time = string_value(raw.time, p .. ".time"),
						judged_at = optional_number(raw.judged_at, p .. ".judged_at") or 0,
						link = optional_string(raw.link, p .. ".link"),
						sender_name = optional_string(raw.sender_name, p .. ".sender_name"),
						reason = optional_string(raw.reason, p .. ".reason"),
					}
				else
					invalid("noise_receipts." .. key, "string or noise receipt")
				end
			end
		end
		model.cluster_gen = count_value(stored.cluster_gen, "cluster_gen", 0)
		if stored.source_coverage ~= nil then
			local coverage: { [string]: types.SourceCoverage } = {}
			for cid, raw in object(stored.source_coverage, "source_coverage") do
				local key = identity(cid, "source_coverage key")
				local p = "source_coverage." .. key
				local entry = object(raw, p)
				coverage[key] = {
					chat_id = identity(entry.chat_id or key, p .. ".chat_id"),
					chat_name = optional_string(entry.chat_name, p .. ".chat_name"),
					start = optional_string(entry.start, p .. ".start"),
					watermark = optional_string(entry.watermark, p .. ".watermark"),
					error = optional_string(entry.error, p .. ".error"),
					last_error_at = optional_number(entry.last_error_at, p .. ".last_error_at"),
					stopped = optional_boolean(entry.stopped, p .. ".stopped"),
				}
			end
			model.source_coverage = coverage
		end
		model.last_cluster_at = optional_number(stored.last_cluster_at, "last_cluster_at")
		model.cluster_fail_streak = optional_count(stored.cluster_fail_streak, "cluster_fail_streak")
		model.cluster_auth_paused = optional_string(stored.cluster_auth_paused, "cluster_auth_paused")
		model.cluster_backoff_until = optional_number(stored.cluster_backoff_until, "cluster_backoff_until")
		model.cluster_backoff_step = optional_count(stored.cluster_backoff_step, "cluster_backoff_step")
		model.cluster_retry_batch = decode_retry(stored.cluster_retry_batch, model.pending_clusters)
		if stored.unit_failures ~= nil then
			local fails: { [string]: types.UnitFailure } = {}
			for cid, raw in object(stored.unit_failures, "unit_failures") do
				local key = identity(cid, "unit_failures key")
				local p = "unit_failures." .. key
				local entry = object(raw, p)
				fails[key] = {
					frozen_key = string_value(entry.frozen_key, p .. ".frozen_key"),
					count = count_value(entry.count, p .. ".count"),
					reason = optional_string(entry.reason, p .. ".reason"),
				}
			end
			model.unit_failures = fails
		end
		if stored.quarantined ~= nil then
			local qmap: { [string]: types.QuarantinedUnit } = {}
			for cid, raw in object(stored.quarantined, "quarantined") do
				local key = identity(cid, "quarantined key")
				local p = "quarantined." .. key
				local entry = object(raw, p)
				qmap[key] = {
					id = identity(entry.id or key, p .. ".id"),
					unit = read_cluster(entry.unit, p .. ".unit"),
					reason = string_value(entry.reason, p .. ".reason"),
					failures = count_value(entry.failures, p .. ".failures"),
					failed_at = number_value(entry.failed_at, p .. ".failed_at"),
					frozen_key = string_value(entry.frozen_key, p .. ".frozen_key"),
					topic_id = optional_string(entry.topic_id, p .. ".topic_id"),
				}
			end
			model.quarantined = qmap
		end
		if stored.corrections ~= nil then
			local list: { types.CorrectionReceipt } = {}
			for i, raw in array(stored.corrections, "corrections") do
				local p = "corrections[" .. tostring(i) .. "]"
				local entry = object(raw, p)
				table.insert(list, {
					id = identity(entry.id, p .. ".id"),
					message_id = identity(entry.message_id, p .. ".message_id"),
					chat_id = identity(entry.chat_id, p .. ".chat_id"),
					from_state = choice(entry.from_state, p .. ".from_state", { "noise", "unchanged" }) :: "noise" | "unchanged",
					original_topic_id = optional_string(entry.original_topic_id, p .. ".original_topic_id"),
					target_topic_id = identity(entry.target_topic_id, p .. ".target_topic_id"),
					corrected_at = number_value(entry.corrected_at, p .. ".corrected_at"),
					reeval_status = choice(entry.reeval_status, p .. ".reeval_status", { "pending", "done", "missing_body" }) :: "pending" | "done" | "missing_body",
					reeval_error = optional_string(entry.reeval_error, p .. ".reeval_error"),
				})
			end
			model.corrections = list
		end
		model.correction_seq = optional_count(stored.correction_seq, "correction_seq")
	end
	-- Pre-P0 snapshots already have a chosen scope: never show first-open
	-- onboarding, even when the legacy snapshot happens to be empty.
	if snapshot.pre_p0(stored) then
		model.onboarding_done = true
	else
		model.onboarding_done = boolean_value(stored.onboarding_done, "onboarding_done", false)
	end
	model.loaded = true
	model.me = optional_string(stored.me, "me")
	-- Historical snapshots named a stage or a bot slice; observation has one
	-- durable view now. Bot provenance stays on topics for command processing.
	local stored_view = string_value(stored.view, "view", "observed")
	model.view = "observed"
	local filter = if legacy then
		(if stored.source == "mention" or stored.source == "dm" then "mine" else "all")
	else
		choice(stored.filter, "filter", { "all", "mine", "ambient", "cross" }, "all")
	model.filter = filter
	-- The reader shelf is a list preference, never a scope: a saved bookmark
	-- cannot make a hidden or blocked topic observable again.
	model.shelf = choice(stored.shelf, "shelf", views.SHELVES, "all")
	if stored.category ~= nil then
		model.category = choice(stored.category, "category", { "all", "decision", "customer", "oncall", "delivery", "issue", "intel" }, "all")
	else
		model.category = "all"
	end
	model.thread_view = choice(stored.thread_view, "thread_view", { "chat", "timeline" }, "chat")
	-- Reply drafts, command input and target selection are transient editing
	-- state. Loading never resumes them: the observation pane opens read-only.
	model.target = nil
	model.person = optional_string(stored.person, "person")
	model.selected = optional_string(stored.selected, "selected")
	if stored_view == "settings" then
		model.page = "settings"
	elseif stored.page ~= nil then
		local page = choice(stored.page, "page", { "settings", "history" })
		model.page = if page == "settings" then "settings" else nil
	end
	if stored.mode ~= nil then
		local mode = choice(stored.mode, "mode", { "draft", "command", "setting" })
		model.mode = if mode == "setting" then "setting" else nil
	end
	model.command, model.command_cursor, model.draft_cursor = "", 0, 0
	-- A removed settings field must not strand the caret: fall back to the first
	-- observer setting and leave edit mode.
	local stored_cursor = optional_string(stored.settings_cursor, "settings_cursor")
	if stored_cursor == nil or not schema.known(stored_cursor) then
		model.settings_cursor, model.field_cursor, model.mode = schema.FIELDS[1].id, 0, nil
	else
		model.settings_cursor = stored_cursor
		model.field_cursor = count_value(stored.field_cursor, "field_cursor", 0)
	end
	model.dialog = optional_string(stored.dialog, "dialog")
	model.undo = read_undo(stored.undo, legacy)
	model.problem = optional_string(stored.problem, "problem")
	model.last_refresh = optional_number(stored.last_refresh, "last_refresh")
	if stored.bot_seen ~= nil then
		local commands: { [string]: boolean } = {}
		for id, handled in object(stored.bot_seen, "bot_seen") do
			commands[string_value(id, "bot_seen key")] = boolean_value(handled, "bot_seen." .. tostring(id))
		end
		model.bot_seen = commands
	end
	model.backlog_marked = boolean_value(stored.backlog_marked, "backlog_marked", false)
	model.agenda = copy_data(stored.agenda, "agenda")
	if stored.chat_settings ~= nil then
		model.chat_settings = copy_data(object(stored.chat_settings, "chat_settings"), "chat_settings")
	end
	for i, raw in array(if stored.log == nil then {} else stored.log, "log") do
		local path = "log[" .. tostring(i) .. "]"
		local entry = object(raw, path)
		table.insert(model.log, { t = string_value(entry.t, path .. ".t"), who = string_value(entry.who, path .. ".who"), text = string_value(entry.text, path .. ".text") })
	end
	for key, raw in object(if stored.cursors == nil then {} else stored.cursors, "cursors") do
		string_value(key, "cursors key")
		local path = "cursors." .. key
		local cursor = object(raw, path)
		model.cursors[key] = {
			token = optional_string(cursor.token, path .. ".token"), since = optional_number(cursor.since, path .. ".since"),
			paged = optional_boolean(cursor.paged, path .. ".paged"), exhausted = optional_boolean(cursor.exhausted, path .. ".exhausted"),
		}
	end
	-- The legacy source marker only establishes a bot profile for authenticated commands.
	local profile = cfg.settings.bot_profile
	if legacy and type(profile) == "string" and profile ~= "" then
		for _, topic in model.topics do
			if topic.bot_profile == nil and topic.signals.has_bot_cmd then
				topic.bot_profile = profile
			end
		end
	end
	local images = if legacy then stored.image_paths else stored.images
	for key, raw in object(if images == nil then {} else images, "images") do
		string_value(key, "images key")
		local path = "images." .. key
		model.images[key] = { path = string_value(if legacy then raw else object(raw, path).path, path .. ".path") }
	end
	local interrupted_chat = optional_string(stored.interrupted_chat, "interrupted_chat")
	if interrupted_chat then
		for _, topic in model.topics do
			if topic.id == interrupted_chat then
				table.insert(topic.talk, { text = CHAT_INTERRUPTED })
				break
			end
		end
	end
	return model
end

local function encode_message(message: ThreadMessage): any
	return {
		id = message.id, sender = message.sender, time = message.time, content = message.content,
		deleted = message.deleted, mine = message.mine, chat_id = message.chat_id, sender_id = message.sender_id,
		sender_type = message.sender_type, mention = message.mention, trigger = message.trigger,
		at_all = message.at_all, starred = message.starred, link = message.link, images = message.images,
		root_id = message.root_id, parent_id = message.parent_id,
	}
end

local function encode_bucket(bucket: ChatBucket): any
	local messages = {}
	for _, message in bucket.messages do table.insert(messages, encode_message(message)) end
	return {
		chat_id = bucket.chat_id, chat_name = bucket.chat_name, chat_type = bucket.chat_type,
		message_ids = table.clone(bucket.message_ids), trigger_ids = table.clone(bucket.trigger_ids),
		latest_time = bucket.latest_time, latest_link = bucket.latest_link, unread_count = bucket.unread_count,
		watermark = bucket.watermark, messages = messages,
	}
end

local function encode_analysis(a: types.Analysis): any
	return {
		phase = a.phase, judgment = copy_data(a.judgment, "analysis.judgment"), error = a.error, session = a.session,
		settle_at = a.settle_at, backlog = a.backlog, force = a.force, run = copy_data(a.run, "analysis.run"),
	}
end

local function encode_topic(topic: Topic): any
	local buckets: any = {}
	for chat_id, bucket in topic.buckets do
		buckets[chat_id] = encode_bucket(bucket)
	end
	local targets = {}
	for _, target in topic.reply_targets do
		table.insert(targets, {
			target_id = target.target_id, chat_id = target.chat_id, chat_name = target.chat_name,
			reply_to_id = target.reply_to_id, link = target.link, draft = target.draft, edit = target.edit,
			cited_chat_ids = table.clone(target.cited_chat_ids), status = target.status,
			handoff_at = target.handoff_at, spoken = target.spoken, based_on_revision = target.based_on_revision,
		})
	end
	local progress = nil
	if topic.progress and #topic.progress > 0 then
		progress = {}
		for _, entry in topic.progress do
			local evidence = {}
			for _, pair in entry.evidence do
				table.insert(evidence, { chat_id = pair.chat_id, message_id = pair.message_id })
			end
			table.insert(progress, { summary = entry.summary, at = entry.at, evidence = evidence, seq = entry.seq })
		end
	end
	return {
		id = topic.id, revision = topic.revision, context_epoch = topic.context_epoch, title = topic.title,
		created_at = topic.created_at, updated_at = topic.updated_at,
		buckets = buckets, signals = copy_data(topic.signals, "signals"),
		involvement = topic.involvement, related_topics = copy_data(topic.related_topics, "related_topics"),
		progress = progress, progress_seq = topic.progress_seq, read_progress = topic.read_progress,
		checked = if topic.checked and #topic.checked > 0 then copy_data(topic.checked, "checked") else nil,
		followed = topic.followed, shelved = topic.shelved, category = topic.category,
		dormant_at = topic.dormant_at, observation_stopped = topic.observation_stopped,
		pending_reeval = if topic.pending_reeval then copy_data(topic.pending_reeval, "pending_reeval") else nil,
		resolution_hint = topic.resolution_hint, reply_targets = targets,
		analysis = encode_analysis(topic.analysis),
		disposition = topic.disposition,
		task = if topic.task then copy_data(topic.task, "task") else nil,
		muted_until = topic.muted_until,
		edits = { task = topic.edits.task, workspace = topic.edits.workspace },
		task_workspace_unconfirmed = topic.task_workspace_unconfirmed,
		talk = copy_data(topic.talk, "talk"), is_read = topic.is_read, reopened = topic.reopened,
		bot_profile = topic.bot_profile, instruction = topic.instruction, auto_task = topic.auto_task,
	}
end

local function encode_cluster_message(message: types.ClusterMessage): any
	return {
		id = message.id, chat_id = message.chat_id, chat_name = message.chat_name, chat_type = message.chat_type,
		sender_id = message.sender_id, sender_name = message.sender_name, sender_type = message.sender_type,
		time = message.time, content = message.content, mention = message.mention, mine = message.mine,
		deleted = message.deleted, at_all = message.at_all, starred = message.starred,
		root_id = message.root_id, parent_id = message.parent_id,
		link = message.link, images = table.clone(message.images),
	}
end

local function encode_cluster(cluster: types.MessageCluster): any
	local messages = {}
	for _, message in cluster.messages do table.insert(messages, encode_cluster_message(message)) end
	local readonly_context = nil
	if cluster.readonly_context and #cluster.readonly_context > 0 then
		readonly_context = {}
		for _, message in cluster.readonly_context do
			table.insert(readonly_context :: { any }, encode_cluster_message(message))
		end
	end
	return {
		cluster_id = cluster.cluster_id, chat_id = cluster.chat_id, chat_name = cluster.chat_name,
		chat_type = cluster.chat_type, messages = messages, entities = table.clone(cluster.entities),
		root_id = cluster.root_id, mention = cluster.mention, generation = cluster.generation,
		readonly_context = readonly_context, pinned_topic_id = cluster.pinned_topic_id,
		correction_id = cluster.correction_id, last_scheduled_at = cluster.last_scheduled_at,
	}
end

function snapshot.encode(model: Model): any
	local pending: any = {}
	for id, cluster in model.pending_clusters do
		pending[id] = encode_cluster(cluster)
	end
	local quarantined: any = nil
	if model.quarantined and next(model.quarantined) ~= nil then
		quarantined = {}
		for id, entry in model.quarantined do
			quarantined[id] = {
				id = entry.id,
				unit = encode_cluster(entry.unit),
				reason = entry.reason,
				failures = entry.failures,
				failed_at = entry.failed_at,
				frozen_key = entry.frozen_key,
				topic_id = entry.topic_id,
			}
		end
	end
	local stored: any = {
		version = 4, topics = {}, images = {}, interrupted_chat = model.talking,
		me = model.me, view = model.view, filter = model.filter, category = model.category, shelf = model.shelf, thread_view = model.thread_view,
		target = model.target, person = model.person, selected = model.selected,
		page = model.page, mode = model.mode, command = model.command, command_cursor = model.command_cursor,
		draft_cursor = model.draft_cursor, settings_cursor = model.settings_cursor, field_cursor = model.field_cursor,
		dialog = model.dialog, undo = copy_data(model.undo, "undo"), log = copy_data(model.log, "log"),
		problem = model.problem, last_refresh = model.last_refresh,
		bot_seen = copy_data(model.bot_seen, "bot_seen"),
		backlog_marked = model.backlog_marked, agenda = copy_data(model.agenda, "agenda"),
		chat_settings = copy_data(model.chat_settings, "chat_settings"), cursors = copy_data(model.cursors, "cursors"),
		chat_watermarks = copy_data(model.chat_watermarks, "chat_watermarks"), chat_rotation = model.chat_rotation,
		topic_seq = model.topic_seq,
		pending_clusters = pending,
		split_constraints = copy_data(model.split_constraints, "split_constraints"),
		seen_message_ids = copy_data(model.seen_message_ids, "seen_message_ids"),
		noise_receipts = copy_data(model.noise_receipts, "noise_receipts"),
		cluster_gen = model.cluster_gen,
		onboarding_done = model.onboarding_done,
		source_coverage = if model.source_coverage then copy_data(model.source_coverage, "source_coverage") else nil,
		last_cluster_at = model.last_cluster_at,
		cluster_fail_streak = model.cluster_fail_streak,
		cluster_auth_paused = model.cluster_auth_paused,
		cluster_backoff_until = model.cluster_backoff_until,
		cluster_backoff_step = model.cluster_backoff_step,
		cluster_retry_batch = encode_retry(model.cluster_retry_batch),
		unit_failures = if model.unit_failures then copy_data(model.unit_failures, "unit_failures") else nil,
		quarantined = quarantined,
		corrections = if model.corrections then copy_data(model.corrections, "corrections") else nil,
		correction_seq = model.correction_seq,
	}
	for _, topic in model.topics do
		table.insert(stored.topics, encode_topic(topic))
	end
	for key, image in model.images do
		if image.path then
			stored.images[key] = { path = image.path }
		end
	end
	return stored
end

return snapshot
