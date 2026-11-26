--!strict
-- Everything derived from one topic: its status, what `a` does, the per-target
-- reply state machine, and the rules that decide what may be edited, adjusted
-- or started. The UI and update logic both ask here.
local types = require("./types")

type Topic = types.Topic
type ReplyTarget = types.ReplyTarget

local status = {}

-- Label and display tone for every topic status.
local LABELS: { [string]: { string } } = {
	observed = { "已观测", "muted" },
	queued = { "待分析", "muted" },
	manual = { "不交给 AI", "muted" },
	running = { "分析中", "info" },
	failed = { "分析失败", "warning" },
	deep = { "待执行", "muted" },
	reply = { "待回复", "muted" },
	fyi = { "可忽略", "muted" },
	snoozed = { "稍后", "muted" },
	handoff = { "待你发送", "accent" },
	task_starting = { "任务启动中", "muted" },
	task_working = { "任务执行中", "muted" },
	task_waiting = { "任务等你回复", "warning" },
	task_done = { "本轮结束 / 待确认", "warning" },
	task_closed = { "任务页已关闭", "warning" },
	archived = { "已归档", "muted" },
	replied = { "已回复", "muted" },
	muted = { "已静默", "muted" },
}
status.LABELS = LABELS

-- Automated completion: a judgment exists, no task is active, and at least one
-- reply target exists with all targets replied or dismissed. Fresh or zero-target
-- topics never settle themselves.
function status.derived_replied(t: Topic): boolean
	if t.disposition ~= nil then return false end
	if t.analysis.judgment == nil then return false end
	if #t.reply_targets == 0 then return false end
	if t.task and (t.task.phase == "starting" or t.task.phase == "working" or t.task.phase == "waiting") then
		return false
	end
	for _, target in t.reply_targets do
		if target.status ~= "replied" and target.status ~= "dismissed" then return false end
	end
	return true
end

-- What a queue row shows as its state. Ordinary topics are observed, never
-- demanded: without a historical judgment or an explicit bot turn they read as
-- observed whatever an old analysis phase said.
function status.of(t: Topic): string
	local d = t.disposition
	if d == "doing" then
		return "task_" .. (if t.task then t.task.phase else "closed")
	elseif d then
		return d
	elseif status.derived_replied(t) then
		return "replied"
	end
	local a = t.analysis
	local explicit = t.bot_profile ~= nil or t.instruction ~= nil
	if a.phase == "done" then
		return if a.judgment then a.judgment.kind else "observed"
	elseif a.phase == "running" then
		return "running"
	elseif a.phase == "failed" and explicit then
		return "failed"
	elseif a.phase == "queued" and explicit then
		return "queued"
	elseif t.no_agent then
		return "manual"
	end
	return "observed"
end

-- Finished with: nothing about it changes any more. `muted` is not settled.
function status.settled(t: Topic): boolean
	return t.disposition == "archived" or t.disposition == "replied" or status.derived_replied(t)
end

function status.muted(t: Topic): boolean
	return t.disposition == "muted"
end

function status.unread(t: Topic): boolean
	if status.settled(t) or status.muted(t) then return false end
	if t.is_read == true then return false end
	if t.is_read == false then return true end
	for _, bucket in t.buckets do
		if bucket.unread_count > 0 then return true end
	end
	return false
end

-- A task that needs you back: it asked something, finished, was closed, or the
-- chat went on after it started.
function status.task_needs_me(t: Topic): boolean
	local task = t.task
	if t.disposition ~= "doing" then return false end
	return task == nil or task.phase == "waiting" or task.phase == "done" or task.phase == "closed"
		or task.new_messages > 0
end

-- The judgment on screen predates messages that came in since.
function status.stale(t: Topic): boolean
	local a = t.analysis
	return a.judgment ~= nil and not a.judgment.manual and not t.no_agent
		and (a.phase == "queued" or a.phase == "running" or a.phase == "failed")
end

