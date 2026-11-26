--!strict
-- The only writer of the live workbench model. Updates own their model in place
-- (no copying the whole queue per keypress) and return data describing effects.
-- No Tern, filesystem, network, timers or settings reads here. All time comes
-- from cfg.now; every async result carries the request generation it belongs to.
--
-- A Topic is one event across chats. Its buckets hold per-chat evidence, its
-- reply_targets are independent external replies, and its context_epoch gates
-- every callback that could carry stale cross-chat content.
local types = require("./types")
local topic = require("./topic")
local status = require("./status")
local views = require("./views")
local text = require("../shared/text")
local markup = require("../shared/markup")
local schema = require("../shared/schema")
local cluster = require("./cluster")

type Model = types.Model
type Topic = types.Topic
export type Effect = { type: string, [string]: any }
export type Event = { type: string, [string]: any }
local update = {}
local CLUSTER_DEBOUNCE = 45
local STOPPED = "已手动停止分析。"

local function emit(out: { Effect }, effect: any)
	table.insert(out, effect)
end

local function append_error(before: string?, err: string?): string?
	return if not err then before elseif before then before .. "\n" .. err else err
end

local function next_gen(model: Model): number
	model.gen += 1
	return model.gen
end

-- Fetching and observing: always while a workbench shows, otherwise only when
-- background running is allowed. Work already in flight always finishes.
local function may_run(model: Model): boolean
	return model.cfg.visible == true or model.cfg.settings.background == true
end

-- Model-backed observation (the isolated topicizer) is the only AI ordinary
-- ingress may run, and only while you have not paused it.
local function may_observe(model: Model): boolean
	return model.cfg.settings.agent_enabled == true and may_run(model)
end

local function selection(model: Model): views.Selection
	return { view = "observed", filter = model.filter, shelf = model.shelf }
end

local function current(model: Model): Topic?
	local m = topic.find(model, model.selected)
	if not m then return nil end
	return if views.shows(selection(model), m) then m else nil
end

-- The default feed: every non-hidden ordinary topic in newest-first order.
local function queue(model: Model): { Topic }
	return views.visible(model.topics, selection(model))
end

local function index_of(list: { Topic }, id: string?): number
	for i, m in list do
		if m.id == id then return i end
	end
	return 1
end

