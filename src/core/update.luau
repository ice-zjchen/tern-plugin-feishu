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
type ReplyTarget = types.ReplyTarget
export type Effect = { type: string, [string]: any }
export type Event = { type: string, [string]: any }
local update = {}
-- Actions that resume queue work after an interaction.
local PUMP_ACTIONS = {
	view = true, filter = true, person = true, force = true, retry = true, redraft = true,
	["rule-del"] = true, ["rule-mode"] = true, mute = true, unmute = true, split = true, merge = true,
	["select-target"] = true, ["target-move"] = true, ["confirm-target"] = true, ["handoff-target"] = true,
	["dismiss-target"] = true, cite = true, related = true,
}
local CLUSTER_DEBOUNCE = 45
local STOPPED = "已手动停止分析，按 r 重新分析。"
local FILTERS = { all = true, mine = true, ambient = true, cross = true }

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

-- In-flight draft attempts are scoped to one topic's target: target ids are only
-- unique inside a topic, so two topics both holding "target-1" never collide.
local function draft_key(topic_id: string, target_id: string): string
	return topic_id .. "\0" .. target_id
end
update.draft_key = draft_key

-- Fetching and starting AI turns: always while a workbench shows, otherwise only
-- when background running is allowed. Work already in flight always finishes.
local function may_run(model: Model): boolean
	return model.cfg.visible == true or model.cfg.settings.background == true
end

local function selection(model: Model): views.Selection
	return { view = model.view, person = model.person, filter = model.filter,
		bot_profile = model.cfg.settings.bot_profile }
end

local function current(model: Model): Topic?
	local m = topic.find(model, model.selected)
	return if m and (model.view ~= "bot" or views.shows(selection(model), m)) then m else nil
end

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

local function target_by_id(m: Topic, id: string?): ReplyTarget?
	if not id then return nil end
	for _, t in m.reply_targets do
		if t.target_id == id then return t end
	end
	return nil
end

-- The target the middle pane is acting on: the explicit one, else the first that
-- still needs a reply, else the first. Never invents a target.
local function selected_target(model: Model, m: Topic?): ReplyTarget?
	if not m then return nil end
	local t = target_by_id(m, model.target)
	if t then return t end
	for _, candidate in m.reply_targets do
		if candidate.status == nil then return candidate end
	end
	return m.reply_targets[1]
end

local function normalize_target(model: Model, m: Topic?)
	if not m then
		model.target = nil
		return
	end
	if target_by_id(m, model.target) then return end
	model.target = nil
	local chosen = selected_target(model, m)
	if chosen then model.target = chosen.target_id end
end

-- What the draft editor shows: the selected target's own text, else a deep
-- topic's task, else empty. Topic-level reply novels are never shared.
local function field_text(model: Model, m: Topic?): string
	if not m then return "" end
	local t = selected_target(model, m)
	if t then return t.edit or t.draft or "" end
	return if status.kind(m) == "deep" then status.task_text(m) else ""
end

-- Editing scope is explicit: clicking a target edits that target; clicking the
-- task card edits the topic task even when reply targets exist.
local function editing_target(model: Model, m: Topic?): ReplyTarget?
	if (model :: any).edit_topic then return nil end
	return selected_target(model, m)
end

local function editor_text(model: Model, m: Topic?): string
	if not m then return "" end
	local t = editing_target(model, m)
	if t then return t.edit or t.draft or "" end
	return if status.kind(m) == "deep" then status.task_text(m) else ""
end

local function link_of(model: Model, m: Topic): string?
	local t = selected_target(model, m)
	if t and type(t.link) == "string" and t.link ~= "" then return t.link end
	local b = primary_bucket(m)
	return if b then b.latest_link else nil
end

local function focus(model: Model, mode: string?, out: { Effect })
	model.mode = mode
	-- The draft and the command live on the message page; a phone must show it.
	if mode == "draft" or mode == "command" then model.reading = true end
	local target = if mode == "draft" then editing_target(model, current(model)) else nil
	emit(out, { type = "focus", mode = mode, setting = model.settings_cursor, target_id = if target then target.target_id else nil })
end

local function record(m: Topic, out: { Effect })
	emit(out, { type = "record", ids = status.ids(m), outcome = m.disposition })
end

local function resolve(model: Model, m: Topic, disposition: types.Disposition?, verb: string, out: { Effect })
	local at = index_of(queue(model), m.id)
	model.undo = { kind = "triage", id = m.id, previous = m.disposition }
	m.disposition = disposition
	if disposition ~= "muted" then topic.clear_mute(m) end
	m.auto_task = nil
	m.urgent = nil
	if m.preparation and m.preparation.auto then m.preparing, m.preparation = nil, nil end
	m.revision += 1
	if m.task then m.task.new_messages = 0 end
	record(m, out)
	model.flash = verb .. "：" .. label(m)
	topic.log(model, "你", verb .. "：" .. label(m))
	reselect(model, at)
end

local function emit_open(model: Model, m: Topic, link: string?, out: { Effect })
	if type(link) == "string" and text.is_chat_link(link) then
		emit(out, { type = "open", url = link })
	else
		emit(out, { type = "toast", title = "该消息没有可用的原消息链接", detail = m.id })
	end
end

local function open_message(model: Model, m: Topic, out: { Effect })
	emit_open(model, m, link_of(model, m), out)
end

local function resolve_targets(model: Model, m: Topic, out: { Effect })
	local derived = topic.resolve_targets(m)
	if derived and m.disposition ~= derived then
		m.disposition = (derived :: any)
		m.revision += 1
		record(m, out)
	end
