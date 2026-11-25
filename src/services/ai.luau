-- What the workbench asks AI about a Topic: judge it, talk about it, draft one
-- outbound reply per target, and prepare how much chat context a task needs.
-- Prompts come from prompts/. The AI never advances a watermark; it returns the
-- frozen request snapshot and state commits it only when still current.
local tern = require("tern")
local judgment = require("../core/judgment")
local context_plan = require("../core/context")
local markup = require("../shared/markup")
local prompts = require("./prompts")
local omp = require("./omp")
local vision = require("./vision")
local stage = require("./stage")

export type Extras = { me: string?, others: { any }?, agenda: any }
export type Current = { decision: string, draft: string, task: string, workspace: string, targets: { any }? }

-- What one analyze call actually read, so state can accept or discard it whole.
export type Request = {
	gen: number,
	revision: number,
	context_epoch: number,
	resumed: boolean,
	watermarks: { [string]: string },
}

-- What one draft call froze: target, revision and the only chats it may cite.
export type DraftRequest = { target_id: string, revision: number, cited_chat_ids: { string } }

type Notice = (string?) -> ()
type AnalyzeDone = (judgment_full: any?, session: string?, cost: number, err: string?, run: omp.Run?, request: Request?) -> ()
type ChatDone = (string?, judgment.Change?, string?, number, string?, omp.Run?) -> ()
type DraftDone = (string?, number, string?, omp.Run?, DraftRequest?) -> ()

local ai = {}

-- From the authenticated refresh, never inferred from message text or mentions.
local function identity(extras: Extras): any
	return { open_id = extras.me or tern.json.null }
end

local function encode(value: any): string
	return tern.json.encode(value, true)
end

-- The topic's own identity and read-only history links; never its drafts,
-- sessions or mutable work state.
local function head(topic: any): any
	local related = {}
	for _, item in topic.related_topics or {} do
		table.insert(related, {
			id = item.id, title = item.title, settled_at = item.settled_at, reason = item.reason,
		})
	end
	return {
		id = topic.id,
		title = topic.title,
		involvement = topic.involvement,
		signals = topic.signals,
		related_topics = if #related > 0 then related else tern.json.null,
		resolution_hint = if type(topic.resolution_hint) == "string" and topic.resolution_hint ~= ""
			then topic.resolution_hint else tern.json.null,
	}
end

-- Everything the user's own analysis may read: the topic, related history and
-- the per-chat evidence. Cross-chat summary is allowed here because only the
-- user reads it; outbound bodies come from ai.draft's isolated calls.
local function context(topic: any, extras: Extras, evidence: { any }): string
	return encode({
		self = identity(extras),
		topic = head(topic),
		evidence = if #evidence > 0 then evidence else tern.json.array(),
		user_instruction = topic.instruction,
		other_pending_messages = extras.others,
		today_agenda = extras.agenda or prompts.render("analysis", "no_agenda"),
		now = os.date("%Y-%m-%d %H:%M"),
	})
end

local function notes(topic: any, images: number, followup: boolean): string
	local parts = {}
	if #(topic.related_topics or {}) > 0 then
		table.insert(parts, prompts.render("analysis", "note_related"))
	end
	if type(topic.resolution_hint) == "string" and topic.resolution_hint ~= "" then
		table.insert(parts, prompts.render("analysis", "note_resolution"))
	end
	if images > 0 then
		table.insert(parts, prompts.render("analysis", if followup then "note_images_followup" else "note_images_new"))
	end
	if topic.instruction then
		table.insert(parts, prompts.render("analysis", "note_instruction"))
	end
	return table.concat(parts, "\n\n")
end

-- A session continues only when every chat with cached messages has a watermark
-- still present in that slice; otherwise the turn rebuilds from all evidence,
-- including messages absorbed while the topic was silent.
local function resume_after(topic: any): { [string]: string }?
	if not (topic.analysis and topic.analysis.session) then return nil end
	return context_plan.continuation(topic)
end

