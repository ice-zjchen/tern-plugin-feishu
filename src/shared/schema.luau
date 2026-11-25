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
	{ id = "agent", column = "left", number = "1", title = "AI 分析" },
	{ id = "environment", column = "left", number = "2", title = "模型与目录" },
	{ id = "sources", column = "right", number = "3", title = "消息来源" },
	{ id = "filters", column = "right", number = "4", title = "过滤" },
	{ id = "run", column = "right", number = "5", title = "运行" },
}

schema.FIELDS = ({
	{ id = "agent_enabled", group = "agent", kind = "switch", default = true, label = "自动分析", hint = "关闭后按 g 才让 AI 分析" },
	{ id = "concurrency", group = "agent", kind = "choice", default = 2, choices = { 1, 2, 3, 5 }, label = "并发数" },
	{ id = "backlog", group = "agent", kind = "choice", default = 30, choices = { 0, 10, 30, 50, 100 }, label = "打开时分析积压" },
	{ id = "thread_size", group = "agent", kind = "choice", default = 10, choices = { 5, 10, 20, 50 }, label = "会话上下文条数" },
	{ id = "use_agenda", group = "agent", kind = "switch", default = true, label = "提供今日日程", hint = "需要日历权限" },
	{ id = "agent_images", group = "agent", kind = "switch", default = true, label = "把图片发给 AI", hint = "初判与任务图片评估；每次最多 3 张" },
	{ id = "topic_history_days", group = "agent", kind = "choice", default = 14, choices = { 7, 14, 30 }, label = "历史 Topic 回看天数", hint = "已完结 Topic 参与关联检索、拆合约束与静默吸收的天数" },

	{ id = "thinking", group = "environment", kind = "choice", default = "default", choices = { "default", "off", "low", "medium", "high" }, label = "思考强度" },
	{ id = "model_analysis", group = "environment", kind = "text", default = "", label = "初判模型", hint = "如 opus 或 @smol；留空用默认模型" },
	{ id = "model_chat", group = "environment", kind = "text", default = "", label = "对话模型", hint = "/ 对话用；留空用默认模型" },
	{ id = "model_relevance", group = "environment", kind = "text", default = "", label = "判断调度模型", hint = "发起 judge() 的主模型；裁判由 judge 角色配置决定，留空用默认模型" },
	{ id = "model_cluster", group = "environment", kind = "text", default = "", label = "聚类模型", hint = "Topicizer 轻量聚类模型，如 @smol；留空用默认模型" },
	{ id = "workspace", group = "environment", kind = "text", default = "", label = "Workspace 目录", hint = "AI 分析和任务的启动目录，支持绝对路径或 ~/；留空或不存在时用插件数据目录" },
	{ id = "skills_dir", group = "environment", kind = "text", default = "", label = "Skills 目录", hint = "额外技能目录，相对 Workspace；留空用默认发现规则" },

	{ id = "source_mention", group = "sources", kind = "switch", default = true, label = "@我" },
	{ id = "source_dm", group = "sources", kind = "switch", default = true, label = "私聊" },
	{ id = "source_star", group = "sources", kind = "switch", default = true, label = "星标联系人" },
	{ id = "chat_scope", group = "sources", kind = "choice", default = "mentions_only", choices = { "mentions_only", "recent_active", "all_unmuted", "whitelist" }, label = "采集范围", hint = "仅强信号：检索 @我/私聊/星标；最近活跃：每轮取最近活跃的会话；全部未免打扰：按创建时间轮转；白名单：仅匹配指定会话" },
	{ id = "chat_limit", group = "sources", kind = "choice", default = 20, choices = { 10, 20, 50, 100 }, label = "每轮扫描会话数", hint = "每轮最多读取的会话数；也是会话列表轮转预算，到末页后从头开始" },
	{ id = "chat_whitelist", group = "sources", kind = "text", default = "", label = "会话白名单", hint = "逗号分隔的群名关键词或 chat_id；采集范围为白名单时生效" },
	{ id = "bot_profile", group = "sources", kind = "text", default = "", label = "@机器人 立即处理", hint = "专用机器人在 lark-cli 中的 profile 名；留空不启用。只处理你本人在群里 @机器人 的指令" },

	{ id = "hide_atall", group = "filters", kind = "switch", default = false, label = "隐藏 @所有人", hint = "星标联系人发的也隐藏；同时 @我 的仍显示" },
	{ id = "hide_bots", group = "filters", kind = "switch", default = false, label = "隐藏机器人消息", hint = "用户和未知身份不受影响" },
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