end

-- Copy + jump for one target only. It is never "replied" until you confirm.
local function handoff_target(model: Model, m: Topic, t: ReplyTarget, out: { Effect }): boolean
	if t.status == "replied" or t.status == "dismissed" then return false end
	local reply = t.edit or t.draft or ""
	if not string.find(reply, "%S") or status.stale(m) then
		model.flash = "没有可交接的当前回复稿"
		return false
	end
	emit(out, { type = "copy", text = reply })
	emit_open(model, m, t.link, out)
	t.status, t.handoff_at, t.spoken = "handoff", model.cfg.now, nil
	model.flash = "已复制，去飞书发送：" .. tostring(t.chat_name or "")
	topic.log(model, "你", "已复制并跳转：" .. tostring(t.chat_name or "") .. "（待你确认）")
	emit(out, { type = "save-now" })
	return true
end

local function confirm_target(model: Model, m: Topic, t: ReplyTarget, out: { Effect }): boolean
	if t.status ~= "handoff" then return false end
	t.status, t.spoken = "replied", nil
	model.flash = "已确认回复：" .. tostring(t.chat_name or "")
	emit(out, { type = "save-now" })
	resolve_targets(model, m, out)
	return true
end

local function dismiss_target(model: Model, m: Topic, t: ReplyTarget, out: { Effect }): boolean
	if t.status == "replied" then return false end
	t.status = "dismissed"
	emit(out, { type = "save-now" })
	resolve_targets(model, m, out)
	return true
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
	local m = current(model)
	normalize_target(model, m)
	model.draft_cursor = text.len(field_text(model, m))
	if model.mode == "draft" then focus(model, nil, out) end
	if m then show_images(model, m, out) end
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
	return { me = model.me, others = others, agenda = if model.cfg.settings.use_agenda then model.agenda else nil }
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
	if not may_run(model) and not m.auto_task then return end
	if status.kind(m) ~= "deep" or status.stale(m) or status.settled(m) or m.hidden or m.no_agent
		or status.muted(m)
		or (m.disposition == "doing" and (not m.task or m.task.phase ~= "closed"))
		or (model.mode == "draft" and model.selected == m.id) then return end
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
	resolve(model, m, "doing", "已开始任务", out)
	emit(out, { type = "save-now" })
end

local function start_task(model: Model, m: Topic, task: string?, out: { Effect }, auto: boolean?)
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

local function start_edit(model: Model, m: Topic, out: { Effect })
	if status.settled(m) or m.analysis.phase == "running" or m.disposition == "doing" or status.stale(m) then return end
	m.auto_task = nil
	if m.preparation and m.preparation.auto then m.preparing, m.preparation = nil, nil end
	if not selected_target(model, m) and status.kind(m) ~= "deep" then
		local a = m.analysis
		if not a.judgment then a.phase, a.judgment = "done", status.manual_judgment() end
		if a.judgment and a.judgment.kind == "fyi" then a.judgment.kind = "reply" end
	end
	model.draft_cursor = text.len(editor_text(model, m))
	focus(model, "draft", out)
end

local function start_chat(model: Model, out: { Effect })
	local m = current(model)
	if not m or model.talking or not string.find(model.command, "%S") or not status.can_adjust(m) then return end
	if m.no_agent then model.flash = "这条不交给 AI。按 g 让 AI 分析后再聊"; return end
	m.auto_task = nil
	if m.preparation and m.preparation.auto then m.preparing, m.preparation = nil, nil end
	local said = model.command
	model.command, model.command_cursor, model.talking = "", 0, m.id
	model.chat_request = { id = m.id, gen = next_gen(model), revision = m.revision,
		context_epoch = m.context_epoch, said = said, decision_before = decision(m), stage = "model" }
	table.insert(m.talk, { me = true, text = said })
	model.flash = "AI 正在回答…"
	topic.log(model, "你", "对 AI 说：" .. said)
	emit(out, { type = "save-now" })
	emit(out, { type = "converse", id = m.id, topic = m, gen = model.chat_request.gen, revision = m.revision,
		context_epoch = m.context_epoch, said = said, extras = extras(model, m), current = {
			decision = decision(m), draft = field_text(model, m), task = status.task_text(m), workspace = status.task_workspace(m),
		} })
end

local function primary(model: Model, m: Topic, confirmed: boolean, out: { Effect })
	if status.needs_confirm(m) and not confirmed then
		local j = m.analysis.judgment
		model.flash = if (m :: any).task_workspace_unconfirmed then "旧任务的执行目录无法安全迁移，请核对可见目录并点击确认"
			else "这条涉及" .. (if j then j.risk else "高风险动作") .. "，请点击按钮确认后再执行"
		return
	end
	local action = status.next_action(m).key
	if action == "archive" then
		resolve(model, m, "archived", "已归档", out)
	elseif action == "copy" then
		local t = selected_target(model, m)
		if t and handoff_target(model, m, t, out) then reselect(model, nil) end
	elseif action == "task" then
		start_task(model, m, status.task_text(m), out)
	elseif action == "retry-context" then
		request_context(model, m, out, true)
	elseif action == "jump" then
		if m.task then m.task.new_messages = 0 end
		emit(out, { type = "open-task", id = m.id })
	elseif action == "reopen" then
		if (m :: any).task_workspace_unconfirmed then
			m.disposition = nil
			m.revision += 1
			record(m, out)
			model.flash = "请先核对执行目录，再确认开始新任务"
		else
			start_task(model, m, if m.analysis.judgment then status.task_text(m) else nil, out)
		end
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

