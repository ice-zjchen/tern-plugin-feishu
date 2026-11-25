--!strict
-- Model output after JSON decoding. This boundary knows the prompt protocol,
-- not sessions, processes or the workbench's mutable state.
local types = require("./types")
local task_rules = require("./task")

local judgment = {}

-- `target_id` asks the caller to run a fresh isolated draft for that target; the
-- conversation turn itself never carries outbound text.
export type Change = { kind: types.Kind?, target_id: string?, task: string?, workspace: string?, risk: string? }

-- A cross-chat reply position the topic judgment proposes. State verifies both
-- ids belong to the topic before creating a reply target.
export type Position = { chat_id: string, reply_to_id: string, why: string }

-- What a per-target draft request froze: identity, revision and cited scope.
export type DraftRequest = {
	target_id: string, chat_id: string, revision: number, allowed_chat_ids: { string },
}

local KIND_OF: { [string]: types.Kind } = { ignore = "fyi", reply = "reply", deep = "deep" }
local MAX_POSITIONS = 8

local function text_of(value: any): string?
	return if type(value) == "string" and string.find(value, "%S") then value else nil
end

local function trim(value: string): string
	return string.match(value, "^%s*(.-)%s*$") or value
end

local function decision_error(value: any): string
	return "AI 返回的 decision 无效：" .. tostring(value) .. "（应为 ignore、reply 或 deep）。"
end

-- Reply positions are bounded and deduplicated; malformed entries are dropped
-- rather than letting one stray entry discard an otherwise valid judgment. A
-- non-array value proposes nothing (fail closed for outbound targets).
local function positions(value: any): { Position }?
	if type(value) ~= "table" then return nil end
	local out: { Position } = {}
	local seen: { [string]: boolean } = {}
	for _, entry in value do
		if type(entry) == "table" and type(entry.chat_id) == "string" and entry.chat_id ~= ""
			and type(entry.reply_to_id) == "string" and entry.reply_to_id ~= "" then
			local key = entry.chat_id .. "\0" .. entry.reply_to_id
			if not seen[key] and #out < MAX_POSITIONS then
				seen[key] = true
				table.insert(out, { chat_id = entry.chat_id, reply_to_id = entry.reply_to_id,
					why = tostring(entry.why or "") })
			end
		end
	end
	if #out > 0 then
		return out
	end
	return nil
end
function judgment.parse(output: any): (types.Judgment?, string?)
	if type(output) ~= "table" then
		return nil, "AI 返回的判断不是 JSON 对象。"
	end
	local kind = if type(output.decision) == "string" then KIND_OF[output.decision] else nil
	if not kind then
		return nil, decision_error(output.decision)
	end
	local task = if type(output.task) == "table" then output.task else {}
	local summary = tostring(output.summary or "")
	if task.workspace ~= nil and not task_rules.valid_workspace(task.workspace) then
		return nil, "AI 返回的 task.workspace 必须为空字符串或绝对路径。"
	end
	local targets = positions(output.targets)
	local value: types.Judgment = {
		kind = kind,
		pri = if type(output.priority) == "string" and string.match(output.priority, "^P[0-3]$") then output.priority else "P2",
		summary = summary,
		why = tostring(output.why or ""),
		-- Cross-chat analysis is for the user's eyes: any body it emits here is
		-- ignored so a private/group discussion cannot become an outbound draft.
		draft = "",
		risk = text_of(output.risk) or "",
		task = { title = text_of(task.title) or summary, prompt = text_of(task.prompt) or summary, workspace = task.workspace or "" },
		manual = false,
	}
	if targets then
		(value :: any).targets = targets
	end
	return value, nil
end

-- Empty task fields mean no edit in the conversation protocol. A rewritten task
-- always carries its new risk, including an empty string to clear an old one.
-- The conversation never accepts outbound draft text: it only asks for a fresh
-- isolated draft by naming a reply target.
function judgment.change(output: any): (string?, Change?, string?)
	if type(output) ~= "table" then
		return nil, nil, "AI 返回的对话不是 JSON 对象。"
	end
	local kind = nil
	if output.decision ~= nil and output.decision ~= "" then
		kind = if type(output.decision) == "string" then KIND_OF[output.decision] else nil
		if not kind then
			return nil, nil, decision_error(output.decision)
		end
	end
	if text_of(output.draft) then
		return nil, nil, "对话不能直接改写对外回复稿；请指定目标后重新起草。"
	end
	local task = text_of(output.task)
	local risk = text_of(output.risk)
	local target_id = text_of(output.target_id)
	if output.workspace ~= nil and not task_rules.valid_workspace(output.workspace) then
		return nil, nil, "AI 返回的 workspace 必须为空字符串或绝对路径。"
	end
	return tostring(output.reply or ""), {
		kind = kind,
		target_id = target_id,
		task = task,
		workspace = output.workspace,
		risk = if task then risk or "" else risk,
	}, nil
end

-- A per-target draft reply is accepted only for the frozen target, the frozen
-- revision and the exact chats the user selected. Anything else is stale or
-- out of scope and must not reach the target.
function judgment.draft(output: any, request: DraftRequest): (string?, string?)
	if type(output) ~= "table" then return nil, "AI 返回的草稿不是 JSON 对象。" end
	if output.target_id ~= request.target_id then
		return nil, "起草返回的目标与请求不一致。"
	end
	if type(output.revision) ~= "number" or output.revision ~= request.revision then
		return nil, "起草返回的修订号与请求不一致。"
	end
	if type(output.cited_chat_ids) ~= "table" then
		return nil, "起草没有返回引用范围。"
	end
	local allowed: { [string]: boolean } = {}
	for _, id in request.allowed_chat_ids do allowed[id] = true end
	local cited: { [string]: boolean } = {}
	for _, id in output.cited_chat_ids do
		if type(id) ~= "string" or not allowed[id] then
			return nil, "起草引用了未选入的会话。"
		end
		cited[id] = true
	end
	if not cited[request.chat_id] then
		return nil, "起草没有限定在目标会话内。"
	end
	if type(output.draft) ~= "string" then return nil, "起草没有返回正文。" end
	local body = trim(output.draft)
	if body == "" then return nil, "起草没有返回正文。" end
	return body, nil
end

return judgment