-- The 待处理 view: untriaged, not ignorable, not silent, not auto-completed.
function status.pending(t: Topic): boolean
	return not t.hidden and t.disposition == nil and not status.muted(t)
		and not status.derived_replied(t) and status.of(t) ~= "fyi"
end

-- The 待处理 view also admits tasks waiting on you.
function status.needs_me(t: Topic): boolean
	return status.pending(t) or (not t.hidden and not status.muted(t) and status.task_needs_me(t))
end

-- The `/` box talks to the analysis session, which can't reach a task in a tab.
function status.can_adjust(t: Topic): boolean
	return not status.settled(t) and not status.muted(t) and t.disposition ~= "doing" and not status.stale(t)
end

-- The reply or task text can be edited.
function status.editable(t: Topic): boolean
	return t.analysis.judgment ~= nil and not status.settled(t) and not status.muted(t) and t.disposition ~= "doing"
end

-- Editing can start: a topic without a judgment gets a blank one to write into.
function status.can_edit(t: Topic): boolean
	return not status.settled(t) and not status.muted(t) and t.analysis.phase ~= "running"
		and t.disposition ~= "doing" and not status.stale(t)
end

function status.kind(t: Topic): types.Kind?
	local j = t.analysis.judgment
	return if j then j.kind else nil
end

-- Per-target state: nil is still waiting for you.
function status.target_state(target: ReplyTarget): string
	return target.status or "pending"
end

function status.target_label(target: ReplyTarget): string
	local state = status.target_state(target)
	if state == "handoff" then return "待你发送" end
	if state == "replied" then return "已回复" end
	if state == "dismissed" then return "已忽略" end
	return "待回复"
end

export type TargetAction = { key: string, label: string }

function status.target_action(target: ReplyTarget): TargetAction
	local state = status.target_state(target)
	if state == "handoff" then return { key = "confirm-reply", label = "确认已回复" } end
	if state == "replied" then return { key = "none", label = "已回复" } end
	if state == "dismissed" then return { key = "none", label = "已忽略" } end
	return { key = "copy", label = "复制并去回复" }
end

-- Draft the UI shows for one target (edit wins over model text).
function status.target_text(target: ReplyTarget): string
	return if target.edit ~= nil then target.edit else target.draft
end

-- A draft may be produced only for an open target of a live topic.
function status.can_draft(t: Topic, target: ReplyTarget?): boolean
	return target ~= nil and not status.settled(t) and not status.muted(t) and target.status == nil
end

function status.target(t: Topic, target_id: string?): ReplyTarget?
	if target_id then
		for _, target in t.reply_targets do
			if target.target_id == target_id then return target end
		end
		return nil
	end
	for _, target in t.reply_targets do
		if target.status == nil then return target end
	end
	for _, target in t.reply_targets do
		if target.status == "handoff" then return target end
	end
	return t.reply_targets[1]
end

-- The reply text for a target, else the legacy single draft.
function status.reply_text(t: Topic, target_id: string?): string
	local target = status.target(t, target_id)
	if target then return status.target_text(target) end
	local j = t.analysis.judgment
	return if j then j.draft else ""
end

function status.task_text(t: Topic): string
	local j = t.analysis.judgment
	return t.edits.task or (if j then j.task.prompt else "")
end

function status.task_workspace(t: Topic): string
	local j = t.analysis.judgment
	return t.edits.workspace or (if j then j.task.workspace else "")
end

-- Context is transient and belongs to the exact task/topic revision on screen.
function status.task_context(t: Topic): types.TaskContext?
	local c = t.context
	return if c and status.kind(t) == "deep" and not status.stale(t)
		and c.revision == t.revision and c.task == status.task_text(t) then c else nil
end

-- What the editor shows: a deep topic's task, else its first reply.
function status.field_text(t: Topic, target_id: string?): string
	return if status.kind(t) == "deep" then status.task_text(t) else status.reply_text(t, target_id)
end