local function invalidate_topic_drafts(model: Model, t: Topic)
	for key, request in model.drafting do
		if type(request) == "table" and request.topic_id == t.id then model.drafting[key] = nil end
	end
end

-- Split, merge, mute, stop and rule changes cancel every callback scoped to a
-- topic: no old analysis may install a session/judgment, no old draft may land,
-- and no automatic task may launch afterwards.
local function cancel_topic_callbacks(model: Model, t: Topic, bump: boolean?)
	if bump then topic.bump_epoch(t) end
	if t.analysis.phase == "running" then t.analysis.phase = "queued" end
	t.analysis.stage, t.analysis.error = nil, nil
	t.analysis.reanalyze, t.analysis.stopping = false, nil
	t.preparation, t.preparing, t.auto_task = nil, nil, nil
	invalidate_topic_drafts(model, t)
	if model.chat_request and model.chat_request.id == t.id then
		model.chat_request, model.talking = nil, nil
	end
end

-- Rules changing while fetch or analysis is in flight must not leak a now-blocked
-- chat into a later result.
local function reconcile_blocked(model: Model)
	for _, t in model.topics do
		if t.hidden or t.no_agent or status.muted(t) then
			local drafting = false
			for _, request in model.drafting do
				if type(request) == "table" and request.topic_id == t.id then drafting = true; break end
			end
			local active = t.analysis.phase == "running"
				or (model.chat_request and model.chat_request.id == t.id)
			if active or drafting then
				cancel_topic_callbacks(model, t, true)
			else
				t.preparation, t.preparing, t.auto_task = nil, nil, nil
				invalidate_topic_drafts(model, t)
			end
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
		if model.mode == "draft" or model.mode == "command" then focus(model, nil, out) end
		model.selected, model.reading, model.dialog = nil, nil, nil
		model.command, model.command_cursor = "", 0
	end
	reselect(model, 1)
	lookup_missing_mutes(model, out)
	if id == "chat_scope" or id == "chat_limit" or id == "chat_whitelist" then refresh(model, false, out) end
end

-- The last step of a refresh: read status for what is shown and still open.
local function read_status(model: Model, gen: number, fresh: { string }, out: { Effect })
	local added = 0
	for _, id in fresh do
		local it = topic.find(model, id)
		if it and not it.disposition and not it.hidden then added += 1 end
	end
	local ids = {}
	for _, it in model.topics do
		if not it.hidden and not status.settled(it) then for _, id in status.ids(it) do table.insert(ids, id) end end
	end
	emit(out, { type = "read-status", gen = gen, ids = ids, added = added })
end

local function undo(model: Model, out: { Effect })
	local last = model.undo
	if not last then return end
	model.undo = nil
	if last.kind == "rule" then
		change_rule(model, last.chat_id, last.previous, out)
		model.flash, model.selected = "已撤销会话规则", last.id
		reselect(model, 1)
	else
		local m = topic.find(model, last.id)
		if not m then return end
		m.disposition = last.previous
		m.revision += 1
		record(m, out)
		model.flash = "已撤销：" .. label(m)
		topic.log(model, "你", "撤销了对 " .. label(m) .. " 的操作")
		model.view, model.person, model.selected = "pending", nil, m.id
		model.draft_cursor = text.len(field_text(model, m))
	end
end

-- Stops one running analysis. Before the model starts there is nothing to kill;
-- after, the process is signalled and its callback reports the stop. A stopped
-- topic waits for r: it is never picked up again by the queue on its own.
local function stop_analysis(model: Model, m: Topic, out: { Effect })
	local a = m.analysis
	m.urgent, m.auto_task = nil, nil
	if m.preparation and m.preparation.auto then m.preparing, m.preparation = nil, nil end
	invalidate_topic_drafts(model, m)
	if a.phase ~= "running" or a.stopping then return end
	if a.stage == "model" then
		a.stopping = true
		emit(out, { type = "stop-analysis", id = m.id, gen = a.gen })
		model.flash = "正在停止分析：" .. label(m)
	else
		a.phase, a.stage, a.error, a.reanalyze = "failed", nil, STOPPED, false
		model.flash = "已停止分析：" .. label(m)
		topic.log(model, "你", "停止了对 " .. label(m) .. " 的分析")
	end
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

local function same_citations(a: { string }?, b: { string }?): boolean
	local left = a or {}
	local right = b or {}
	if #left ~= #right then return false end
	local set = {}
	for _, id in left do set[id] = true end
	for _, id in right do if not set[id] then return false end end
	return true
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

local function dirt(model: Model, m: Topic): boolean
	return m.hidden or m.no_agent or status.muted(m)
end

local function ready(model: Model, m: Topic): boolean
	local a = m.analysis
	return a.phase == "queued" and not dirt(model, m) and not m.preparing
		and (not m.disposition or m.disposition == "snoozed")
		and (not a.settle_at or a.settle_at <= model.cfg.now)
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
	if not may_run(model) then return end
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

-- Drafts are per target, isolated, and only for the selected topic. An edited or
-- already decided target is never drafted again.
local function can_draft(model: Model, m: Topic, t: ReplyTarget): boolean
	if m.analysis.phase ~= "done" or status.stale(m) or dirt(model, m) then return false end
	if t.status ~= nil or (t.edit and string.find(t.edit, "%S")) then return false end
	-- Re-draft when evidence changed since the last suggestion.
	if t.draft ~= "" and t.based_on_revision == m.revision then return false end
	return true
end

