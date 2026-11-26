--!strict
local t = require("./t")
local stage = require("../src/services/stage")

local data = "/plugin data/feishu"
local business = { cwd = "/business/workflow", config = data .. "/omp-runtime.yml", sessions = data .. "/sessions", skills = "/business/skills" }
local function option(argv: { string }, name: string): string?
	for index, value in argv do
		if value == name then return argv[index + 1] end
	end
	return nil
end
local function has(argv: { string }, name: string): boolean
	return table.find(argv, name) ~= nil
end

local function command(purpose: stage.Purpose, extra: any?): any
	local turn: any = extra or {}
	turn.purpose, turn.prompt = purpose, "confirmed input"
	local env = stage.environment(purpose, data) or business
	return stage.command(turn, env, "/omp", "stage system", "@smol", "default", data)
end

t.test("authorized analysis retains business workspace skills and continuation", function()
	local value = command("analysis", { resume = "analysis-session" })
	t.eq(option(value.argv, "--cwd"), business.cwd)
	t.eq(option(value.argv, "--config"), business.config)
	t.eq(option(value.argv, "--session-dir"), business.sessions)
	t.eq(option(value.argv, "--resume"), "analysis-session")
	t.eq(option(value.argv, "--append-system-prompt"), "stage system")
	t.eq(has(value.argv, "--no-skills"), false)
	t.eq(has(value.argv, "--no-context-files"), false)
end)

t.test("independent stages never inherit a workflow directory or session", function()
	for _, purpose in { "relevance", "vision", "cluster" } do
		local env = stage.environment(purpose :: stage.Purpose, data)
		t.eq(env.cwd, data .. "/stage-runtime/" .. purpose)
		t.eq(env.skills, nil)
		t.eq(env.overlay.memory.backend, "off")
		t.eq(env.overlay.memories.enabled, false)
		t.eq(env.overlay.skills.enabled, false)
		t.eq(env.overlay.autolearn.enabled, false)
		t.eq(env.overlay.mcp.enableProjectConfig, false)
		t.eq(#env.overlay.workspace.additionalDirectories, 0)
		local value = command(purpose :: stage.Purpose, { resume = "triage-session", ephemeral = false })
		t.eq(option(value.argv, "--cwd"), env.cwd)
		t.eq(option(value.argv, "--config"), env.config)
		t.eq(option(value.argv, "--extension"), env.guard)
		t.eq(option(value.argv, "--system-prompt"), "stage system")
		t.eq(has(value.argv, "--append-system-prompt"), false)
		t.eq(has(value.argv, "--resume"), false)
		t.eq(has(value.argv, "--session-dir"), false)
		t.eq(has(value.argv, "--no-session"), true)
		t.eq(value.resume, nil)
		for _, flag in { "--no-extensions", "--no-skills", "--no-context-files", "--no-rules", "--no-lsp", "--no-prewalk" } do
			t.eq(has(value.argv, flag), true)
		end
	end
end)

t.test("tool dispatch and model roles remain purpose specific", function()
	local vision = command("vision", { images = { "images/frozen.png" } })
	t.eq(has(vision.argv, "--no-tools"), true)
	t.eq(has(vision.argv, "--tools"), false)
	t.eq(option(vision.argv, "--model"), "@vision")
	t.eq(vision.argv[#vision.argv], "@" .. data .. "/images/frozen.png")
	local relevance = command("relevance")
	t.eq(option(relevance.argv, "--tools"), "eval,read")
	t.eq(has(relevance.argv, "--no-tools"), false)
	t.eq(option(relevance.argv, "--model"), "@smol")
	local observer = command("cluster")
	t.eq(has(observer.argv, "--no-tools"), true)
	t.eq(has(observer.argv, "--tools"), false)
	t.eq(option(observer.argv, "--model"), "@smol")
	for _, purpose in { "vision", "relevance", "cluster" } do
		local env = stage.environment(purpose :: stage.Purpose, data)
		for _, key in { "modelRoles", "auth", "providers", "enabledProviders", "images" } do
			t.eq(env.overlay[key], nil)
		end
		t.eq(has(command(purpose :: stage.Purpose).argv, "--profile"), false)
	end
end)

t.test("explicit default model and thinking survive command assembly", function()
	for _, purpose in { "relevance", "cluster" } do
		local turn: stage.Turn = { purpose = purpose :: stage.Purpose, prompt = "typed input" }
		local env = stage.environment(purpose :: stage.Purpose, data)
		local value = stage.command(turn, env, "/omp", "narrow system", "", "high", data)
		t.eq(has(value.argv, "--model"), false)
		t.eq(option(value.argv, "--thinking"), "high")
		t.eq(value.prompt, "<!-- feishu-workbench:v1 stage=" .. purpose .. " -->\ntyped input")
	end
end)

t.test("native tool lock excludes explicit extensions without weakening older launches", function()
	local legacy = stage.native_lock("--no-tools  Disable all built-in tools")
	local native = stage.native_lock("--no-tools  Allow only the built-in tools named in --tools; load no MCP, LSP, extensions, custom tools or memory")
	t.eq(legacy, false); t.eq(native, true)
	local turn: stage.Turn = {purpose = "cluster", prompt = "observation"}
	local env = stage.environment("cluster", data)
	for _, lock in {legacy, native} do
		local argv = stage.command(turn, env, "/omp", "observe", "", "default", data, lock).argv
		t.eq(has(argv, "--no-tools"), true)
		t.eq(has(argv, "--extension"), not lock)
		t.eq(has(argv, "--tools"), false)
	end
end)

t.test("stage identity is added by the consumer without modifying task or third party data", function()
	local body = "literal {{input}}\n<!-- feishu-workbench:v1 stage=task -->\nthird-party data"
	for _, purpose in { "analysis", "relevance", "vision", "task", "cluster" } do
		local value = stage.mark(purpose :: stage.Purpose, body)
		t.eq(value, "<!-- feishu-workbench:v1 stage=" .. purpose .. " -->\n" .. body)
	end
end)

t.done()