local function reselect(model: Model, near: number?)
	local shown = queue(model)
	for _, m in shown do
		if m.id == model.selected then return end
	end
	local m = shown[math.clamp(near or 1, 1, math.max(1, #shown))]
	model.more_for, model.reading = nil, nil
	model.selected = if m then m.id else nil
	model.draft_cursor = 0
end

-- A topic has no single chat or title of its own: derive a stable label and the
-- bucket whose link/name stands for the topic when no target is selected.
local function label(m: Topic): string
	if type(m.title) == "string" and string.find(m.title, "%S") then return m.title end
	for _, b in m.buckets do
		if type(b.chat_name) == "string" and b.chat_name ~= "" then return b.chat_name end
	end
	return m.id
end

local function primary_bucket(m: Topic): types.ChatBucket?
	local best = nil
	for _, b in m.buckets do
		if not best or (b.latest_time or "") > (best.latest_time or "")
			or ((b.latest_time or "") == (best.latest_time or "") and b.chat_id < best.chat_id) then
			best = b
		end
	end
	return best
end

local function has_message(b: types.ChatBucket, id: string): boolean
	local ids: any = b.message_ids
	if type(ids) == "table" then
		if ids[id] ~= nil then return true end
		if table.find(ids :: { string }, id) ~= nil then return true end
	end
	for _, message in b.messages or {} do
		if message.id == id then return true end
	end
	return false
end

-- The topic's link: the newest bucket's latest message.
local function link_of(m: Topic): string?
	local b = primary_bucket(m)
	return if b then b.latest_link else nil
end

local function focus(model: Model, mode: string?, out: { Effect })
	model.mode = mode
	emit(out, { type = "focus", mode = mode, setting = model.settings_cursor })
end

local function emit_open(model: Model, m: Topic, link: string?, out: { Effect })
	if type(link) == "string" and text.is_chat_link(link) then
		emit(out, { type = "open", url = link })
	else
		emit(out, { type = "toast", title = "该消息没有可用的原消息链接", detail = m.id })
	end
end

local function open_message(model: Model, m: Topic, out: { Effect })
	emit_open(model, m, link_of(m), out)
end

-- Open one exact message the topic already holds. A URL is never accepted from
-- outside the model: the message must exist in its own chat bucket.
local function open_evidence(model: Model, m: Topic, value: any, out: { Effect })
	local chat_id, message_id = nil, nil
	if type(value) == "string" then chat_id, message_id = string.match(value, "^(.-):(.+)$") end
	if not chat_id or chat_id == "" or not message_id or message_id == "" then
		emit(out, { type = "toast", title = "该证据没有可用的原消息链接", detail = m.id })
		return
	end
	local link: string? = nil
	local b = m.buckets[chat_id]
	if b then
		for _, message in b.messages or {} do
			if message.id == message_id then link = message.link; break end
		end
	end
	emit_open(model, m, link, out)
end


local function request_image(model: Model, id: string, key: string, out: { Effect })
	local cached = model.images[key]
	if cached and (cached.pending or cached.failed or cached.blob) then return end
	if cached then cached.pending = true else model.images[key] = { pending = true } end
	emit(out, { type = "image", message_id = id, key = key })
end

local function show_images(model: Model, m: Topic, out: { Effect })
	if not model.cfg.settings.show_images then return end
	local requested = 0
	for _, b in m.buckets do
		for _, message in b.messages or {} do
			if requested >= 12 then return end
			if not message.deleted then
				for _, key in markup.images(message.content, 4) do
					if requested >= 12 then return end
					requested += 1
					request_image(model, message.id, key, out)
				end
			end
		end
	end
end

local function select_item(model: Model, id: string, out: { Effect })
	if model.selected ~= id then
		model.command, model.command_cursor, model.flash = "", 0, nil
		model.marked = {}
	end
	model.selected = id
	model.more_for = nil
	model.target = nil
	if model.mode then focus(model, nil, out) end
	local m = current(model)
	if m then
		topic.mark_read(m)
		show_images(model, m, out)
	end
end

-- The same source key is used by fetching and has_more; a cursor belongs to its lookback.
function update.has_more(model: Model): boolean
	local suffix = "|" .. tostring(model.cfg.settings.lookback_days)
	for key, cursor in model.cursors do
		if cursor.token and string.sub(key, -#suffix) == suffix then return true end
	end
	return false
end

-- The message -> cluster continuation map that lets a fetch attach a page to the
-- thread it already belongs to instead of inventing a second cluster.
local function pending_members(model: Model): { [string]: string }
	local members = {}
	for cluster_id, value in model.pending_clusters do
		local messages: any = (value :: any).messages
		if type(messages) == "table" then
			for _, message in messages do
				local id = type(message) == "table" and (message.id or message.message_id) or nil
				if type(id) == "string" then members[id] = cluster_id end
			end
		end
	end
	return members
end

local function refresh(model: Model, more: boolean, out: { Effect })
	if model.loading or (more and (not model.me or not update.has_more(model))) then return end
	model.loading, model.loading_more, model.problem = true, more, nil
	model.fetch_gen = next_gen(model)
	if not more then model.last_refresh = model.cfg.now end
	emit(out, { type = "fetch", gen = model.fetch_gen, more = more, settings = model.cfg.settings,
		stars = model.cfg.stars, cursors = model.cursors, me = model.me,
		chat_watermarks = model.chat_watermarks, chat_rotation = model.chat_rotation,
		pending_members = pending_members(model), cluster_gen = model.cluster_gen,
		seen = model.seen_message_ids, rules = model.cfg.rules })
end

local function extras(model: Model, except: Topic): any
	local others = {}
	for _, m in model.topics do
		if m ~= except and status.pending(m) and not m.no_agent and #others < 12 then
			local j = m.analysis.judgment
			table.insert(others, { chat = label(m),
				summary = if j and string.find(j.summary, "%S") then j.summary else text.clip(m.title or "", 200) })
		end
	end
	return { me = model.me, others = others }
end

local function decision(m: Topic): string
	local kind = status.kind(m)
	return if kind == "fyi" then "ignore" else kind or ""
end

local function workbench_event(model: Model, m: Topic, kind: string, data: any, out: { Effect }, workspace: string?)
	emit(out, { type = "workbench-event", event = { type = kind, at = model.cfg.now, workspace = workspace,
		matter_id = m.id, revision = m.revision, session = m.analysis.session, data = data } })
end

local function task_title(m: Topic, task: string?): string
	local j = m.analysis.judgment
	local what = if task and j and string.find(j.task.title, "%S") then j.task.title
		elseif j and string.find(j.summary, "%S") then j.summary else "手动处理议题"
	return "飞书: " .. text.clip(text.flat(what), 24) .. " · " .. text.clip(text.flat(label(m)), 16)
end

local function request_context(model: Model, m: Topic, out: { Effect }, retry: boolean?)
	-- Task context exists only for an explicitly authorized bot turn; ordinary
	-- observation never spends a model call preparing work you did not ask for.
	if not topic.protected(m) then return end
	if not may_run(model) and not m.auto_task then return end
	if status.kind(m) ~= "deep" or status.stale(m) or status.settled(m) or m.hidden or m.no_agent
		or status.muted(m)
		or (m.disposition == "doing" and (not m.task or m.task.phase ~= "closed")) then return end
	local cached = status.task_context(m)
	if cached and (not retry or cached.phase ~= "failed") then return end
	local c: types.TaskContext = { gen = next_gen(model), revision = m.revision, task = status.task_text(m), phase = "thread", needs = nil }
	m.context = c
	c.phase = "model"
	emit(out, { type = "context", id = m.id, topic = m, gen = c.gen, revision = c.revision,
		context_epoch = m.context_epoch, task = c.task })
end

local function publish_task(model: Model, m: Topic, p: any, prompt: string, out: { Effect })
	local body = p.task or "用户想亲自处理这条消息。先简述消息内容和已知情况，然后等用户指示，不要主动执行操作。"
	local title = task_title(m, p.task)
	m.preparing, m.preparation, m.auto_task = nil, nil, nil
	m.task = { phase = "starting", new_messages = 0, revision = p.revision, task_text = body, title = title, auto = p.auto or nil }
	(m :: any).task_workspace_unconfirmed = nil
	emit(out, { type = "write-task", id = m.id, prompt = prompt, title = title,
		task_text = body, workspace = p.workspace, default_workspace_setting = p.default_workspace_setting,
		revision = p.revision, session = m.analysis.session, auto = p.auto == true })
	m.disposition, m.revision = "doing", m.revision + 1
	emit(out, { type = "save-now" })
end

local function start_task(model: Model, m: Topic, task: string?, out: { Effect }, auto: boolean?)
	-- Only a verified @机器人 command (or its already-authorized task) may start
	-- workspace work. Ordinary observed topics never do.
	if not topic.protected(m) then return end
	if m.preparing or m.hidden or m.no_agent or status.muted(m) or (task and (status.stale(m) or status.settled(m))) then return end
	if task then
		request_context(model, m, out)
		local cached = status.task_context(m)
		if not cached or cached.phase ~= "ready" then
			if not auto then
				model.flash = if cached and cached.phase == "failed" then "上下文判断失败，请在任务卡片重试" else "任务上下文尚未准备好，请稍后再确认"
				return
			end
		end
	end
	local p = { gen = next_gen(model), revision = m.revision, task = task, workspace = status.task_workspace(m),
		default_workspace_setting = model.cfg.settings.workspace, stage = if task then "context" else "thread", auto = auto == true }
	local cached = if task then status.task_context(m) else nil
	if cached and cached.phase == "ready" and cached.prompt then
		publish_task(model, m, p, cached.prompt, out)
	else
		m.preparing, m.preparation = p.gen, p
		model.flash = if task then "正在准备任务上下文…" else "正在打开任务页…"
	end
end

-- Looks up the mute preferences that now decide visibility but are unknown, after
-- a rule or setting change; a refresh looks up every relevant chat itself.
local function lookup_missing_mutes(model: Model, out: { Effect })
	local missing = {}
	for _, id in topic.mute_chats(model) do
		if not (model.chat_settings and model.chat_settings[id]) then table.insert(missing, id) end
	end
	if #missing > 0 then emit(out, { type = "chat-settings", ids = missing }) end
end

-- Anything that changes routing invalidates a topicizer batch already in flight.
local function invalidate_clusters(model: Model)
	model.cluster_gen += 1
	model.cluster_request = nil
end

-- Split, merge, mute, stop and rule changes cancel every callback scoped to a
-- topic: no old analysis may install a session or judgment and no automatic
-- task may launch afterwards.
local function cancel_topic_callbacks(model: Model, t: Topic, bump: boolean?)
	if bump then topic.bump_epoch(t) end
	if t.analysis.phase == "running" then t.analysis.phase = "queued" end
	t.analysis.stage, t.analysis.error = nil, nil
	t.analysis.reanalyze, t.analysis.stopping = false, nil
	t.preparation, t.preparing, t.auto_task = nil, nil, nil
end

-- Rules changing while fetch or analysis is in flight must not leak a now-blocked
-- chat into a later result.
local function reconcile_blocked(model: Model)
	for _, t in model.topics do
		if t.hidden or t.no_agent or status.muted(t) then
			if t.analysis.phase == "running" then cancel_topic_callbacks(model, t, true)
			else t.preparation, t.preparing, t.auto_task = nil, nil, nil end
		end
	end
end

-- A chat that stops being collected must not keep feeding the topicizer.
local function purge_pending_chat(model: Model, chat_id: string)
	for id, value in model.pending_clusters do
		local messages: any = (value :: any).messages
		if type(messages) ~= "table" then
			model.pending_clusters[id] = nil
		else
			local kept = {}
			for _, message in messages do
				local chat = type(message) == "table" and (message.chat_id or (value :: any).chat_id) or nil
				if chat ~= chat_id then table.insert(kept, message) end
			end
			if #kept == 0 then
				model.pending_clusters[id] = nil
			elseif #kept < #messages then
				(value :: any).messages = kept
			end
		end
	end
end

local function change_rule(model: Model, chat_id: string, rule: any, out: { Effect })
	model.cfg.rules[chat_id] = rule
	emit(out, { type = "rule", chat_id = chat_id, rule = rule })
	topic.apply_rules(model)
	if rule and rule.mode == "hide" then purge_pending_chat(model, chat_id) end
	for _, t in model.topics do
		if t.buckets[chat_id] then cancel_topic_callbacks(model, t, true) end
	end
	reconcile_blocked(model)
	invalidate_clusters(model)
	reselect(model, 1)
	lookup_missing_mutes(model, out)
end

local ROUTING_SETTINGS = {
	source_mention = true, source_dm = true, source_star = true, hide_atall = true, hide_bots = true,
	hide_muted = true, ignore_keywords = true, agent_enabled = true, chat_scope = true, chat_limit = true,
	chat_whitelist = true, lookback_days = true,
}

local function setting_changed(model: Model, id: string, value: any, out: { Effect })
	model.cfg.settings[id] = schema.coerce(id, value)
	model.settings_cursor = id
	emit(out, { type = "setting", id = id, value = model.cfg.settings[id] })
	topic.apply_rules(model)
	if ROUTING_SETTINGS[id] or id == "bot_profile" then
		invalidate_clusters(model)
		reconcile_blocked(model)
	end
	if id == "bot_profile" then
		if model.mode then focus(model, nil, out) end
		model.selected, model.reading, model.dialog = nil, nil, nil
		model.command, model.command_cursor = "", 0
	end
	if id == "agent_enabled" or id == "background" then
		-- Pending evidence is never stranded: the next advance opens a fresh
		-- debounce window instead of reusing an old one while paused.
		(model :: any).cluster_at = nil
	end
	reselect(model, 1)
	lookup_missing_mutes(model, out)
	if id == "chat_scope" or id == "chat_limit" or id == "chat_whitelist" then refresh(model, false, out) end
end

local function trimmed(value: any): string
	return (string.gsub(tostring(value or ""), "^%s*(.-)%s*$", "%1"))
end

local function bot_profile(model: Model): string
	return tostring(model.cfg.settings.bot_profile or "")
end

-- One message the dedicated bot received. Only your own @ in a group is a
-- command; a direct message can only carry the one-time binding code. Nothing is
-- authorized here: the receipt is written with the protected topic when the
-- target message has actually been read.
local function bot_event(model: Model, e: any, out: { Effect }): boolean
	if type(e) ~= "table" or e.type ~= "im.message.receive_v1" or e.sender_type ~= "user"
		or type(e.message_id) ~= "string" or type(e.sender_id) ~= "string" then return false end
	local profile = bot_profile(model)
	if profile == "" then return false end
	local key = profile .. ":" .. e.message_id
	local seen = model.bot_seen or {}
	model.bot_seen = seen
	if seen[key] then return false end
	local content = trimmed(e.content)
	local owner = model.cfg.bot_owner
	if e.chat_type == "p2p" then
		local code = string.match(string.lower(content), "^绑定%s*(%x+)$")
		if owner or not model.bot_code or code ~= model.bot_code then return false end
		emit(out, { type = "bot-bind", open_id = e.sender_id })
		model.cfg.bot_owner, model.bot_code = e.sender_id, nil
		model.flash = "机器人已绑定到你的飞书账号，之后你在群里 @机器人 会立即处理"
		topic.log(model, "你", model.flash :: string)
		return true
	end
	if e.chat_type ~= "group" or not owner or e.sender_id ~= owner or not model.cfg.bot_id then return false end
	local mentions_bot = false
	for _, mention in (if type(e.mentions) == "table" then e.mentions else {}) do
		if type(mention) == "table" and mention.id == model.cfg.bot_id then mentions_bot = true; break end
	end
	if not mentions_bot then return false end
	local pending = (model :: any).bot_pending or {}
	(model :: any).bot_pending = pending
	if pending[e.message_id] then return false end
	-- Replying to a message points at it; otherwise the command itself is the message.
	local target = if type(e.reply_to) == "string" and e.reply_to ~= "" then e.reply_to
		elseif type(e.root_id) == "string" and e.root_id ~= "" then e.root_id else e.message_id
	pending[e.message_id] = { target = target, instruction = content, chat_id = tostring(e.chat_id or ""), profile = profile }
	emit(out, { type = "bot-fetch", target = target, command = e.message_id, instruction = content,
		chat_id = e.chat_id, bot_profile = profile })
	model.flash = "收到机器人指令，正在读取消息…"
	topic.log(model, "你", "通过机器人要求处理：" .. text.clip(text.flat(content), 40))
	return true
end

-- The protected topic for a verified command. It is independent of any ordinary
-- cluster: third-party group talk can never rewrite its instruction or auto-task.
local function body_id(message: any): string?
	if type(message) ~= "table" then return nil end
	if type(message.id) == "string" then return message.id end
	if type(message.message_id) == "string" then return message.message_id end
	return nil
end

-- Body dedupe is separate from bot authorization: once the protected topic owns
-- a command/target, ordinary fetch/cluster must never route that body again.
local function remember_body(model: Model, id: string, chat_id: string?, time: string?)
	if id == "" or model.seen_message_ids[id] then return end
	model.seen_message_ids[id] = { chat_id = tostring(chat_id or ""), time = tostring(time or "") }
end

-- Remove only the messages the protected topic owns from their real pending
-- units, preserving unrelated evidence in the same reply chain.
local function take_pending_messages(model: Model, ids: { [string]: boolean }): boolean
	local changed = false
	for cluster_id, unit in model.pending_clusters do
		local messages: any = (unit :: any).messages
		if type(messages) == "table" then
			local kept = {}
			local removed = false
			for _, message in messages do
				local id = body_id(message)
				if id and ids[id] then
					removed, changed = true, true
				else
					table.insert(kept, message)
				end
			end
			if removed then
				if #kept == 0 then model.pending_clusters[cluster_id] = nil else (unit :: any).messages = kept end
			end
		end
	end
	return changed
end

-- The ids currently dispatched to the topicizer, so a bot arrival can invalidate
-- exactly the plan whose inputs it changed.
local function dispatched_bodies(model: Model): { [string]: boolean }
	local ids = {}
	local request = model.cluster_request
	if type(request) ~= "table" or type(request.batch) ~= "table" then return ids end
	for _, unit in request.batch.units or {} do
		for _, id in unit.message_ids or {} do ids[id] = true end
		for _, message in unit.messages or {} do
			local id = body_id(message)
			if id then ids[id] = true end
		end
	end
	return ids
end

local function bot_message(model: Model, event: Event, out: { Effect })
	local message = event.message
	local cmd = if type(event.command) == "string" then event.command else ""
	local profile = if type(event.bot_profile) == "string" and event.bot_profile ~= "" then event.bot_profile else bot_profile(model)
	local pending = (model :: any).bot_pending or {}
	(model :: any).bot_pending = pending
	local request = if cmd ~= "" then pending[cmd] else nil
	if cmd ~= "" then pending[cmd] = nil end
	if event.error or type(message) ~= "table" or type(message.message_id) ~= "string" then
		model.flash = "机器人指令没能读取消息：" .. tostring(event.error)
		topic.log(model, "AI", model.flash :: string)
		return
	end
	if cmd == "" or profile == "" then
		model.flash = "机器人回调缺少指令编号或 profile，未启动分析"
		return
	end
	local seen = model.bot_seen or {}
	model.bot_seen = seen
	local receipt = profile .. ":" .. cmd
	if seen[receipt] then return end
	-- Never trust a callback for another profile or a target fetched from elsewhere.
	if request and (request.profile ~= profile or request.target ~= message.message_id
		or request.chat_id ~= tostring(message.chat_id or "")) then
		model.flash = "机器人指令与目标消息不一致，未启动分析"
		topic.log(model, "AI", model.flash :: string)
		return
	end
	if not request then
		model.flash = "机器人指令未登记，未启动分析"
		topic.log(model, "AI", model.flash :: string)
		return
	end
	local instruction = if type(request.instruction) == "string" and request.instruction ~= ""
		then request.instruction else (if type(event.instruction) == "string" then event.instruction else nil)
	local it = topic.bot_make(message, cmd, instruction, profile, model.cfg.now)
	it.urgent, it.auto_task = true, true
	it.analysis.force = true
	table.insert(model.topics, it)
	-- The command and its target now belong to the protected topic: register their
	-- bodies in the ordinary dedupe ledger, then remove them from real pending
	-- clusters (keys are reply-chain ids, never message ids). Unrelated evidence in
	-- the same chain stays; a plan that already dispatched these bodies is invalid.
	local target_id = message.message_id
	local target_chat = tostring(message.chat_id or request.chat_id or "")
	local target_time = tostring(message.create_time or "")
	remember_body(model, cmd, request.chat_id, target_time)
	remember_body(model, target_id, target_chat, target_time)
	local owned: { [string]: boolean } = { [cmd] = true, [target_id] = true }
	if take_pending_messages(model, owned) then
		local dispatched = dispatched_bodies(model)
		if dispatched[cmd] or dispatched[target_id] then invalidate_clusters(model) end
	end
	seen[receipt] = true
	emit(out, { type = "save-now" })
	model.flash = "按机器人指令立即分析：" .. label(it)
	topic.log(model, "AI", model.flash :: string)
end

local function apply_target_hints(m: Topic, j: types.Judgment, out: { Effect })
	local hints: any = (j :: any).targets
	if type(hints) ~= "table" then return end
	for _, hint in hints do
		if type(hint) == "table" and type(hint.chat_id) == "string" and type(hint.reply_to_id) == "string" then
			local b = m.buckets[hint.chat_id]
			if b and has_message(b, hint.reply_to_id) then
				topic.ensure_target(m, { chat_id = hint.chat_id, chat_name = b.chat_name, reply_to_id = hint.reply_to_id })
			end
		end
	end
end

-- Images for one analysis: trigger messages first, then other bucket evidence.
local function image_paths(model: Model, m: Topic, out: { Effect }): ({ string }, boolean)
	if not model.cfg.settings.agent_images then return {}, false end
	local keys, seen, waiting = {}, {}, false
	for _, b in m.buckets do
		for _, message in b.messages or {} do
			if #keys >= 3 then break end
			for _, key in markup.images(message.content, 3) do
				if not seen[key] and #keys < 3 then
					seen[key] = true
					table.insert(keys, { message = message.id, key = key })
				end
			end
		end
	end
	local paths = {}
	for _, item in keys do
		request_image(model, item.message, item.key, out)
		local image = model.images[item.key]
		if image.pending then waiting = true
		elseif image.path then table.insert(paths, image.path) end
	end
	return paths, waiting
end

local function emit_analyze(model: Model, m: Topic, out: { Effect }, paths: { string }, extras_value: any?)
	emit(out, { type = "analyze", id = m.id, topic = m, gen = m.analysis.gen, revision = m.revision,
		context_epoch = m.context_epoch, extras = extras_value or extras(model, m), images = paths })
end

local function begin_analysis(model: Model, m: Topic, out: { Effect })
	local a = m.analysis
	a.phase, a.error, a.gen, a.reanalyze, a.stopping = "running", nil, next_gen(model), false, nil
	a.stage = "images"
	m.urgent = nil
	topic.log(model, "agent", label(m) .. "：开始分析")
	emit(out, { type = "save-now" })
	local paths, waiting = image_paths(model, m, out)
	if not waiting then
		a.stage = "model"
		emit_analyze(model, m, out, paths)
	end
	-- A cached image doesn't produce a callback: the next dispatch advances it.
	emit(out, { type = "continue" })
end

-- The topicizer runs on a short debounce so a burst lands in one batch.
-- Ingest owns the pure planner/validator: cluster.next returns a plan with
-- deterministic local routes plus the bounded AI batch.
local function cluster_plan(model: Model): any
	topic.expire_muted(model, model.cfg.now)
	return cluster.next(model, model.cfg)
end

local function clustered_ok(result: any): boolean
	return not (type(result) == "table" and result.ok == false)
end

local function apply_local(model: Model, plan: any): boolean
	if type(plan.local_routes) ~= "table" or next(plan.local_routes) == nil then return true end
	local result = cluster.apply(model, plan.local_request, plan.local_routes,
		{ mode = "local", new_topic = topic.new, cfg = model.cfg, now = model.cfg.now })
	return clustered_ok(result)
end

local function schedule_cluster(model: Model, out: { Effect })
	-- A paused workbench keeps pending evidence untouched and never arms a wake;
	-- enabling observation later opens the debounce window again.
	if not may_observe(model) then return end
	local state = model :: any
	if next(model.pending_clusters) == nil then
		state.cluster_at = nil
		return
	end
	if model.cluster_request then return end
	local now = model.cfg.now
	-- The first message of a burst opens the debounce window; later pages join it.
	if state.cluster_at == nil then
		state.cluster_at = now
		return
	end
	if now < state.cluster_at + CLUSTER_DEBOUNCE then return end
	local plan = cluster_plan(model)
	if not plan then return end
	apply_local(model, plan)
	if type(plan.drop) == "table" and #plan.drop > 0 then cluster.discard(model, plan.drop) end
	if type(plan.batch) ~= "table" or next(plan.batch.units or {}) == nil then
		-- Debounce local-only work too, so a rejected local plan cannot spin.
		state.cluster_at = now
		emit(out, { type = "save-now" })
		return
	end
	model.cluster_request = { gen = plan.gen, batch = plan.batch }
	emit(out, { type = "cluster", gen = plan.gen, batch = plan.batch })
end

local function advance(model: Model, out: { Effect })
	-- Finish pending bot task prerequisites. Only a verified @机器人 turn can hold
	-- one; no nested callback mutates a topic.
	for _, m in model.topics do
		local a = m.analysis
		if a.phase == "running" and a.stage == "images" then
			local paths, waiting = image_paths(model, m, out)
			if not waiting then
				a.stage = "model"
				emit_analyze(model, m, out, paths)
			end
		end
		if m.context and not status.task_context(m) then
			m.context, m.auto_task = nil, nil
			if m.preparation and m.preparation.auto then m.preparing, m.preparation = nil, nil end
		end
		local c = status.task_context(m)
		if c and c.phase == "thread" and topic.protected(m) and (may_run(model) or m.auto_task) then
			c.phase = "model"
			emit(out, { type = "context", id = m.id, topic = m, gen = c.gen, revision = c.revision,
				context_epoch = m.context_epoch, task = c.task })
		end
		local p = m.preparation
		if p and (p.revision ~= m.revision or p.default_workspace_setting ~= model.cfg.settings.workspace
			or p.workspace ~= status.task_workspace(m) or m.hidden
			or (p.task and (status.settled(m) or status.stale(m) or p.task ~= status.task_text(m)))) then
			m.preparing, m.preparation, m.auto_task = nil, nil, nil
			model.flash = "任务、消息或目录已变化，请重新确认后再执行"
		elseif p and p.stage == "context" then
			if not m.auto_task or (c and c.phase == "failed") then
				m.preparing, m.preparation, m.auto_task = nil, nil, nil
			elseif c and c.phase == "ready" and c.prompt then
				publish_task(model, m, p, c.prompt, out)
			end
		elseif p and p.stage == "thread" then
			p.stage = "model"
			emit(out, { type = "prepare", id = m.id, topic = m, gen = p.gen, revision = p.revision,
				context_epoch = m.context_epoch, task = p.task })
		end
	end
	-- Only a fresh, in-process @机器人 command may spend a model turn. A saved
	-- bot_profile or instruction is provenance, never standing authorization, and
	-- ordinary selection, refresh and init never enqueue a turn.
	local profile = bot_profile(model)
	if profile ~= "" then
		for _, m in model.topics do
			if m.urgent and m.analysis.phase == "queued" and not m.hidden and not m.preparing
				and not status.muted(m) and not status.settled(m) and m.bot_profile == profile then
				begin_analysis(model, m, out)
			end
		end
	end
	schedule_cluster(model, out)
	-- Ordering came from the observed feed; a bot turn already has no settle wait.
	-- Timers: only the topicizer debounce needs a wake slot, and only while
	-- model-backed observation is allowed.
	local soonest: number? = nil
	if may_observe(model) and next(model.pending_clusters) ~= nil and not model.cluster_request then
		local at = ((model :: any).cluster_at or 0) + CLUSTER_DEBOUNCE
		if at > model.cfg.now then soonest = at end
	end
	if soonest ~= model.wake_at then
		model.wake_at = soonest
		emit(out, { type = "wake", at = soonest })
	end
end

local function message_id(message: any): string?
	if type(message) ~= "table" then return nil end
	if type(message.id) == "string" then return message.id end
	if type(message.message_id) == "string" then return message.message_id end
	return nil
end

-- Pending pages arrive as MessageClusters keyed by cluster_id. A page may also
-- carry bare PendingMessages; both are folded into the persisted map without
-- duplicating a body already recorded in seen_message_ids.
local function apply_pending(model: Model, pending: any): number
	if type(pending) ~= "table" then return 0 end
	local entries, seen = model.pending_clusters, model.seen_message_ids
	local accepted = 0
	local function take_message(message: any)
		local id = message_id(message)
		if not id or entries[id] or seen[id] then return end
		local entry: any = { cluster_id = id, chat_id = message.chat_id, chat_name = message.chat_name,
			chat_type = message.chat_type, messages = { message } }
		entries[id] = entry
		seen[id] = { chat_id = tostring(message.chat_id or ""), time = tostring(message.time or message.create_time or "") }
		accepted += 1
	end
	local function take_cluster(cluster_id: any, value: any)
		if type(value) ~= "table" then return end
		local cid = if type(value.cluster_id) == "string" then value.cluster_id
			elseif type(cluster_id) == "string" then cluster_id else nil
		if not cid then return end
		local existing: any = entries[cid]
		if not existing then
			existing = { cluster_id = cid, chat_id = value.chat_id, chat_name = value.chat_name,
				chat_type = value.chat_type, root_id = value.root_id, mention = value.mention == true,
				generation = value.generation, entities = value.entities, messages = {} }
			entries[cid] = existing
		else
			existing.mention = existing.mention == true or value.mention == true
			if value.generation ~= nil then existing.generation = value.generation end
			if existing.root_id == nil then existing.root_id = value.root_id end
			if type(value.entities) == "table" then
				local held: { [string]: boolean } = {}
				for _, entity in existing.entities or {} do held[entity] = true end
				for _, entity in value.entities do
					if type(entity) == "string" and not held[entity] then
						held[entity] = true
						table.insert(existing.entities, entity)
					end
				end
			end
		end
		local messages = if type(value.messages) == "table" then value.messages else {}
		for _, message in messages do
			local id = message_id(message)
			if id and not seen[id] then
				local duplicate = false
				for _, held in existing.messages do if message_id(held) == id then duplicate = true; break end end
				if not duplicate then table.insert(existing.messages, message); accepted += 1 end
				seen[id] = { chat_id = tostring(message.chat_id or existing.chat_id or ""),
					time = tostring(message.time or message.create_time or "") }
			end
		end
		if #existing.messages == 0 then entries[cid] = nil end
	end
	if pending[1] ~= nil then
		for _, value in pending do
			if type(value) == "table" and value.messages ~= nil then take_cluster(value.cluster_id, value)
			else take_message(value) end
		end
	else
		for key, value in pending do
			if type(value) == "table" and value.messages ~= nil then take_cluster(key, value)
			elseif type(value) == "table" and (value.id ~= nil or value.message_id ~= nil) then take_message(value)
			else take_cluster(key, value) end
		end
	end
	return accepted
end

local function action(model: Model, event: Event, out: { Effect })
	local name, value = event.name, event.value
	local m = current(model)
	if name ~= "more" then model.more_for = nil end
	if name == "toggle-sources" then
		if not model.dialog and not model.page then model.sources_open = not model.sources_open end
		return
	end
	model.sources_open = nil
	if name == "queue-page" then
		local direction = if value == "1" then 1 elseif value == "-1" then -1 else 0
		if direction == 0 or model.dialog or model.page then return end
		local shown = queue(model)
		local at = index_of(shown, model.selected)
		local first = ((at - 1) // views.PAGE_SIZE + direction) * views.PAGE_SIZE + 1
		if first >= 1 and first <= #shown then
			model.selected, model.reading = shown[first].id, nil
		end
		return
	end
	if name == "shelf" then
		if not views.shelf_known(value) then return end
		model.shelf, model.reading = value, nil
		reselect(model, 1)
		return
	end
	if name == "follow" or name == "more" or name == "shelve-until" or name == "shelve-always" or name == "restore" then
		if type(value) ~= "string" or model.page or model.dialog then return end
		local target = topic.find(model, value)
		if not target or not views.shows(selection(model), target) then return end
		if name == "more" then
			if target == m then model.more_for = if model.more_for == value then nil else value end
			return
		elseif name == "follow" then
			target.followed = if target.followed then nil else true
		elseif name == "restore" then
			target.shelved = nil
		else
			target.shelved = if name == "shelve-until" then "until_progress" else "always"
		end
		-- Preferences affect the reader's list, never the topic's revision, sources or routing.
		if target == m and not views.shows(selection(model), target) then reselect(model, nil) end
		return
	end
	if name == "view" then
		if not views.known(value) then return end
		model.page = nil
		if model.mode then focus(model, nil, out) end
		model.view, model.person, model.selected, model.reading = value, nil, nil, nil
		model.marked = {}
		model.command, model.command_cursor, model.flash = "", 0, nil
		reselect(model, 1)
	elseif name == "filter" then
		if not views.filter_known(value) then return end
		model.filter = value
		model.selected, model.reading = nil, nil
		reselect(model, 1)
	elseif name == "person" then
		if model.view == "bot" then return end
		model.person = if model.person == value then nil else value
		model.selected, model.reading = nil, nil; reselect(model, 1)
	elseif name == "thread-view" then
		if value == "chat" or value == "timeline" then model.thread_view = value end
	elseif name == "refresh" then refresh(model, false, out)
	elseif name == "load-more" then refresh(model, true, out)
	elseif name == "settings" then
		focus(model, nil, out)
		model.page = if model.page == "settings" then nil else "settings"
		if not model.page then refresh(model, false, out) end
	elseif name == "set" then
		local id, at = string.match(value or "", "^([%w_]+):(%d+)$")
		if id and schema.known(id) then
			local choices = schema.field(id).choices
			if choices and choices[tonumber(at) :: number] ~= nil then
				setting_changed(model, id, choices[tonumber(at) :: number], out)
			end
		end
	elseif name == "rule-del" and value then change_rule(model, value, nil, out)
	elseif name == "rule-mode" and value then
		local r = model.cfg.rules[value]
		if r then change_rule(model, value, { name = r.name, mode = if r.mode == "hide" then "manual" else "hide" }, out) end
	elseif name == "close-thread" then model.dialog = nil
	elseif name == "back" then model.reading = nil
	elseif name == "related" and type(value) == "string" then
		local source = topic.find(model, model.dialog) or m
		local target = topic.find(model, value)
		if source and target and not target.hidden and not topic.protected(target) then
			for _, ref in source.related_topics do
				if ref.id == target.id then
					model.dialog = target.id
					topic.mark_read(target)
					break
				end
			end
		end
	elseif name == "open-evidence" then
		local source = topic.find(model, model.dialog) or m
		if source and not source.hidden and not topic.protected(source) then open_evidence(model, source, value, out) end
	elseif name == "open-thread" and m then
		focus(model, nil, out)
		model.dialog = m.id
		topic.mark_read(m)
	end
end

-- A focused field owns character keys. Only settings fields remain; there is no
-- draft or AI-command editor in the observation-only workbench.
local function edit_key(model: Model, key: any, out: { Effect }): boolean
	if model.mode == "setting" and key.name ~= "escape" then
		if key.name == "enter" then focus(model, nil, out); return true end
		local field = { text = model.cfg.settings[model.settings_cursor], cursor = model.field_cursor }
		local changed = text.key(field, key)
		setting_changed(model, model.settings_cursor, field.text, out)
		model.field_cursor = field.cursor
		return changed
	end
	focus(model, nil, out)
	return true
end

-- Apply an event to the owned model and return effects. `false` means a key did
-- nothing and Tern need not render/save. Every async path validates its generation.
function update.apply(model: Model, event: Event): ({ Effect }, boolean)
	local out: { Effect } = {}
	if event.type == "select" or event.type == "move" then model.sources_open = nil end
	local m = if type(event.id) == "string" then topic.find(model, event.id) else nil
	local ty = event.type
	if ty == "init" or ty == "tick" or ty == "wake" then
		local expired = topic.expire_muted(model, model.cfg.now)
		if expired > 0 then
			topic.apply_rules(model)
			model.flash = "已归档 " .. tostring(expired) .. " 个到期静默 Topic"
			topic.log(model, "agent", model.flash :: string)
			reselect(model, nil)
		end
	end
	if ty == "init" then
		topic.apply_rules(model); reselect(model, nil)
		if model.loaded then
			emit(out, { type = "poll-tasks" })
			local selected = current(model)
			if selected then show_images(model, selected, out) end
		elseif may_run(model) then refresh(model, false, out) end
	elseif ty == "action" then action(model, event, out)
	elseif ty == "select" then
		if m and views.shows(selection(model), m) then
			select_item(model, m.id, out); model.reading = true
			if event.open then open_message(model, m, out) end
		end
	elseif ty == "move" then
		local shown = queue(model)
		if #shown > 0 then
			select_item(model, shown[math.clamp(index_of(shown, model.selected) + event.direction, 1, #shown)].id, out)
			model.reading = true
		end
	elseif ty == "focus" then
		if event.mode == "setting" and schema.known(event.setting) then
			model.settings_cursor = event.setting
			model.field_cursor = text.len(model.cfg.settings[event.setting])
			focus(model, "setting", out)
		end
	elseif ty == "field-key" then
		if not edit_key(model, event.key, out) then return out, false end
	elseif ty == "setting" then setting_changed(model, event.setting, event.value, out)
	elseif ty == "settings-move" then
		local order = schema.order()
		local at = table.find(order, model.settings_cursor) or 1
		model.settings_cursor = order[math.clamp(at + event.direction, 1, #order)]
	elseif ty == "settings-activate" then
		local field = schema.field(model.settings_cursor)
		if field.kind == "text" and not event.direction then
			model.field_cursor = text.len(model.cfg.settings[field.id]); focus(model, "setting", out)
		else setting_changed(model, field.id, schema.step(field.id, model.cfg.settings[field.id], event.direction or 1), out) end
	elseif ty == "settings-close" then model.page = nil; refresh(model, false, out)
	elseif ty == "tick" then
		local minutes = model.cfg.settings.poll_minutes
		if minutes > 0 and may_run(model) and model.cfg.now - (model.last_refresh or model.cfg.now) >= minutes * 60 then refresh(model, false, out) end
	elseif ty == "notice" then
		if model.runtime_warning ~= event.warning then
			model.runtime_warning = event.warning
			if event.warning then topic.log(model, "AI", event.warning) end
		end
	elseif ty == "event-failed" then
		local warning = "工作台事件保存失败：" .. tostring(event.error)
		if model.event_warning ~= warning then
			model.event_warning = warning
			topic.log(model, "AI", warning)
		end
	elseif ty == "event-saved" then
		-- Every write reports success; only one that ends a failure changes anything.
		if not model.event_warning then return out, false end
		model.event_warning = nil
	elseif ty == "fetch-page" then
		if event.gen ~= model.fetch_gen then return out, false end
		local added = apply_pending(model, event.pending)
		if type(event.watermark) == "string" then
			model.chat_watermarks[event.chat_id] = event.watermark
			cluster.prune(model, model.cfg.now, tonumber(model.cfg.settings.lookback_days) or 0)
		end
		if event.error then model.problem = append_error(model.problem, event.error) end
		if added > 0 then model.loaded = true end
		-- Each page is a transaction boundary: the next page may only start after
		-- this one is durable.
		emit(out, { type = "save-now" })
	elseif ty == "fetch-search" then
		if event.gen ~= model.fetch_gen then return out, false end
		local added = apply_pending(model, event.pending)
		if event.error then model.problem = append_error(model.problem, event.error) end
		if added > 0 then model.loaded = true; emit(out, { type = "save-now" }) end
	elseif ty == "fetched" then
		if event.gen ~= model.fetch_gen then return out, false end
		if event.error and next(model.pending_clusters) == nil then
			model.loading, model.loading_more = false, false
			model.problem = append_error(model.problem, event.error)
		else
			local more = model.loading_more
			model.me = event.me or model.me
			if event.error then model.problem = append_error(model.problem, event.error) end
			cluster.prune(model, model.cfg.now, tonumber(model.cfg.settings.lookback_days) or 0)
			model.cursors = event.cursors or model.cursors
			local rotation: any = event.rotation
			model.chat_rotation = if rotation then rotation.token else nil
			topic.apply_rules(model)
			reconcile_blocked(model)
			-- Mute preferences are read only for chats still in question, never for
			-- blocked chats or finished topics.
			local chats = topic.mute_chats(model)
			if #chats > 0 then emit(out, { type = "chat-settings", gen = event.gen, ids = chats }) end
			model.loading, model.loading_more, model.loaded = false, false,
				model.loaded or model.problem == nil or #model.topics > 0
			if more and not model.problem then
				model.flash = if update.has_more(model) then "又加载了一页消息，可以继续加载" else "这段时间内的消息都已加载"
			end
			reselect(model, nil)
		end
	elseif ty == "chat-settings" then
		if event.gen and event.gen ~= model.fetch_gen then return out, false end
		-- Keep what is known for chats still in the feed; a chat that was asked
		-- about but could not be read loses its old answer and stays hidden.
		local present, prefs = {}, {}
		for _, it in model.topics do for chat_id in it.buckets do present[chat_id] = true end end
		for id, pref in model.chat_settings or {} do if present[id] then prefs[id] = pref end end
		for _, id in event.ids or {} do prefs[id] = (event.found or {})[id] end
		model.chat_settings = prefs
		if event.error then model.problem = append_error(model.problem, event.error) end
		topic.apply_rules(model)
		reselect(model, nil)
	elseif ty == "read-status" then
		-- Retired: browsing no longer reads message status. In-flight old replies
		-- from a previous build are dropped instead of mutating the feed.
		return out, false
	elseif ty == "thread" and m then
		-- Evidence refresh for one bucket: dedupe by message id, never reorder live data.
		local b = if type(event.bucket) == "string" then m.buckets[event.bucket] else nil
		if not b then return out, false end
		local known = {}
		for _, message in b.messages or {} do known[message.id] = true end
		for _, message in event.messages or {} do
			if type(message) == "table" and type(message.message_id) == "string" and not known[message.message_id] then
				local from = message.sender
				local mine = type(from) == "table" and from.id == model.me
				table.insert(b.messages, { id = message.message_id,
					sender = if mine then "我" elseif type(from) == "table" then tostring(from.name or from.id or "?") else "?",
					time = tostring(message.create_time or ""), content = tostring(message.content or ""),
					deleted = message.deleted == true, mine = mine })
			end
		end
	elseif ty == "image" then
		model.images[event.key] = { path = event.path, failed = event.path == nil, blob = event.blob }
	elseif ty == "analyzed" and m then
		local a = m.analysis
		local request: any = if type(event.request) == "table" then event.request else { gen = event.gen }
		if a.phase ~= "running" or a.gen ~= event.gen or (request.gen ~= nil and request.gen ~= event.gen) then return out, false end
		local stopped = a.stopping == true
		a.stopping = nil
		local auto = m.auto_task == true
		m.auto_task = nil
		local epoch_ok = request.context_epoch == nil or request.context_epoch == m.context_epoch
		local revision_ok = request.revision == nil or request.revision == m.revision
		if stopped then
			-- A stop wins: discard the result and never resurrect a session,
			-- judgment or watermark from the stopped turn.
			a.phase, a.error, a.stage, a.reanalyze = "failed", STOPPED, nil, false
			topic.log(model, "AI", label(m) .. "：已手动停止分析")
		elseif not epoch_ok or not revision_ok or a.reanalyze then
			-- Never keep a judgment or advance a watermark for stale inputs. Only a
			-- turn minted in this process may re-read its own newer evidence; a
			-- reloaded history is never re-authorized.
			a.phase, a.stage, a.reanalyze = "queued", nil, false
			m.auto_task = auto or nil
			if m.bot_profile ~= nil and m.bot_profile ~= "" and m.bot_profile == bot_profile(model) then
				m.urgent = true
			end
		elseif event.error then
			if m.preparation and m.preparation.auto then m.preparation = nil end
			a.phase, a.error, a.stage, a.reanalyze = "failed", event.error, nil, false
			if a.resumed then a.session = nil end
			topic.log(model, "AI", label(m) .. "：分析失败")
		elseif not event.judgment then
			a.phase, a.error, a.stage = "failed", event.error or "AI 返回的判断无效", nil
			if a.resumed then a.session = nil end
			topic.log(model, "AI", label(m) .. "：分析失败")
		else
			a.session, a.run = event.session or a.session, event.run or a.run
			a.phase, a.error, a.stage, a.judgment = "done", nil, nil, event.judgment
			m.auto_task = auto or nil
			local state: any = m
			state.task_workspace_unconfirmed = nil
			m.context, m.preparing, m.preparation = nil, nil, nil
			-- Only a successful analysis may move a bucket's evidence watermark.
			local watermarks = request.watermarks
			if type(watermarks) == "table" then
				if request.resumed then
					for chat_id, id in watermarks do
						local b = m.buckets[chat_id]
						if b then b.watermark = id end
					end
				else
					for chat_id, b in m.buckets do b.watermark = watermarks[chat_id] end
				end
			end
			apply_target_hints(m, event.judgment, out)
			local j = event.judgment
			workbench_event(model, m, "analysis", { chats = (function()
				local list = {}
				for chat_id in m.buckets do table.insert(list, chat_id) end
				table.sort(list)
				return list
			end)(), sender = label(m), why_shown = m.involvement, result = {
				decision = decision(m), priority = j.pri, summary = j.summary, why = j.why,
				draft = "", risk = j.risk, task = table.clone(j.task) } }, out, event.run and event.run.cwd)
			topic.log(model, "AI", label(m) .. "：标记为 " .. j.pri .. "，" .. status.LABELS[j.kind][1])
			request_context(model, m, out)
			-- Your authenticated @bot command confirms handoff, not tool permissions.
			if auto and not stopped and j.kind == "deep" and not m.disposition and m.bot_profile then
				m.auto_task = true
				start_task(model, m, status.task_text(m), out, true)
				topic.log(model, "AI", label(m) .. "：按机器人指令准备任务")
			end
		end
	elseif ty == "clustered" then
		local request = model.cluster_request
		if not request or event.gen ~= request.gen or event.gen ~= model.cluster_gen then return out, false end
		model.cluster_request = nil
		(model :: any).cluster_at = model.cfg.now
		if event.error then
			model.flash = "主题聚类失败，将在下一次刷新时重试：" .. tostring(event.error)
			topic.log(model, "AI", model.flash :: string)
		else
			local routes = event.routes or (type(event.result) == "table" and event.result.routes) or nil
			local batch = event.batch or request.batch
			local result = cluster.apply(model, batch, routes,
				{ new_topic = topic.new, cfg = model.cfg, now = model.cfg.now })
			if not clustered_ok(result) then
				model.flash = tostring(type(result) == "table" and result.reason or "主题聚类结果已过期，未应用")
			else
				topic.apply_rules(model)
				reconcile_blocked(model)
				reselect(model, nil)
				emit(out, { type = "save-now" })
			end
		end
	elseif ty == "context-prepared" and m then
		local c = status.task_context(m)
		if not c or c.phase ~= "model" or c.gen ~= event.gen or c.revision ~= event.revision then return out, false end
		c.needs = event.needs
		if event.error or type(event.prompt) ~= "string" then
			c.phase, c.prompt, c.error = "failed", nil, event.error or "未取得有效的任务上下文"
			model.flash = "上下文判断失败，请在任务卡片重试"
		else
			c.phase, c.prompt, c.error = "ready", event.prompt, nil
		end
	elseif ty == "prepared" and m then
		local p = m.preparation
		if not p or p.stage ~= "model" or p.task ~= nil or p.gen ~= event.gen
			or (event.revision ~= nil and p.revision ~= event.revision) then return out, false end
		m.preparing, m.preparation = nil, nil
		if p.revision ~= m.revision or p.default_workspace_setting ~= model.cfg.settings.workspace
			or p.workspace ~= status.task_workspace(m) or m.hidden then
			model.flash = "任务、消息或目录已变化，请重新确认后再执行"
		elseif event.error then model.flash = "打开任务页失败，请重试"; emit(out, { type = "toast", title = model.flash, detail = event.error })
		else publish_task(model, m, p, event.prompt, out) end
	elseif ty == "task-written" and m then
		local t = m.task
		if not t or t.request_id or t.revision ~= event.revision then return out, false end
		t.request_id, t.workspace, t.default_workspace = event.request_id, event.workspace, event.default_workspace
		emit(out, { type = "save-now" })
		-- An automatic task is opened by the window, with or without a workbench showing.
		if not t.auto then emit(out, { type = "open-task", id = m.id }) end
	elseif ty == "task-write-failed" and m then
		if m.task and m.task.revision == event.revision then m.task.phase = "closed" end
		model.flash = "任务确认保存失败，未启动任务"
		emit(out, { type = "toast", title = model.flash, detail = event.error })
	elseif ty == "tasks" then
		for _, it in model.topics do
			if status.settled(it) or (it.disposition ~= "doing" and not (it.task and it.task.request_id)) then continue end
			local task = event.tasks[it.id]
			local phase = if task then task.state else "closed"
			local raw = if task and type(task.result) == "string" then task.result else nil
			if not it.task then it.task = { phase = "closed", new_messages = 0 } end
			local t = it.task :: types.Task
			-- Historical unversioned attempts are read-only views, never new confirmations.
			local historical = task and task.version ~= 2 and t.request_id == nil
			if task and not historical and (task.version ~= 2 or task.matter_id ~= it.id
				or task.request_id ~= t.request_id or task.revision ~= t.revision) then continue end
			if phase == t.phase and raw == t.raw then continue end
			t.phase, t.raw = phase, raw
			-- A task result is user-only. A cross-chat <reply> is never turned into a
			-- copyable external draft; targets get isolated drafts separately.
			t.result = raw and string.gsub(raw, "%s*</?reply>%s*", "\n") or nil
			if task and t.request_id and raw and (phase == "done" or phase == "closed") then
				emit(out, { type = "workbench-event", event = { type = "task_result", at = model.cfg.now,
					workspace = t.default_workspace, matter_id = it.id, revision = t.revision, request_id = t.request_id,
					data = { task = t.task_text, final = raw, execution_workspace = t.workspace, phase = phase } } })
			end
			if phase == "done" then
				model.flash = "任务本轮结束，请核对结果：" .. label(it)
				topic.log(model, "任务", model.flash :: string)
			end
		end
		reselect(model, nil)
	elseif ty == "spoken" then
		-- Retired reply tracking: a late old callback never mutates a target.
		return out, false
	elseif ty == "bot-event" then
		if not bot_event(model, event.event, out) then return out, false end
	elseif ty == "bot-message" then bot_message(model, event, out)
	elseif ty == "bot-code" then model.bot_code = event.code
	elseif ty == "bot-status" then
		if model.bot_problem == event.error then return out, false end
		model.bot_problem = event.error
		if event.error then topic.log(model, "AI", "机器人事件监听失败：" .. event.error) end
	elseif ty == "continue" or ty == "wake" then
		-- The effect runner woke a queue waiting on cached data or a deadline.
	else return out, false end
	advance(model, out)
	emit(out, { type = "save" })
	return out, true
end

-- Render data, computed from one model snapshot. No storage reads in the UI.
-- `queue` is the observed feed: every non-hidden topic in newest-first order,
-- independent of any stored stage name. Progress is the only current summary.
function update.facts(model: Model): any
	local counts = views.counts(model.topics, model.cfg.settings.bot_profile)
	local defs, running = {}, 0
	for _, v in views.LIST do
		table.insert(defs, { id = v.id, label = if v.id == "bot" then views.bot_label(model.cfg.bot_name) else v.label, count = counts[v.id] })
	end
	local sel = selection(model)
	local counts_by_shelf = views.shelf_counts(model.topics, sel)
	local shelves = {
		{ id = "all", label = "全部议题", count = counts_by_shelf.all },
		{ id = "following", label = "关注", count = counts_by_shelf.following },
		{ id = "shelved", label = "已收起", count = counts_by_shelf.shelved },
	}
	local filters = {}
	for _, f in views.FILTERS do
		sel.filter = f.id
		local count = 0
		for _, it in model.topics do if views.shows(sel, it) then count += 1 end end
		table.insert(filters, { id = f.id, label = f.label, count = count })
	end
	for _, t in model.topics do if t.analysis.phase == "running" then running += 1 end end
	local m = current(model)
	local dialog = topic.find(model, model.dialog)
	if dialog and model.view == "bot" and not views.shows(selection(model), dialog) then dialog = nil end
	local progress = if m then views.progress(m) else {}
	local current_progress = if m then views.current_progress(m) else nil
	return {
		running = running, views = defs, filters = filters, shelves = shelves,
		queue = queue(model),
		has_more = update.has_more(model),
		item = m, dialog_item = dialog,
		progress = progress, current_progress = current_progress,
		progress_sources = if m and current_progress then views.progress_sources(m, current_progress) else {},
	}
end

return update