function ai.analyze(topic: any, extras: Extras, images: { string }, notice: Notice, done: AnalyzeDone): string?
	local a = topic.analysis or {}
	local after = resume_after(topic)
	local resumed = after ~= nil
	local evidence, watermarks = context_plan.evidence(topic, if resumed then { after = after } else nil)
	local request: Request = {
		gen = a.gen or 0,
		revision = topic.revision or 0,
		context_epoch = topic.context_epoch or 0,
		resumed = resumed,
		watermarks = watermarks,
	}
	local prompt
	if resumed then
		prompt = prompts.render("analysis", "followup", {
			notes = notes(topic, #images, true),
			new_evidence = encode({
				self = identity(extras),
				user_instruction = topic.instruction,
				new_evidence = if #evidence > 0 then evidence else tern.json.array(),
				now = os.date("%Y-%m-%d %H:%M"),
			}),
			format = prompts.render("analysis", "format"),
		})
	else
		prompt = prompts.render("analysis", "new", {
			notes = notes(topic, #images, false),
			context = context(topic, extras, evidence),
			format = prompts.render("analysis", "format"),
		})
	end
	return omp.turn({ prompt = prompt, purpose = "analysis", resume = if resumed then a.session else nil, images = images }, notice,
		function(value, session, cost, err, run)
			if err then done(nil, session, cost, err, run, request); return end
			local output = omp.json_in(value or "")
			if not output then
				done(nil, session, cost, "AI 返回的格式不对：" .. string.sub(value or "", 1, 200), run, request)
				return
			end
			local parsed, parse_error = judgment.parse(output)
			done(parsed, session, cost, parse_error, run, request)
		end)
end

-- One turn about a topic, in its analysis session when it has one. The service
-- returns a patch; the caller applies it only if this request is still current.
function ai.converse(topic: any, extras: Extras, current: Current, said: string, notice: Notice, done: ChatDone)
	local session = topic.analysis and topic.analysis.session
	local none = prompts.render("chat", "none")
	local targets = current.targets
	if not targets then
		targets = {}
		for _, target in topic.reply_targets or {} do
			table.insert(targets, {
				target_id = target.target_id, chat_id = target.chat_id,
				chat_name = target.chat_name or target.chat_id, reply_to_id = target.reply_to_id,
				status = target.status, draft = target.draft,
			})
		end
	end
	local prompt = prompts.render("chat", "turn", {
		said = said,
		decision = current.decision,
		task = if current.task ~= "" then current.task else none,
		workspace = encode(current.workspace),
		targets = encode(if #targets > 0 then targets else tern.json.array()),
		context = prompts.render("chat", "context", {
			context = if session then encode({ self = identity(extras) })
				else context(topic, extras, (context_plan.evidence(topic))),
		}),
		format = prompts.render("chat", "format"),
	})
	omp.turn({ prompt = prompt, purpose = "chat", resume = session }, notice, function(value, next_session, cost, err, run)
		if err then
			done(nil, nil, next_session, cost, err, run)
			return
		end
		local output = omp.json_in(value or "")
		if not output then
			-- Plain words are still an answer; the judgment just stays as it is.
			done(value, {}, next_session, cost, nil, run)
			return
		end
		local reply, change, parse_error = judgment.change(output)
		done(reply, change, next_session, cost, parse_error, run)
	end)
end

local function latest_message(topic: any): any?
	local best, bucket_at = nil, nil
	for _, bucket in context_plan.buckets(topic) do
		for _, message in bucket.messages or {} do
			if type(message) == "table" and type(message.id) == "string"
				and (not best or tostring(message.time or "") >= tostring(best.time or "")) then
				best, bucket_at = message, bucket
			end
		end
	end
	return if best then { message = best, bucket = bucket_at } else nil
end

-- Context is attached for a concrete information gap, not topic similarity.
-- The task prompt lists cross-chat chat_id + message_id locators; it never pastes
-- unrelated chats just because they share a topic.
function ai.task_prompt(topic: any, task: string?, plan: context_plan.Plan, needs: context_plan.Answer?, evidence_array: { any }?): string
	assert(plan ~= "unknown", "未确定材料或讨论需求，不能启动任务")
	local header = stage.mark("task", prompts.render("task", "header"))
	local body = task or prompts.render("task", "open")
	if plan == "none" then
		return prompts.render("task", "none", { header = header, task = body })
	end
	local locators = {}
	for _, bucket in context_plan.buckets(topic) do
		local ids, seen_ids = {}, {}
		local function add(id: any)
			if type(id) == "string" and id ~= "" and not seen_ids[id] then
				seen_ids[id] = true
				table.insert(ids, id)
			end
		end
		local triggers = if type(bucket.trigger_ids) == "table" then bucket.trigger_ids else {}
		for index, id in triggers do
			if index <= 3 then add(id) end
		end
		add(context_plan.latest_id(bucket))
		if #ids > 0 then
			table.insert(locators, prompts.render("task", "chat_locator", {
				chat_name = tostring(bucket.chat_name or bucket.chat_id),
				chat_id = bucket.chat_id,
				message_ids = table.concat(ids, " / "),
			}))
		end
	end
	local material_required = plan == "message" or (needs ~= nil and needs.materials.choice == "required")
	local material_locators, seen = {}, {}
	if task and material_required then
		for _, evidence in evidence_array or {} do
			if evidence.selected == true and evidence.status == "inspected" then
				local source_id = evidence.source_message_id
				local chat_id = tostring(evidence.chat_id or "")
				local key = chat_id .. "\0" .. tostring(source_id)
				if type(source_id) == "string" and not seen[key] then
					seen[key] = true
					local bucket = topic.buckets and topic.buckets[chat_id]
					table.insert(material_locators, prompts.render("task", "material_locator", {
						chat_name = tostring((bucket and bucket.chat_name) or chat_id),
						chat_id = chat_id,
						message_id = source_id,
					}))
				end
			end
		end
	end
	local guidance = {}
	if not task then
		table.insert(guidance, prompts.render("task", "manual"))
	else
		if material_required then
			table.insert(guidance, prompts.render("task", "message"))
		end
		if plan == "conversation" then table.insert(guidance, prompts.render("task", "conversation")) end
	end
	local latest = latest_message(topic)
	local referenced = task ~= nil and latest ~= nil and context_plan.has_locator(task, latest.message.id)
	local trigger = ""
	if not referenced and latest then
		table.insert(guidance, "")
		trigger = prompts.render("task", "trigger", {
			chat_name = tostring(latest.bucket.chat_name or latest.bucket.chat_id),
			sender = tostring(latest.message.sender or ""),
			time = tostring(latest.message.time or ""),
			-- A message must not be able to close the block it is quoted in.
			content = (string.gsub(markup.clean(tostring(latest.message.content or "")), "</?feishu_messages>", "")),
		})
	end
	return prompts.render("task", "attached", {
		header = header,
		title = tostring(topic.title or ""),
		guidance = table.concat(guidance, "\n"),
		task = body,
		locators = table.concat(locators, "\n"),
		material_locators = table.concat(material_locators, "\n"),
		now = os.date("%Y-%m-%d %H:%M") :: string,
		trigger = trigger,
	})
end

-- Judge the current task before confirmation, independently of initial analysis.
-- A fresh, disposable session cannot inherit unrelated triage context.
function ai.prepare_task(topic: any, task: string?, notice: Notice, done: (string?, number, string?, context_plan.Answer?) -> ())
	if not task then
		done(ai.task_prompt(topic, nil, "message"), 0, nil, nil)
		return
	end
	local evidence_array = vision.describe(topic, nil, task)
	local total_cost = 0
	local function judge_needs(evidence: { any }, done_judging: (context_plan.Answer?, string?) -> ())
		local input = {
			state = {
				task = task,
				topic = { id = topic.id, title = topic.title, involvement = topic.involvement },
				evidence = (context_plan.evidence(topic)),
				evidence_array = evidence,
			},
			questions = {
				materials = {
					type = "choice", instructions = prompts.render("context", "materials"),
					criteria = {
						required = prompts.render("context", "materials_required"),
						not_required = prompts.render("context", "materials_not_required"),
						unknown = prompts.render("context", "materials_unknown"),
					},
				},
				discussion = {
					type = "choice", instructions = prompts.render("context", "discussion"),
					criteria = {
						required = prompts.render("context", "discussion_required"),
						not_required = prompts.render("context", "discussion_not_required"),
						unknown = prompts.render("context", "discussion_unknown"),
					},
				},
			},
		}
		local prompt = prompts.render("context", "turn", { input = encode(input) })
		omp.turn({ prompt = prompt, purpose = "relevance", ephemeral = true }, notice, function(_value, _session, cost, err, run)
			total_cost += cost
			local answer, parse_error = context_plan.parse(run and run.context_judgment)
			done_judging(answer, err or parse_error)
		end)
	end
	local function finish(answer: context_plan.Answer?, err: string?)
		if not answer then done(nil, total_cost, err or "未取得有效的材料与讨论需求判断", nil); return end
		local blocker = err or context_plan.blocker(answer, evidence_array)
		if blocker then done(nil, total_cost, blocker, answer); return end
		done(ai.task_prompt(topic, task, answer.plan, answer, evidence_array), total_cost, nil, answer)
	end
	if context_plan.use_vision(evidence_array) then
		-- Selected screenshots go straight to the configured vision role: one
		-- turn observes pixels (or reuses facts) and decides both needs.
		vision.assess(topic, task, notice, function(evidence, cost, needs, vision_error)
			evidence_array, total_cost = evidence, total_cost + cost
			local answer, parse_error = context_plan.from_vision(needs)
			finish(answer, vision_error or parse_error)
		end)
	else
		-- No task-selected pictures: typed questions through the judge role.
		judge_needs(evidence_array, finish)
	end
end

-- One isolated draft per reply target. The call sees the target chat's own
-- bucket plus the chats the user explicitly selected for that target; it never
-- sees other buckets, the topic summary, related history, sessions or drafts.
function ai.draft(topic: any, target_id: string, _extras: Extras, notice: Notice, done: DraftDone): string?
	local target = nil
	for _, candidate in topic.reply_targets or {} do
		if candidate.target_id == target_id then target = candidate end
	end
	if not target then
		done(nil, 0, "回复目标不存在或已移除。", nil, nil)
		return nil
	end
	if target.status ~= nil then
		done(nil, 0, "该回复目标已处理，不再改写草稿。", nil, nil)
		return nil
	end
	local chat_id = tostring(target.chat_id or "")
	local bucket = topic.buckets and topic.buckets[chat_id]
	if not bucket then
		done(nil, 0, "回复目标所属会话已不在议题中。", nil, nil)
		return nil
	end
	local scope = context_plan.draft_scope(topic, target)
	local allowed_list = scope.chat_ids
	local revision = topic.revision or 0
	local evidence = scope.evidence
	local target_message = nil
	for _, message in bucket.messages or {} do
		if type(message) == "table" and message.id == target.reply_to_id then target_message = message end
	end
	if not target_message then
		done(nil, 0, "目标消息不在议题证据中，请刷新后重试。", nil, nil)
		return nil
	end
	local input = {
		target = {
			target_id = target.target_id,
			chat_id = chat_id,
			chat_name = tostring(bucket.chat_name or chat_id),
			reply_to_id = target.reply_to_id,
			link = target.link,
			revision = revision,
		},
		target_message = {
			message_id = target_message.id,
			sender = tostring(target_message.sender or ""),
			time = tostring(target_message.time or ""),
			content = markup.clean(tostring(target_message.content or "")),
			mine = target_message.mine == true,
		},
		evidence = evidence,
		now = os.date("%Y-%m-%d %H:%M"),
	}
	local request: DraftRequest = { target_id = target.target_id, revision = revision, cited_chat_ids = scope.cited_chat_ids }
	local frozen: judgment.DraftRequest = {
		target_id = target.target_id, chat_id = chat_id, revision = revision, allowed_chat_ids = allowed_list,
	}
	local prompt = prompts.render("draft", "turn", { input = encode(input) })
	return omp.turn({ prompt = prompt, purpose = "draft", ephemeral = true }, notice,
		function(value, _session, cost, err, run)
			if err then done(nil, cost, err, run, request); return end
			local output = omp.json_in(value or "")
			if not output then
				done(nil, cost, "AI 返回的草稿格式不对：" .. string.sub(value or "", 1, 200), run, request)
				return
			end
			local body, parse_error = judgment.draft(output, frozen)
			done(body, cost, parse_error, run, request)
		end)
end

return ai
