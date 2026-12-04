--!strict
-- The settings page's groups and fields, and how a stored value is read back.
-- FIELDS drives the page, its keyboard handling and the defaults.

local schema = {}

export type Field = {
	id: string, group: string, kind: "switch" | "choice" | "text", default: any,
	choices: { any }?, label: string, hint: string?,
}

-- `column` is where a group sits on the settings page; j/k follow this order.
schema.GROUPS = {
	{ id = "agent", column = "left", number = "1", title = "脉络整理" },
	{ id = "environment", column = "left", number = "2", title = "模型与目录" },
	{ id = "sources", column = "right", number = "3", title = "消息来源" },
	{ id = "filters", column = "right", number = "4", title = "过滤" },
	{ id = "run", column = "right", number = "5", title = "运行" },
}

schema.FIELDS = ({
	{ id = "agent_enabled", group = "agent", kind = "switch", default = true, label = "自动整理进展", hint = "在选定范围内自动整理新消息；只记录有原文依据的实质进展" },
	{ id = "agent_images", group = "environment", kind = "switch", default = true, label = "机器人指令图片分析", hint = "仅用于显式授权的机器人指令；普通整理不上传图片" },
	{ id = "topic_history_days", group = "agent", kind = "choice", default = 14, choices = { 7, 14, 30 }, label = "关联历史脉络（天）", hint = "整理新消息时，回看这段时间内的历史脉络" },
	{ id = "dormant_days", group = "agent", kind = "choice", default = 7, choices = { 3, 7, 14, 30 }, label = "自动归入历史（天）", hint = "关联群聊同步完整且无新消息超过此天数后，自动转入历史" },

	{ id = "thinking", group = "environment", kind = "choice", default = "default", choices = { "default", "off", "low", "medium", "high" }, label = "思考强度" },
	{ id = "model_analysis", group = "environment", kind = "text", default = "", label = "机器人指令研判模型", hint = "仅用于显式指令；留空使用默认模型" },
	{ id = "model_relevance", group = "environment", kind = "text", default = "", label = "判断调度模型", hint = "发起 judge() 的主模型；裁判由 judge 角色配置决定，留空用默认模型" },
	{ id = "model_cluster", group = "environment", kind = "text", default = "", label = "脉络整理模型", hint = "归类消息并提炼实质进展；留空使用默认模型（隔离模式不加载扩展 provider）" },
	{ id = "workspace", group = "environment", kind = "text", default = "", label = "Workspace 目录", hint = "AI 分析和任务的启动目录，支持绝对路径或 ~/；留空或不存在时用插件数据目录" },
	{ id = "skills_dir", group = "environment", kind = "text", default = "", label = "Skills 目录", hint = "额外技能目录，相对 Workspace；留空用默认发现规则" },

	{ id = "cli_profile", group = "sources", kind = "text", default = "", label = "lark-cli Profile", hint = "用户查询、AI 分析及新任务的 lark-cli profile；留空不指定 profile，使用 CLI 当前默认。与机器人 profile 独立；下次查询或进程启动生效，已开任务不切换" },
	{ id = "source_mention", group = "sources", kind = "switch", default = true, label = "@我" },
	{ id = "source_dm", group = "sources", kind = "switch", default = true, label = "私聊" },
	{ id = "source_star", group = "sources", kind = "switch", default = true, label = "采集星标联系人的消息", hint = "按发送者补充消息来源，与议题列表中的关注星标无关" },
	{ id = "chat_scope", group = "sources", kind = "choice", default = "mentions_only", choices = { "mentions_only", "recent_active", "all_unmuted", "whitelist", "strong_signals" }, label = "采集范围", hint = "仅 @我：只检查直接提及；仅强信号：按设置检索 @我/私聊/星标；指定会话：仅匹配白名单" },
	{ id = "chat_limit", group = "sources", kind = "choice", default = 20, choices = { 10, 20, 50, 100 }, label = "每轮扫描会话数", hint = "每轮最多读取的会话数；也是会话列表轮转预算，到末页后从头开始" },
	{ id = "chat_whitelist", group = "sources", kind = "text", default = "", label = "指定会话", hint = "填写群名关键词或会话 ID，多个用逗号分隔。采集范围选「指定会话」后生效" },
	{ id = "bot_profile", group = "sources", kind = "text", default = "", label = "@机器人 立即处理", hint = "专用机器人在 lark-cli 中的 profile 名；留空不启用。只处理你本人在群里 @机器人 的指令" },

	{ id = "hide_atall", group = "filters", kind = "switch", default = false, label = "隐藏 @所有人", hint = "星标联系人发的也隐藏；同时 @我 的仍显示" },
	{ id = "hide_bots", group = "filters", kind = "switch", default = true, label = "隐藏机器人消息", hint = "默认过滤 CI/告警/审批机器人流水；用户和未知身份不受影响" },
	{ id = "hide_muted", group = "filters", kind = "switch", default = false, label = "隐藏免打扰的群", hint = "含已关闭提醒的 @所有人；需读取群个人设置权限" },
	{ id = "ignore_keywords", group = "filters", kind = "text", default = "", label = "按群名隐藏", hint = "逗号分隔的关键词，如 notify,告警" },

	{ id = "show_images", group = "run", kind = "switch", default = true, label = "显示图片", hint = "关闭后不下载，只显示 [图片]" },
	{ id = "background", group = "run", kind = "switch", default = true, label = "后台运行", hint = "工作台关闭时继续获取和分析消息（会产生 AI 费用）；关闭后只在工作台打开时运行" },
	{ id = "ai_timeout_minutes", group = "run", kind = "choice", default = 30, choices = { 5, 15, 30, 60, 120 }, label = "AI 超时（分钟）", hint = "初判、对话、上下文判断和看图；下一次调用生效" },
	{ id = "poll_minutes", group = "run", kind = "choice", default = 3, choices = { 0, 1, 3, 10, 30 }, label = "自动刷新（分钟）" },
	{ id = "lookback_days", group = "run", kind = "choice", default = 2, choices = { 1, 2, 3, 7 }, label = "检索最近几天" },
} :: { Field })

local BY_ID: { [string]: Field } = {}
for _, field in schema.FIELDS do
	BY_ID[field.id] = field
end

function schema.field(id: string): Field
	local field = BY_ID[id]
	assert(field, "未知设置项：" .. id)
	return field
end

function schema.known(id: any): boolean
	return type(id) == "string" and BY_ID[id] ~= nil
end

-- The value to use for a stored one: a value from another version, or one a
-- choice no longer offers, falls back to the default.
function schema.coerce(id: string, value: any): any
	local field = schema.field(id)
	if value == nil or type(value) ~= type(field.default) or (field.choices and not table.find(field.choices :: { any }, value)) then
		return field.default
	end
	return value
end

-- The next value of a switch or choice; a text field keeps its value.
function schema.step(id: string, value: any, direction: number): any
	local field = schema.field(id)
	if field.kind == "switch" then
		return not value
	elseif field.kind == "choice" then
		local choices = field.choices :: { any }
		local at = table.find(choices, value) or 1
		return choices[(at - 1 + direction) % #choices + 1]
	end
	return value
end

-- Field ids in page order: by group, then as listed.
function schema.order(): { string }
	local ids = {}
	for _, group in schema.GROUPS do
		for _, field in schema.FIELDS do
			if field.group == group.id then
				table.insert(ids, field.id)
			end
		end
	end
	return ids
end

return schema
