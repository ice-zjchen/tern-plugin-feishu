-- How omp is started, shared by headless turns (host) and task tabs (window):
-- which program, in which workspace, with which runtime config and PATH.
local tern = require("tern")
local settings = require("../shared/settings")
local task = require("../core/task")
local stage = require("./stage")

local launch = {}

-- omp by name last: a GUI-started daemon's PATH may not reach it.
function launch.program(): string
	local configured = tern.kv.get("agent")
	if type(configured) == "string" and configured ~= "" then
		return configured
	end
	local home = tern.getenv("HOME")
	for _, path in { if home then home .. "/.local/bin/omp" else "", "/opt/homebrew/bin/omp", "/usr/local/bin/omp" } do
		if path ~= "" and tern.fs.exists(path) then
			return path
		end
	end
	return "omp"
end

local function absolute(path: string, base: string): string
	local home = tern.getenv("HOME")
	if path == "~" or string.sub(path, 1, 2) == "~/" then
		assert(home, "无法解析 ~：HOME 未设置")
		return home .. string.sub(path, 2)
	end
	return if string.sub(path, 1, 1) == "/" then path else base .. "/" .. path
end

function launch.prepare(purpose: stage.Purpose?): any
	if purpose and stage.isolated(purpose) then
		local env = stage.environment(purpose, tern.plugin.data)
		tern.fs.mkdir(env.cwd)
		assert(pcall(tern.fs.list, env.cwd), "无法读取阶段隔离目录：" .. env.cwd)
		env.overlay.workspace.additionalDirectories = tern.json.array()
		env.overlay.skills.customDirectories = tern.json.array()
		tern.fs.write(env.config, tern.json.encode(env.overlay))
		tern.fs.write(env.guard, tern.fs.read("src/services/stage_guard.mjs"))
		return env
	end
	local workspace = settings.get("workspace")
	local cwd = if workspace == "" then tern.plugin.data else absolute(workspace, tern.plugin.data)
	local warning: string? = nil
	local fallback = workspace ~= "" and not tern.fs.exists(cwd)
	if fallback then
		warning = "Workspace 不存在：" .. cwd .. "；已回退到插件数据目录：" .. tern.plugin.data
		cwd = tern.plugin.data
	end
	assert(pcall(tern.fs.list, cwd), "无法读取 Workspace 目录：" .. cwd)
	local config: any = {}
	local skills = settings.get("skills_dir")
	if skills ~= "" then
		local relative = string.sub(skills, 1, 1) ~= "/" and skills ~= "~" and string.sub(skills, 1, 2) ~= "~/"
		if fallback and relative then
			warning ..= "；已跳过原 Workspace 的相对 Skills 目录：" .. skills
		else
			local directory = absolute(skills, cwd)
			if fallback and not tern.fs.exists(directory) then
				warning ..= "；已跳过不存在的 Skills 目录：" .. directory
			else
				assert(pcall(tern.fs.list, directory), "无法读取 Skills 目录：" .. directory)
				config.skills = { customDirectories = { directory } }
			end
		end
	end
	local path = tern.plugin.data .. "/omp-runtime.yml"
	-- JSON is also valid YAML, including paths containing spaces and quotes.
	tern.fs.write(path, tern.json.encode(config))
	return {
		cwd = cwd, config = path, sessions = tern.plugin.data .. "/sessions", warning = warning,
		skills = config.skills and config.skills.customDirectories[1],
	}
end

-- A GUI-started daemon's PATH is only /usr/bin:/bin:…, and omp's tools inherit it,
-- so the model could not run lark-cli or node. The inherited PATH keeps precedence
-- over the fallbacks; only the configured lark-cli's folder goes ahead of it.
function launch.path(): string
	local dirs: { string } = {}
	local seen = {}
	local function add(dir: string?)
		if dir and not seen[dir] and tern.fs.exists(dir) then
			seen[dir] = true
			table.insert(dirs, dir)
		end
	end
	local cli = tern.kv.get("cli")
	if type(cli) == "string" then
		add(string.match(cli, "^(/.+)/[^/]+$"))
	end
	for dir in string.gmatch(tern.getenv("PATH") or "", "[^:]+") do
		add(dir)
	end
	local home = tern.getenv("HOME")
	if home then
		add(home .. "/.local/share/fnm/aliases/default/bin")
		add(home .. "/.local/bin")
	end
	add("/opt/homebrew/bin")
	add("/usr/local/bin")
	return table.concat(dirs, ":")
end

-- Child tools select the user's CLI profile without changing CLI global state.
-- An empty value clears an inherited selector and uses CLI's persisted default.
function launch.environment(): { [string]: string }
	return { PATH = launch.path(), LARKSUITE_CLI_PROFILE = settings.get("cli_profile") }
end

-- The confirmed request owns the directory field and its frozen default.
-- Neither Markdown nor third-party message context selects an execution cwd.
function launch.task_workspace(workspace: string, default: string): string
	local directory = task.workspace(workspace, default)
	if directory ~= default then
		local ok, registry = pcall(tern.fs.read, default .. "/workspaces.md")
		assert(ok, "无法读取执行 Workspace 清单 workspaces.md")
		assert(task.allowed(directory, default, registry), "不在 workspaces.md 中的执行 Workspace：" .. directory)
	end
	assert(pcall(tern.fs.list, directory), "执行 Workspace 不存在或不可读：" .. directory)
	return directory
end

-- cx.agents:start accepts a command string, unlike process.run's argv.
function launch.quote(value: string): string
	return "'" .. string.gsub(value, "'", "'\\''") .. "'"
end

return launch