-- A hard-to-undo request only starts from the button, never from `a`.
function status.needs_confirm(t: Topic): boolean
	local j = t.analysis.judgment
	return not status.stale(t) and not status.settled(t) and not status.muted(t) and t.disposition ~= "doing"
		and j ~= nil and j.kind == "deep" and (t.task_workspace_unconfirmed == true or string.find(j.risk, "%S") ~= nil)
end

export type Action = { key: string, label: string }

-- What `a` does, and what its button says. Per-target copy/confirm is driven by
-- status.target_action; this is the topic-level default.
function status.next_action(t: Topic): Action
	local s = status.of(t)
	if s == "task_done" then
		return { key = "jump", label = "回到任务继续" }
	elseif s == "task_closed" then
		return { key = "reopen", label = "重新开始任务" }
	elseif s == "task_waiting" then
		return { key = "jump", label = "去任务页回答" }
	elseif t.disposition == "doing" then
		return { key = "jump", label = "查看任务" }
	elseif t.preparing then
		return { key = "none", label = "准备任务…" }
	elseif s == "muted" then
		return { key = "none", label = "已静默" }
	elseif s == "handoff" then
		return { key = "copy", label = "再次复制并去飞书" }
	elseif status.settled(t) then
		return { key = "none", label = status.LABELS[s][1] }
	end
	local j = t.analysis.judgment
	if not j then
		return { key = "none", label = "等待判断" }
	elseif status.stale(t) then
		return { key = "none", label = "等待新判断" }
	elseif j.kind == "deep" then
		local c = status.task_context(t)
		if not c or c.phase == "thread" or c.phase == "model" then
			return { key = "none", label = "判断任务上下文…" }
		elseif c.phase == "failed" then
			return { key = "retry-context", label = "重试上下文判断" }
		end
		return { key = "task", label = "开始任务" }
	elseif j.kind == "fyi" then
		return { key = "archive", label = "归档" }
	end
	local target = status.target(t)
	if target and target.status == nil then
		return { key = "copy", label = if string.find(status.target_text(target), "%S") then "复制并去回复" else "去飞书回复" }
	end
	return { key = "copy", label = if string.find(status.reply_text(t), "%S") then "复制并去回复" else "去飞书回复" }
end

-- Every message id the topic holds, for outcomes and read status.
function status.ids(t: Topic): { string }
	local ids, seen = {}, {}
	for _, bucket in t.buckets do
		for _, id in bucket.message_ids do
			if not seen[id] then seen[id] = true; table.insert(ids, id) end
		end
	end
	return ids
end

-- How many messages a topic holds across its buckets.
function status.message_count(t: Topic): number
	local count = 0
	for _, bucket in t.buckets do
		count += math.max(#bucket.message_ids, #bucket.messages)
	end
	return count
end

-- Whether a message is one of those that put this topic in the queue.
function status.is_trigger(t: Topic, id: string): boolean
	for _, bucket in t.buckets do
		if table.find(bucket.trigger_ids, id) then return true end
		for _, message in bucket.messages do
			if message.id == id and message.trigger == true then return true end
		end
	end
	return false
end

-- Why a topic is back: an own message after a trigger.
function status.followup(t: Topic): string?
	if t.reopened then return t.reopened end
	local messages = {}
	for _, bucket in t.buckets do
		for _, message in bucket.messages do table.insert(messages, message) end
	end
	table.sort(messages, function(a: types.ThreadMessage, b: types.ThreadMessage): boolean
		if a.time ~= b.time then return a.time < b.time end
		return a.id < b.id
	end)
	local seen_trigger = false
	for _, message in messages do
		if status.is_trigger(t, message.id) then
			seen_trigger = true
		elseif seen_trigger and message.mine then
			return "你回复后有新消息"
		end
	end
	return nil
end

-- A blank judgment for writing a reply yourself.
function status.manual_judgment(): types.Judgment
	return {
		kind = "reply", pri = "P2", summary = "", why = "", draft = "", risk = "",
		task = { title = "", prompt = "", workspace = "" }, manual = true,
	}
end

return status