local function schedule_drafts(model: Model, selected: Topic?, out: { Effect })
	if not may_run(model) or not selected then return end
	if dirt(model, selected) then return end
	for _, t in selected.reply_targets do
		local key = draft_key(selected.id, t.target_id)
		local attempt = model.drafting[key]
		local hold = false
		if attempt then
			if attempt.failed then
				-- A failed draft waits for new evidence/citations or an explicit retry.
				if attempt.revision == selected.revision and attempt.epoch == selected.context_epoch then
					hold = true
				else
					model.drafting[key] = nil
					attempt = nil
				end
			elseif attempt.revision ~= selected.revision or attempt.epoch ~= selected.context_epoch then
				model.drafting[key] = nil
				attempt = nil
			end
		end
		if not hold and not attempt and can_draft(model, selected, t) then
			local gen = next_gen(model)
			model.drafting[key] = { gen = gen, revision = selected.revision, epoch = selected.context_epoch,
				topic_id = selected.id, cited = t.cited_chat_ids }
			emit(out, { type = "draft", id = selected.id, topic = selected, gen = gen, revision = selected.revision,
				target_id = t.target_id, extras = extras(model, selected) })
		end
	end
end

local function advance(model: Model, out: { Effect })
	-- Finish pending image prerequisites and task prerequisites. No nested callback
	-- mutates a topic.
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
		if model.selected == m.id and not m.preparing then request_context(model, m, out) end
		local c = status.task_context(m)
		if c and c.phase == "thread" and (may_run(model) or m.auto_task) then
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
	local chat = model.chat_request
	if chat and chat.stage == "thread" then
		local m = topic.find(model, chat.id)
		if not m then model.chat_request, model.talking = nil, nil
		else
			chat.stage = "model"
			emit(out, { type = "converse", id = m.id, topic = m, gen = chat.gen, revision = chat.revision,
				context_epoch = m.context_epoch, extras = extras(model, m), said = chat.said, current = {
					decision = decision(m), draft = field_text(model, m), task = status.task_text(m),
					workspace = status.task_workspace(m),
				} })
		end
	end
	-- Running work is counted from the model, never by increment/decrement callbacks.
	local active = 0
	for _, m in model.topics do if m.analysis.phase == "running" then active += 1 end end
	-- What you asked for through the bot starts now: no settling, backlog,
	-- concurrency limit, pause or background switch holds it back.
	for _, m in model.topics do
		if m.urgent and m.analysis.phase == "queued" and not m.hidden and not m.preparing then
			begin_analysis(model, m, out)
			active += 1
		end
	end
	local selected = current(model)
	while model.queue_enabled and may_run(model) and active < model.cfg.settings.concurrency do
		local chosen: Topic? = selected
		if not (chosen and ready(model, chosen) and (chosen == selected or not chosen.analysis.backlog)) then
			chosen = nil
			for _, m in views.visible(model.topics, { view = "pending", filter = "all" }) do
				if ready(model, m) and not m.analysis.backlog then chosen = m; break end
			end
		end
		if not chosen then break end
		begin_analysis(model, chosen, out)
		active += 1
	end
	normalize_target(model, selected)
	schedule_cluster(model, out)
	schedule_drafts(model, selected, out)
	-- Timers: settle deadlines and the topicizer debounce share one wake slot.
	local soonest: number? = nil
	for _, m in model.topics do
		local a = m.analysis
		if a.phase == "queued" and a.settle_at and a.settle_at > model.cfg.now then
			soonest = math.min(soonest or a.settle_at, a.settle_at)
		end
	end
	if next(model.pending_clusters) ~= nil and not model.cluster_request and may_run(model) then
		local at = ((model :: any).cluster_at or 0) + CLUSTER_DEBOUNCE
		if at > model.cfg.now then soonest = math.min(soonest or at, at) end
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
	if name == "view" then
		if not views.known(value) then return end
		model.page = nil
		if model.mode then focus(model, nil, out) end
		model.view, model.person, model.selected, model.reading = value, nil, nil, nil
		model.marked = {}
		model.command, model.command_cursor, model.flash = "", 0, nil
		reselect(model, 1)
	elseif name == "filter" then
		if type(value) ~= "string" or not FILTERS[value] then return end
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
	elseif name == "stop-all" then
		local stopped = 0
		for _, it in model.topics do
			it.urgent, it.auto_task = nil, nil
			if it.preparation and it.preparation.auto then it.preparing, it.preparation = nil, nil end
			if it.analysis.phase == "running" then stop_analysis(model, it, out); stopped += 1 end
		end
		if model.cfg.settings.agent_enabled then setting_changed(model, "agent_enabled", false, out) end
		model.flash = "已停止 " .. tostring(stopped) .. " 个分析并暂停自动分析；可在设置中重新开启"
		topic.log(model, "你", model.flash :: string)
	elseif name == "load-more" then refresh(model, true, out)
	elseif name == "settings" then
		focus(model, nil, out)
		model.page = if model.page == "settings" then nil else "settings"
		if not model.page then refresh(model, false, out) end
	elseif name == "undo" then undo(model, out)
	elseif name == "run-command" then start_chat(model, out)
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
	elseif name == "related" then
		if type(value) == "string" and topic.find(model, value) then model.dialog = value end
	elseif name == "mark" then
		if type(value) == "string" then
			local marked = model.marked or {}
			model.marked = marked
			if marked[value] then marked[value] = nil else marked[value] = true end
		end
	elseif not m then return
	elseif name == "mute" then
		if m.disposition ~= "muted" then
			model.undo = nil
			topic.set_muted(model, m.id, true, out)
			cancel_topic_callbacks(model, m)
			invalidate_clusters(model)
			m.auto_task, m.urgent = nil, nil
			model.flash = "已静默：" .. label(m) .. "，将静默吸收新消息"
			topic.log(model, "你", model.flash :: string)
			reselect(model, index_of(queue(model), m.id))
		end
	elseif name == "unmute" then
		if m.disposition == "muted" then
			topic.set_muted(model, m.id, false, out)
			cancel_topic_callbacks(model, m)
			invalidate_clusters(model)
			m.analysis.phase, m.analysis.settle_at, m.analysis.reanalyze = "queued", nil, false
			model.flash = "已解除静默：" .. label(m)
			topic.log(model, "你", model.flash :: string)
			reselect(model, nil)
		end
	elseif name == "split" then
		local ids = {}
		if type(value) == "string" and value ~= "" then table.insert(ids, value)
		else for id in model.marked or {} do table.insert(ids, id) end end
		if #ids == 0 then
			model.flash = "请先选择要拆出的消息"
		else
			local made = topic.split(model, m.id, ids, out)
			cancel_topic_callbacks(model, m)
			if made then cancel_topic_callbacks(model, made) end
			invalidate_clusters(model)
			model.marked = {}
			if made then
				model.selected, model.dialog = made.id, nil
				model.flash = "已拆分为新 Topic"
				reselect(model, nil)
			end
		end
	elseif name == "merge" then
		if type(value) == "string" and value ~= m.id and topic.find(model, value) then
			local blocker = topic.merge_blocker(model, m.id, value)
			if not blocker and topic.merge_topics(model, m.id, value, out) then
				invalidate_clusters(model)
				local merged = topic.find(model, value)
				if merged then cancel_topic_callbacks(model, merged) end
				model.selected, model.marked = value, {}
				model.flash = "已合并到目标 Topic"
				reselect(model, nil)
			elseif blocker then
				model.flash = blocker
				topic.log(model, "你", blocker)
			else
				model.flash = "无法合并这两个 Topic"
			end
		end
	elseif name == "select-target" then
		local t = target_by_id(m, value)
		if t then
			model.target = t.target_id
			model.draft_cursor = text.len(field_text(model, m))
			if model.mode == "draft" then focus(model, nil, out) end
		end
	elseif name == "target-move" then
		local at = nil
		for i, t in m.reply_targets do if t.target_id == model.target then at = i end end
		if #m.reply_targets > 0 then
			local direction = if tonumber(value) == -1 then -1 else 1
			local next_at = math.clamp((at or 0) + direction, 1, #m.reply_targets)
			model.target = m.reply_targets[next_at].target_id
			model.draft_cursor = text.len(field_text(model, m))
		end
	elseif name == "confirm-target" then
		local t = target_by_id(m, value)
		if t then confirm_target(model, m, t, out); reselect(model, nil) end
	elseif name == "handoff-target" then
		local t = target_by_id(m, value)
		if t then handoff_target(model, m, t, out); reselect(model, nil) end
	elseif name == "dismiss-target" then
		local t = target_by_id(m, value)
		if t then dismiss_target(model, m, t, out); reselect(model, nil) end
	elseif name == "cite" then
		local t = selected_target(model, m)
		if t and type(value) == "string" then
			if not m.buckets[value] then return end
			local cited = {}
			local found = false
			for _, id in t.cited_chat_ids do
				if id == value then found = true else table.insert(cited, id) end
			end
			if not found then table.insert(cited, value) end
			t.cited_chat_ids = cited
			-- The old suggestion was built from another source set; it cannot survive.
			t.draft, t.based_on_revision = "", nil
			model.drafting[draft_key(m.id, t.target_id)] = nil
			emit(out, { type = "save-now" })
		end
	elseif name == "open-thread" then focus(model, nil, out); model.dialog = m.id
	elseif name == "primary" or name == "confirm-task" then
		if name ~= "confirm-task" or status.needs_confirm(m) then primary(model, m, name == "confirm-task", out) end
	elseif name == "copy" then
		if status.stale(m) then model.flash = "有新消息，等新的判断出来再复制"
		else
			local t = selected_target(model, m)
			if t and handoff_target(model, m, t, out) then reselect(model, nil) end
		end
	elseif name == "confirm-reply" then
		local t = selected_target(model, m)
		if t then confirm_target(model, m, t, out); reselect(model, nil) end
	elseif name == "archive" then
		if not status.settled(m) then resolve(model, m, "archived", "已归档", out) end
	elseif name == "open-task" then
		if m.disposition == "doing" then
			if m.task then m.task.new_messages = 0 end
			emit(out, { type = "open-task", id = m.id })
		else start_task(model, m, nil, out) end
	elseif name == "force" then
		local a = m.analysis
		if status.settled(m) or a.phase == "running" or (a.judgment and not a.judgment.manual) then return end
		a.judgment, a.force, a.phase, a.backlog, a.settle_at = nil, true, "queued", false, nil
		m.no_agent = false
	elseif name == "snooze" then
		if m.disposition == "snoozed" then
			model.undo, m.disposition = nil, nil
			m.revision += 1; record(m, out)
			model.flash = "已移回待处理：" .. label(m); reselect(model, nil)
		elseif not status.settled(m) and m.disposition ~= "muted" then resolve(model, m, "snoozed", "稍后处理", out) end
	elseif name == "redraft" or name == "retry" then
		-- An explicit retry is the only thing that lifts a latched draft failure.
		for key, request in model.drafting do
			if type(request) == "table" and request.topic_id == m.id and request.failed then
				model.drafting[key] = nil
			end
		end
		if m.analysis.phase == "failed" then m.analysis.phase, m.analysis.settle_at = "queued", nil end
	elseif name == "retry-context" then request_context(model, m, out, true)
	elseif name == "stop" then stop_analysis(model, m, out)
	elseif name == "edit" then
		-- Keyboard edit defaults to a reply target when one exists; the task card
		-- sets the topic scope explicitly via the focus event.
		(model :: any).edit_topic = #m.reply_targets == 0
		start_edit(model, m, out)
	elseif name == "open" then open_message(model, m, out)
	elseif name == "open-chat" then
		if type(value) == "string" and m.buckets[value] then
			emit_open(model, m, m.buckets[value].latest_link, out)
		end
	elseif name == "star" then
		model.flash = "跨群 Topic 请在飞书中按发送者星标"
	elseif name == "hide-chat" or name == "manual-chat" then
		local chat_id = if type(value) == "string" and value ~= "" then value
			elseif selected_target(model, m) then (selected_target(model, m) :: ReplyTarget).chat_id else nil
		if not chat_id then
			local b = primary_bucket(m)
			chat_id = if b then b.chat_id else nil
		end
		if not chat_id then return end
		local mode = if name == "hide-chat" then "hide" else "manual"
		local before = model.cfg.rules[chat_id]
		local rule = if before and before.mode == mode then nil else { mode = mode, name = (m.buckets[chat_id] and m.buckets[chat_id].chat_name) or chat_id }
		model.undo = { kind = "rule", id = m.id, chat_id = chat_id, previous = before }
		change_rule(model, chat_id, rule, out)
		model.flash = if not rule then "已移除规则：" .. chat_id
			elseif mode == "hide" then "不再显示：" .. chat_id else "不再交给 AI 分析：" .. chat_id
		topic.log(model, "你", model.flash :: string)
	end
end

-- A focused field owns character keys; shortcuts never run while it is editing.
local function edit_key(model: Model, key: any, out: { Effect }): boolean
	if key.name == "escape" then focus(model, nil, out); return true end
	local mode = model.mode
	if mode == "setting" then
		if key.name == "enter" then focus(model, nil, out); return true end
		local field = { text = model.cfg.settings[model.settings_cursor], cursor = model.field_cursor }
		local changed = text.key(field, key)
		setting_changed(model, model.settings_cursor, field.text, out)
		model.field_cursor = field.cursor
		return changed
	elseif mode == "command" then
		local m = current(model)
		if m and not status.can_adjust(m) then focus(model, nil, out); return true end
		if key.name == "enter" then focus(model, nil, out); start_chat(model, out); return true end
		local field = { text = model.command, cursor = model.command_cursor }
		local changed = text.key(field, key)
		model.command, model.command_cursor = field.text, field.cursor
		return changed
	end
	local m = current(model)
	if not m or (status.settled(m) or m.analysis.phase == "running" or m.disposition == "doing" or status.stale(m)) then
		focus(model, nil, out); return true
	end
	local before = editor_text(model, m)
	local field = { text = before, cursor = model.draft_cursor }
	local changed = text.key(field, if key.name == "enter" then { name = "paste", text = "\n" } else key)
	if field.text ~= before then
		local t = editing_target(model, m)
		if t then
			-- A target's own text is independent: it does not invalidate other
			-- targets' suggestions or the topic revision.
			t.edit = field.text
		else
			if status.kind(m) == "deep" then m.edits.task = field.text else m.edits.task = nil end
			m.revision += 1
			m.context, m.auto_task = nil, nil
			m.preparing, m.preparation = nil, nil
		end
	end
	model.draft_cursor = field.cursor
	return changed
end

-- Apply an event to the owned model and return effects. `false` means a key did
-- nothing and Tern need not render/save. Every async path validates its generation.
function update.apply(model: Model, event: Event): ({ Effect }, boolean)
	local out: { Effect } = {}
	if model.view == "bot" then
		local selected = topic.find(model, model.selected)
		if selected and not views.shows(selection(model), selected) then
			model.selected, model.reading = nil, nil
			if model.mode == "draft" or model.mode == "command" then focus(model, nil, out) end
			reselect(model, 1)
		end
		local dialog = topic.find(model, model.dialog)
		if dialog and not views.shows(selection(model), dialog) then model.dialog = nil end
	end
	local m = if type(event.id) == "string" then topic.find(model, event.id) else nil
	local ty = event.type
	local editing = if model.mode == "draft" then current(model) else nil
	if ty == "select" or ty == "move" or ty == "read-status" or ty == "setting" then
		model.queue_enabled = true
	elseif ty == "action" and PUMP_ACTIONS[event.name] then
		model.queue_enabled = true
	elseif ty == "init" and not model.loaded then model.queue_enabled = true end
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
		if m and (model.view ~= "bot" or views.shows(selection(model), m)) then
			select_item(model, m.id, out); model.reading = true
			if event.open then open_message(model, m, out) end
		end
	elseif ty == "move" then
		local shown = queue(model)
		if #shown > 0 then select_item(model, shown[math.clamp(index_of(shown, model.selected) + event.direction, 1, #shown)].id, out) end
	elseif ty == "focus" then
		if event.mode == "setting" and schema.known(event.setting) then
			model.settings_cursor = event.setting
			model.field_cursor = text.len(model.cfg.settings[event.setting])
			focus(model, "setting", out)
		elseif event.mode == "command" then
			local selected = current(model)
			if selected and status.can_adjust(selected) then focus(model, "command", out) end
		elseif event.mode == "draft" then
			local selected = current(model)
			if selected then
				if type(event.target) == "string" and target_by_id(selected, event.target) then
					model.target, (model :: any).edit_topic = event.target, false
				elseif event.target == nil then
					(model :: any).edit_topic = true
				else
					return out, false
				end
				start_edit(model, selected, out)
			end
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
			local before = {}; for _, old in model.topics do before[old.id] = true end
			model.me = event.me or model.me
			if event.error then model.problem = append_error(model.problem, event.error) end
			cluster.prune(model, model.cfg.now, tonumber(model.cfg.settings.lookback_days) or 0)
			if event.agenda ~= nil or not model.cfg.settings.use_agenda then model.agenda = event.agenda end
			model.cursors = event.cursors or model.cursors
			local rotation: any = event.rotation
			model.chat_rotation = if rotation then rotation.token else nil
			topic.apply_rules(model)
			reconcile_blocked(model)
			local fresh = {}
			if model.loading_more then
				for _, it in model.topics do
					if not before[it.id] then it.analysis.backlog = true; table.insert(fresh, it.id) end
				end
			end
			-- Mute preferences are read only for chats still in question, never for
			-- blocked chats or finished topics.
			local chats = topic.mute_chats(model)
			if #chats > 0 then
				emit(out, { type = "chat-settings", gen = event.gen, ids = chats, fresh = fresh })
			else
				read_status(model, event.gen, fresh, out)
			end
		end
	elseif ty == "chat-settings" then
		if event.gen and event.gen ~= model.fetch_gen then return out, false end
		-- Keep what is known for chats still in the queue; a chat that was asked
		-- about but could not be read loses its old answer and stays hidden.
		local present, prefs = {}, {}
		for _, it in model.topics do for chat_id in it.buckets do present[chat_id] = true end end
		for id, pref in model.chat_settings or {} do if present[id] then prefs[id] = pref end end
		for _, id in event.ids or {} do prefs[id] = (event.found or {})[id] end
		model.chat_settings = prefs
		if event.error then model.problem = append_error(model.problem, event.error) end
		topic.apply_rules(model)
		if event.gen then read_status(model, event.gen, event.fresh or {}, out) else reselect(model, nil) end
	elseif ty == "read-status" then
		if event.gen ~= model.fetch_gen then return out, false end
		if event.error then model.problem = append_error(model.problem, "已读状态：" .. event.error) end
		for _, it in model.topics do
			if not it.hidden and not status.settled(it) then
				local read: boolean? = true
				for _, id in status.ids(it) do
					if event.found[id] == false then read = false; break elseif event.found[id] == nil then read = nil end
				end
				(it :: any).is_read = read
			end
		end
		if not model.backlog_marked then
			model.backlog_marked = true
			for at, it in views.visible(model.topics, { view = "pending", filter = "all" }) do
				it.analysis.backlog = at > model.cfg.settings.backlog
			end
		end
		if model.loading_more and not model.problem then
			model.flash = if event.added > 0 then "又加载了 " .. tostring(event.added) .. " 条待处理消息，选中后才会分析"
				elseif update.has_more(model) then "这一页没有新的待处理消息，可以继续加载" else "这段时间内的消息都已加载"
		end
		model.loading, model.loading_more, model.loaded = false, false, model.loaded or model.problem == nil or #model.topics > 0
		for _, it in model.topics do
			if status.settled(it) and not (model.undo and model.undo.id == it.id) then
				if it.analysis.session then emit(out, { type = "forget", session = it.analysis.session }); it.analysis.session = nil end
				emit(out, { type = "delete-task", id = it.id })
			elseif not it.hidden then
				for _, t in it.reply_targets do
					if t.status == "handoff" and not t.spoken and model.me then
						emit(out, { type = "spoken", id = it.id, target_id = t.target_id, revision = it.revision,
							chat_id = t.chat_id, me = model.me, since = t.handoff_at or model.cfg.now })
					end
				end
			end
		end
		emit(out, { type = "poll-tasks" })
		reselect(model, nil)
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
			-- Never keep a judgment or advance a watermark for stale inputs.
			a.phase, a.stage, a.reanalyze = "queued", nil, false
			m.auto_task = auto or nil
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
			if model.selected == m.id then model.draft_cursor = text.len(field_text(model, m)) end
			topic.log(model, "AI", label(m) .. "：标记为 " .. j.pri .. "，" .. status.LABELS[j.kind][1])
			request_context(model, m, out)
			-- Your authenticated @bot command confirms handoff, not tool permissions.
			if auto and not stopped and j.kind == "deep" and not m.disposition and m.bot_profile then
				m.auto_task = true
				start_task(model, m, status.task_text(m), out, true)
				topic.log(model, "AI", label(m) .. "：按机器人指令准备任务")
			end
		end
	elseif ty == "drafted" and m then
		local target_key = if type(event.target_id) == "string" then event.target_id else nil
		if not target_key then return out, false end
		local key = draft_key(m.id, target_key)
		local attempt = model.drafting[key]
		if not attempt or attempt.failed or attempt.gen ~= event.gen then return out, false end
		if attempt.topic_id ~= nil and attempt.topic_id ~= m.id then return out, false end
		if attempt.epoch ~= m.context_epoch then
			model.drafting[key] = nil
			return out, false
		end
		local t = target_by_id(m, target_key)
		if not t then
			model.drafting[key] = nil
			return out, false
		end
		if event.error then
			-- Latch the failure to this evidence so unrelated events cannot spin.
			model.drafting[key] = { failed = true, revision = attempt.revision, epoch = attempt.epoch,
				topic_id = attempt.topic_id, cited = attempt.cited }
			model.flash = "对外回复稿生成失败：" .. tostring(event.error)
			return out, true
		end
		model.drafting[key] = nil
		local request: any = if type(event.request) == "table" then event.request else {}
		if t.status ~= nil then return out, false end
		if request.revision == nil or request.revision ~= m.revision then return out, false end
		if type(request.topic_id) == "string" and request.topic_id ~= m.id then return out, false end
		if type(request.target_id) == "string" and request.target_id ~= t.target_id then return out, false end
		if not same_citations(request.cited_chat_ids, t.cited_chat_ids) then return out, false end
		t.draft, t.based_on_revision = tostring(event.draft or ""), (request.revision :: number)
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
				-- A recovered pending batch is new work even when the old snapshot
				-- deliberately did not replay its already-finished analysis queue.
				model.queue_enabled = true
				topic.apply_rules(model)
				reconcile_blocked(model)
				reselect(model, nil)
				emit(out, { type = "save-now" })
			end
		end
	elseif ty == "conversed" then
		local req = model.chat_request
		if not req or req.id ~= event.id or req.gen ~= event.gen or not m then return out, false end
		if req.context_epoch ~= nil and req.context_epoch ~= m.context_epoch then
			model.chat_request, model.talking = nil, nil
			model.flash = "议题已变化，本轮回答已丢弃"
			return out, true
		end
		model.chat_request, model.talking = nil, nil
		local current = req.revision == m.revision
		-- Only a turn still about the current inputs may extend the session.
		if current then m.analysis.session = event.session or m.analysis.session end
		if event.error then table.insert(m.talk, { text = "（失败）" .. event.error }); model.flash = "AI 回答失败"
		else
			table.insert(m.talk, { text = event.reply or "" })
			model.flash = if current then "AI 已回答" else "消息或任务已变化，本轮回答未覆盖当前内容"
			local change = event.change or {}
			local accepted = current
			if not current then
				-- A stale reply stays visible but changes nothing.
			elseif change.kind or (change :: any).target_id or change.task or change.workspace ~= nil then
				local a = m.analysis
				if not a.judgment then a.phase, a.judgment = "done", status.manual_judgment() end
				local j = a.judgment :: types.Judgment
				j.kind = change.kind or j.kind
				-- A chat turn never carries outbound text. It may only ask for a
				-- fresh isolated draft for one target.
				if (change :: any).target_id then
					local t = target_by_id(m, (change :: any).target_id)
					if t and t.status == nil then
						t.draft, t.based_on_revision = "", nil
						local key = draft_key(m.id, t.target_id)
						model.drafting[key] = nil
						local gen = next_gen(model)
						model.drafting[key] = { gen = gen, revision = m.revision, epoch = m.context_epoch,
							topic_id = m.id, cited = t.cited_chat_ids }
						emit(out, { type = "draft", id = m.id, topic = m, gen = gen, revision = m.revision,
							target_id = t.target_id, extras = extras(model, m) })
					end
				end
				if change.task then j.task.prompt, m.edits.task, j.risk = change.task, nil, change.risk or "" end
				if change.workspace ~= nil then
					j.task.workspace, m.edits.workspace, (m :: any).task_workspace_unconfirmed = change.workspace, nil, nil
				end
				m.revision += 1
				m.context, m.preparing, m.preparation, m.auto_task = nil, nil, nil, nil
				request_context(model, m, out)
				if model.selected == m.id then model.draft_cursor = text.len(field_text(model, m)) end
				model.flash = "AI 已更新判断"; reselect(model, nil)
			end
			if accepted then
				workbench_event(model, m, "workbench_chat", { user_said = req.said, decision_before = req.decision_before,
					result = { reply = event.reply or "", decision = decision(m), draft = "",
						task = status.task_text(m), risk = if m.analysis.judgment then m.analysis.judgment.risk else "" } }, out, event.run and event.run.cwd)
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
	elseif ty == "spoken" and m then
		local t = target_by_id(m, event.target_id)
		if t and t.status == "handoff" and m.revision == event.revision
			and type(event.text) == "string" and event.text ~= t.spoken then
			t.spoken, model.flash = event.text, "检测到可能的回复，请确认：" .. event.text
		end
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
	if editing and (model.mode ~= "draft" or model.selected ~= editing.id) then
		local refreshed = topic.find(model, editing.id)
		if refreshed then request_context(model, refreshed, out) end
	end
	advance(model, out)
	emit(out, { type = "save" })
	return out, true
end

-- Render data, computed from one model snapshot. No storage reads in the UI.
function update.facts(model: Model): any
	local counts = views.counts(model.topics, model.cfg.settings.bot_profile)
	local defs, running = {}, 0
	for _, v in views.LIST do
		table.insert(defs, { id = v.id, label = if v.id == "bot" then views.bot_label(model.cfg.bot_name) else v.label, count = counts[v.id] })
	end
	local filters = {}
	for _, f in (views :: any).FILTERS or {} do
		local sel = selection(model)
		sel.filter, sel.person = f.id, nil
		table.insert(filters, { id = f.id, label = f.label, count = #views.visible(model.topics, sel) })
	end
	for _, m in model.topics do if m.analysis.phase == "running" then running += 1 end end
	local m = current(model)
	local dialog = topic.find(model, model.dialog)
	if dialog and model.view == "bot" and not views.shows(selection(model), dialog) then dialog = nil end
	return { running = running, views = defs, filters = filters, queue = queue(model), has_more = update.has_more(model),
		item = m, dialog_item = dialog, target = selected_target(model, m),
		draft = if m then field_text(model, m) else "", reply_draft = if m then field_text(model, m) else "" }
end

return update
