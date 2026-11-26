--!strict
-- Model output after JSON decoding. This boundary knows the prompt protocol,
-- not sessions, processes or the workbench's mutable state.
local types = require("./types")
local task_rules = require("./task")

local judgment = {}

local KIND_OF: { [string]: types.Kind } = { ignore = "fyi", reply = "reply", deep = "deep" }

local function text_of(value: any): string?
	return if type(value) == "string" and string.find(value, "%S") then value else nil
end

local function decision_error(value: any): string
	return "AI 返回的 decision 无效：" .. tostring(value) .. "（应为 ignore、reply 或 deep）。"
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
	return value, nil
end

return judgment
