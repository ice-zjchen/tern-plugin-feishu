-- Headless omp turns with purpose-specific launch policy and output evidence.
local tern = require("tern")
local settings = require("../shared/settings")
local launch = require("./launch")
local prompts = require("./prompts")
local stage = require("./stage")
local text = require("../shared/text")
local context_trace = require("../core/context_trace")
local cluster = require("../core/cluster")
local ai_error = require("../shared/ai_error")
local proc = require("./proc")

local omp = {}

local MAX_STEPS = 30

-- What a turn is for, and which setting picks its model ("" keeps omp's default).
export type Purpose = "analysis" | "relevance" | "vision" | "cluster"
local MODEL_SETTING: { [string]: string } = {
	analysis = "model_analysis",
	relevance = "model_relevance",
	cluster = "model_cluster",
}

-- A setting that older plugin versions do not define yet must not break analysis.
local function setting(id: string): string
	local ok, value = pcall(settings.get, id)
	return if ok and type(value) == "string" then value else ""
end

export type Turn = {
	prompt: string,
	purpose: Purpose,
	-- A session to continue; nil starts a new one.
	resume: string?,
	-- Paths relative to the plugin data folder.
	images: { string }?,
	-- No session file at all: for one-off judgments nothing should resume.
	ephemeral: boolean?,
	-- Replaces the default system prompt for specialized, non-triage turns.
	system_prompt: string?,
}

export type Step = { tool: string, target: string?, failed: boolean? }
-- A record of the run taken from what omp reports, not from what the model says it did.
export type Run = {
	steps: { Step }, more_steps: number, model: string?, provider: string?, thinking: string?,
	cwd: string?, skills: string?, incremental: boolean?, seconds: number?, cost: number?, at: string?,
	context_judgment: any,
}

-- `error_kind` is `auth` | `service` | `content`; `retry_after` is the server's
-- requested delay in seconds when the failure named one.
export type Done = (text: string?, session: string?, cost: number, err: string?, run: Run?, error_kind: string?, retry_after: number?) -> ()

-- A positive duration in seconds from a structured event field.
local function seconds(value: any): number?
	local n = tonumber(value)
	return if n and n > 0 then n else nil
end

local function millis(value: any): number?
	local n = tonumber(value)
	return if n and n > 0 then math.ceil(n / 1000) else nil
end

local function retry_hint(value: any): number?
	if type(value) ~= "table" then return nil end
	return seconds(value.retryAfter) or seconds(value.retry_after)
		or seconds(value.retryAfterSeconds) or seconds(value.retry_after_seconds)
		or millis(value.retryAfterMs) or millis(value.retry_after_ms)
end

-- An HTTP status on a provider error object is more precise than its text.
local function status_kind(value: any): string?
	if type(value) ~= "table" then return nil end
	local code = tonumber(value.status) or tonumber(value.statusCode)
	if code == 401 or code == 403 then return "auth" end
	if code == 429 or (code ~= nil and code >= 500 and code < 600) then return "service" end
	return nil
end

-- A process/model failure is retried as a service failure unless the text names
-- an auth problem. Only a parsed-but-invalid response is a content failure, and
-- that contract is decided by the consumer, not here.
local function failure_kind(message: string, fallback: string): string
	local kind = cluster.classify_error(message)
	return if kind == "content" then fallback else kind
end

-- A model's string field when it says something, else nil.
function omp.text_of(value: any): string?
	return if type(value) == "string" and string.find(value, "%S") then value else nil
end

-- The JSON object in a model's text, tolerating a code fence or stray words around it.
function omp.json_in(s: string): any
	local from = string.find(s, "{", 1, true)
	local to: number? = nil
	for at = #s, 1, -1 do
		if string.byte(s, at) == 125 then
			to = at
			break
		end
	end
	if not from or not to or to < from then
		return nil
	end
	local ok, value = pcall(tern.json.decode, string.sub(s, from, to))
	return if ok and type(value) == "table" then value else nil
end

-- What one tool call was about, in a form safe to show: where it looked, else what
-- it said it was doing. Never its code or command, which can hold anything.
local function step_of(part: any): any
	local arguments = if type(part.arguments) == "table" then part.arguments else {}
	local target = nil
	for _, key in { "path", "url", "query", "pattern", "title" } do
		target = target or omp.text_of(arguments[key])
	end
	target = target or omp.text_of(part.intent)
	return { tool = tostring(part.name or "?"), target = target and text.clip(text.flat(target), 120), id = part.id }
end

-- omp's JSON event stream: session id, last assistant text, total cost, failure, run record.
local function read_events(stdout: string): (string?, string?, number, string?, Run, number?, string?)
	local session, said, cost, failure, retry_after, error_kind = nil, nil, 0, nil, nil, nil
	local run: any = { steps = {}, more_steps = 0 }
	local by_call: { [any]: any } = {}
	local trace = context_trace.new()
	for line in string.gmatch(stdout, "[^\n]+") do
		local ok, event = pcall(tern.json.decode, line)
		if ok and type(event) == "table" then
			retry_after = retry_hint(event) or retry_hint(event.message) or retry_hint(event.error) or retry_after
			error_kind = status_kind(event.error) or error_kind
			if event.type == "session" and type(event.id) == "string" then
				session = event.id
			elseif event.type == "thinking_level_changed" then
				run.thinking = omp.text_of(event.thinkingLevel) or run.thinking
			elseif event.type == "turn_end" and type(event.message) == "table" then
				local message = event.message
				run.model = omp.text_of(message.model) or run.model
				run.provider = omp.text_of(message.provider) or run.provider
				local content = if type(message.content) == "table" then message.content else {}
				local parts = {}
				for _, part in content do
					if type(part) == "table" and part.type == "toolCall" then
						context_trace.call(trace, part)
						run.context_judgment = trace.answer
						if #run.steps < MAX_STEPS then
							local step = step_of(part)
							table.insert(run.steps, step)
							by_call[step.id] = step
						else
							run.more_steps += 1
						end
					elseif type(part) == "table" and part.type == "text" and type(part.text) == "string" then
						table.insert(parts, part.text)
					end
				end
				for _, result in (if type(event.toolResults) == "table" then event.toolResults else {}) do
					local step = type(result) == "table" and by_call[result.toolCallId]
					if step then
						step.failed = result.isError == true
					end
					if type(result) == "table" and trace.calls[result.toolCallId] then
						local value = nil
						for _, part in result.content or {} do
							if part.type == "text" and type(part.text) == "string" then
								local parsed = omp.json_in(part.text)
								if parsed and type(parsed.materials) == "table" and type(parsed.discussion) == "table" then value = parsed end
							end
						end
						context_trace.result(trace, result.toolCallId, result.isError == true, value)
						run.context_judgment = trace.answer
					end
				end
				local usage = message.usage
				if type(usage) == "table" and type(usage.cost) == "table" then
					cost += tonumber(usage.cost.total) or 0
				end
				if message.stopReason == "error" then
					failure = tostring(message.errorMessage or "模型调用失败")
					error_kind = status_kind(message.error) or error_kind
					retry_after = ai_error.retry_after(failure) or retry_hint(message.error)
						or retry_hint(message) or retry_after
				end
				if #parts > 0 then
					said = table.concat(parts)
				end
			end
		end
	end
	for _, step in run.steps do
		step.id = nil
	end
	return session, said, cost, failure, run, retry_after, error_kind
end


-- Runs one turn and returns its stop token (nil when nothing was started).
-- `notice` gets the workspace fallback warning (or nil); `done` gets the
-- assistant's final text, the session, the cost and the run record.
local function run_turn(turn: Turn, notice: (string?) -> (), done: Done, program: string, native_lock: boolean): string?
	local resume = if stage.isolated(turn.purpose) then nil else turn.resume
	local prepared, env = pcall(launch.prepare, turn.purpose)
	if not prepared then
		done(nil, resume, 0, "无法准备 AI 运行目录或配置：" .. tostring(env), nil, "service")
		return nil
	end
	notice(env.warning)
	local system = turn.system_prompt or (if turn.purpose == "relevance" then prompts.render("context", "system")
		elseif turn.purpose == "vision" then prompts.render("vision", "assess_system")
		elseif turn.purpose == "cluster" then prompts.render("system", "cluster")
		else prompts.render("system", "main"))
	local key: string? = MODEL_SETTING[turn.purpose]
	local model = if turn.purpose == "vision" then "" elseif key ~= nil then setting(key) else ""
	local thinking = settings.get("thinking")
	local command_ok, command = pcall(stage.command, turn, env, program, system, model, thinking, tern.plugin.data, native_lock)
	if not command_ok then
		done(nil, resume, 0, "无法组装 AI 启动参数：" .. tostring(command), nil, "service")
		return nil
	end
	local process_env = launch.environment()
	if stage.isolated(turn.purpose) then
		process_env.FEISHU_WORKBENCH_STAGE = turn.purpose
		process_env.FEISHU_WORKBENCH_SYSTEM_PROMPT = system
	end
	local began = os.time()
	local timeout_ms = settings.get("ai_timeout_minutes") * 60 * 1000
	local token = proc.run("omp", command.argv, { cwd = env.cwd, env = process_env, stdin = command.prompt, timeout_ms = timeout_ms }, function(result)
		local session, said, cost, failure, run, retry_after, error_kind = read_events(result.stdout or "")
		session = session or resume
		run.cwd, run.skills, run.incremental = env.cwd, env.skills, resume ~= nil
		run.thinking = run.thinking or thinking
		run.seconds, run.cost, run.at = os.time() - began, cost, os.date("%m-%d %H:%M") :: string
		if result.timed_out then
			done(nil, session, cost, "AI 超时（" .. tostring(timeout_ms // 60000) .. " 分钟），可在“运行”设置中延长后手动重试。", run, "service")
		elseif result.status ~= 0 then
			-- A provider failure can arrive in the event stream while stderr stays
			-- empty; classify from that failure text too instead of defaulting to
			-- service and dropping the structured status.
			local message = ai_error.exit(result.status, result.stderr or "", failure)
			local detail = if type(result.stderr) == "string" and result.stderr ~= "" then result.stderr
				else (failure or message)
			done(nil, session, cost, message, run, error_kind or failure_kind(detail, "service"),
				seconds(result.retry_after) or ai_error.retry_after(detail) or retry_after)
		elseif failure then
			done(nil, session, cost, failure, run, error_kind or failure_kind(failure, "service"), retry_after or ai_error.retry_after(failure))
		elseif not said then
			done(nil, session, cost, "AI 没有返回内容。", run, "content")
		else
			done(said, session, cost, nil, run)
		end
	end)
	if not token then
		done(nil, resume, 0, "无法启动 AI 程序。请通过命令面板「飞书 Feishu / Lark：设置 AI 程序路径」指定可执行文件。", nil, "service")
	end
	return token
end

local locks: { [string]: boolean } = {}
function omp.turn(turn: Turn, notice: (string?) -> (), done: Done): string?
	local program_ok, program = pcall(launch.program)
	if not program_ok then
		done(nil, nil, 0, "无法解析 AI 程序路径：" .. tostring(program), nil, "service")
		return nil
	end
	if turn.purpose ~= "cluster" and turn.purpose ~= "vision" then
		return run_turn(turn, notice, done, program, false)
	end
	local lock = locks[program]
	if lock ~= nil then return run_turn(turn, notice, done, program, lock) end
	-- Probe with no prompt or credentials on argv. Don't retry a model turn or
	-- remove the legacy guard in response to an arbitrary execution failure.
	local ok, err = pcall(function()
		tern.process.run({program, "--help"}, {cwd = tern.plugin.data, env = launch.environment(), timeout_ms = 15000}, function(result)
			if result.status ~= 0 or result.timed_out then
				done(nil, nil, 0, "无法检查 omp 的无工具模式，请核对 AI 程序路径。", nil, "service")
				return
			end
			local native = stage.native_lock(result.stdout or "")
			locks[program] = native
			run_turn(turn, notice, done, program, native)
		end)
	end)
	if not ok then done(nil, nil, 0, "无法检查 omp 工具隔离能力：" .. tostring(err), nil, "service") end
	return nil
end

return omp
