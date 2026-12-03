-- Workbench chrome for an observation surface: a heading, refresh/settings,
-- notices, the phone's shelf/filter toolbar, pagination and the key hints. No
-- stage tabs, no triage state and no per-topic workflow controls here.
local p = require("./primitives")
local keymap = require("../shared/keymap")
local schema = require("../shared/schema")
local views = require("../core/views")
local review = require("./review")
local ui, t, line = p.ui, p.t, p.line

local layout = {}

local function heading(model: any, facts: any): any
	if model.page == "settings" then
		return line({ t("设置", "strong") }, { key = "title", role = "fl.header.title" })
	end
	-- No page count here: the pager already states the visible range, and the
	-- phone reader states its position. Only a running analysis is worth a word.
	local spans: { any } = { t("飞书脉络", "strong") }
	if (facts.running or 0) > 0 then table.insert(spans, t(" · AI 处理中 " .. tostring(facts.running), "muted")) end
	return line(spans, { key = "title", role = "fl.header.title" })
end

local function actions(model: any, compact: boolean): any
	local days = tonumber(model.cfg.settings.lookback_days) or 7
	local items: { any } = {
		ui.button(if model.loading then "同步中…" else "刷新", {
			key = "refresh", size = "sm", actions = { click = "refresh" }, busy = model.loading, disabled = model.loading,
		}),
	}
	if not compact then
		local recluster_label = if model.confirm_recluster
			then "确认重整 " .. tostring(days) .. " 天？"
			else "重新整理"
		table.insert(items, ui.button(recluster_label, {
			key = "recluster", size = "sm", variant = if model.confirm_recluster then nil else "quiet",
			on = model.confirm_recluster == true,
			title = "按当前屏蔽词和范围重新整理最近 " .. tostring(days) .. " 天动态（保留机器人指令与更早历史）",
			actions = { click = "recluster-recent" },
		}))
	end
	table.insert(items, ui.button(if model.page ~= "settings" then "设置" elseif compact then "返回" else "返回动态", {
		key = "settings", size = "sm", actions = { click = "settings" },
	}))
	return ui.node("row", { key = "actions", role = "fl.header.actions", gap = "sm", wrap = not compact }, items)
end

local function clock(at: number): string
	return os.date("%m-%d %H:%M", at) :: string
end

local function truncate(value: any, limit: number): string
	local raw = tostring(value or "")
	if #raw <= limit then return raw end
	return string.sub(raw, 1, limit) .. "…"
end

-- One source's collection boundary. A failed page keeps the previous watermark
-- and names the error; a stopped source is not reported as healthy coverage.
local function source_row(source: any): any
	local parts: { any } = { t(source.chat_name, "strong") }
	if source.stopped then
		table.insert(parts, t(" · 未追踪", "muted"))
		if source.error and source.error ~= "" then
			table.insert(parts, t("（" .. truncate(source.error, 80) .. "）", "muted"))
		elseif source.watermark then
			table.insert(parts, t(" · 最后同步至 " .. (views.coverage_time(source.watermark) or source.watermark), "muted"))
		end
	elseif source.error and source.error ~= "" then
		table.insert(parts, t(" · 同步失败：" .. truncate(source.error, 160), "warning"))
		if source.watermark then table.insert(parts, t(" · 上次同步至 " .. (views.coverage_time(source.watermark) or source.watermark), "muted")) end
	elseif source.watermark then
		table.insert(parts, t(" · 已同步至 " .. (views.coverage_time(source.watermark) or source.watermark), "muted"))
	else
		table.insert(parts, t(" · 尚未完成同步", "muted"))
	end
	if source.start then
		table.insert(parts, t(" · 自 " .. (views.coverage_time(source.start) or source.start), "muted"))
	end
	if source.pending_count > 0 then
		table.insert(parts, t(" · 待整理 " .. tostring(source.pending_count) .. " 条", "accent"))
	end
	return line(parts, { key = source.chat_id, role = "fl.health.source" })
end

local function health_inline(model: any, h: any): any
	local whitelist = model.cfg.settings.chat_whitelist
	local summary: { any } = {
		ui.button("范围 " .. views.scope_label(h.scope, whitelist), {
			key = "scope", role = "fl.health.scope.toggle", variant = "quiet", size = "sm",
			on = model.health_open == true,
			title = if model.health_open then "收起同步进度" else "查看各群同步进度",
			actions = { click = "toggle-health" },
		}),
	}
	local parts: { any } = {
		t("待整理 " .. tostring(h.pending_count), if h.pending_count > 0 then "accent" else "muted"),
	}
	if h.fail_streak > 0 then
		table.insert(parts, t(" · 连续失败 " .. tostring(h.fail_streak) .. " 轮", "warning strong"))
	end
	if h.undecided_count > 0 then
		table.insert(parts, t(" · 待复核 " .. tostring(h.undecided_count), "warning strong"))
	end
	table.insert(parts, t(if h.last_cluster_at then " · 更新 " .. clock(h.last_cluster_at) else " · 尚未整理", "muted"))
	if h.partial_failure then table.insert(parts, t(" · 部分同步失败", "warning strong")) end
	if h.auth_paused then
		table.insert(parts, t(" · 认证失败，已暂停整理", "warning strong"))
	elseif h.backoff_until and h.backoff_until > model.cfg.now then
		table.insert(parts, t(" · 稍后重试 " .. clock(h.backoff_until), "muted"))
	end
	table.insert(summary, line(parts))
	if h.auth_paused then
		table.insert(summary, ui.button("已修复凭证，恢复整理", { key = "resume", size = "sm", actions = { click = "clear-auth-pause" } }))
	end
	return ui.node("row", { key = "summary", role = "fl.health", gap = "sm", align = "center", wrap = true }, summary)
end

local function health_sources(model: any, h: any): any?
	if model.health_open ~= true then return nil end
	local rows: { any } = {}
	for _, source in h.sources do table.insert(rows, source_row(source)) end
	if #rows == 0 then
		local scope_label = views.scope_label(h.scope, model.cfg.settings.chat_whitelist)
		local note = if scope_label == "尚未选择群聊"
			then "尚未选择群聊；当前只使用账号身份，不读取群消息。"
			elseif h.scope == "mentions_only" then "按个人提及检索，不扫描群历史。"
			elseif h.scope == "strong_signals" then "按 @我 / 私聊 / 星标检索。"
			else "本轮尚未同步任何群聊。"
		table.insert(rows, line({ t(note, "muted") }, { role = "fl.health.empty" }))
	end
	local days = tonumber(model.cfg.settings.lookback_days) or 7
	local btn_label = if model.confirm_recluster
		then "确认重新整理最近 " .. tostring(days) .. " 天？"
		else "重新整理最近 " .. tostring(days) .. " 天"
	table.insert(rows, ui.node("row", { key = "recluster-row", gap = "sm", align = "center" }, {
		ui.button(btn_label, {
			key = "recluster", size = "sm", variant = "quiet", on = model.confirm_recluster == true,
			title = "按当前屏蔽词和来源范围重新整理最近 " .. tostring(days) .. " 天动态（保留机器人指令和更早历史）",
			actions = { click = "recluster-recent" },
		}),
	}))
	return ui.node("col", { key = "sources", role = "fl.health.sources", gap = "xs" }, rows)
end

-- Always-visible pipeline health. A successful chat never vouches for another
-- chat, and a successful cluster round never hides pending backlog.
local function health(model: any, h: any, _compact: boolean): any
	local lines: { any } = { health_inline(model, h) }
	local drawer = health_sources(model, h)
	if drawer then table.insert(lines, drawer) end
	return ui.node("col", { key = "health", role = "fl.health.strip", gap = "none" }, lines)
end

-- A phone keeps the top bar thin; the same health line sits at the top of the
-- list or reader instead of stacking a third control row.
function layout.health_bar(model: any): any
	return health(model, views.pipeline_health(model), true)
end

local ONBOARD_SCOPES = { { id = "whitelist", label = "指定会话" }, { id = "mentions_only", label = "仅 @我" } }

local function choice_index(field: any, choice: any): number
	for i, value in field.choices :: { any } do
		if value == choice then return i end
	end
	return 1
end

local function scope_choices(model: any): any
	local field = schema.field("chat_scope")
	local buttons = {}
	for _, choice in ONBOARD_SCOPES do
		table.insert(buttons, ui.button(choice.label, {
			key = choice.id, size = "sm", on = choice.id == model.cfg.settings.chat_scope,
			role = if choice.id == model.cfg.settings.chat_scope then "fl.onboard.scope.current" else "fl.onboard.scope",
			actions = { click = "set=chat_scope:" .. tostring(choice_index(field, choice.id)) },
		}))
	end
	return ui.node("row", { key = "scope", role = "fl.onboard.scopes", gap = "xs", wrap = true }, buttons)
end

local function lookback_choices(model: any): any
	local field = schema.field("lookback_days")
	local buttons = {}
	for i, choice in field.choices :: { any } do
		table.insert(buttons, ui.button("从 " .. tostring(choice) .. " 天前", {
			key = tostring(i), size = "sm", on = choice == model.cfg.settings.lookback_days,
			role = if choice == model.cfg.settings.lookback_days then "fl.onboard.start.current" else "fl.onboard.start",
			actions = { click = "set=lookback_days:" .. tostring(i) },
		}))
	end
	return ui.node("row", { key = "start", role = "fl.onboard.starts", gap = "xs", wrap = true }, buttons)
end

-- First open: name the account, let the reader choose the groups and the start
-- of observation, then confirm. Nothing is read before that confirmation;
-- skipping keeps only the identity and says no group was selected.
function layout.onboarding(model: any): any
	local days = tonumber(model.cfg.settings.lookback_days) or 2
	local since = os.date("%Y-%m-%d %H:%M", model.cfg.now - days * 86400) :: string
	local editing = model.mode == "setting" and model.settings_cursor == "chat_whitelist"
	return ui.node("col", { key = "onboard", role = "fl.onboard", gap = "sm" }, {
		ui.node("text", { key = "identity", role = "fl.onboard.identity", spans = {
			t("当前身份 ", "muted"), t(if model.me and model.me ~= "" then model.me else "尚未取得", "strong"),
		} }),
		line({ t("选择要追踪的群聊。确认前只使用账号身份，不读取群消息。", "muted") }, { role = "fl.onboard.hint" }),
		ui.node("col", { key = "groups", role = "fl.onboard.groups", gap = "xs" }, {
			line({ t("追踪范围", "strong") }, { key = "label" }),
			scope_choices(model),
			ui.node("col", { key = "f_chat_whitelist" }, {
				ui.node("col", { key = "wrap" }, {
					ui.node("input", {
						key = "c", text = model.cfg.settings.chat_whitelist,
						cursor = if editing then model.field_cursor else nil,
						placeholder = "群名关键词或会话 ID，多个用逗号分隔",
					}),
				}),
			}),
			line({ t("「指定会话」只匹配这里填写的群；留空则仅使用账号身份。", "muted") }, { role = "fl.onboard.whitelist-hint" }),
		}),
		ui.node("col", { key = "window", role = "fl.onboard.window", gap = "xs" }, {
			line({ t("回看起点", "strong") }, { key = "label" }),
			lookback_choices(model),
			line({ t("从 " .. since .. " 之后的消息开始整理。", "muted") }, { key = "since", role = "fl.onboard.since" }),
		}),
		ui.node("row", { key = "actions", role = "fl.onboard.actions", gap = "sm", wrap = true }, {
			ui.button("开始整理", {
				key = "confirm", size = "sm", role = "fl.onboard.confirm",
				actions = { click = "complete-onboarding" },
			}),
			ui.button("跳过", {
				key = "skip", size = "sm", variant = "quiet", role = "fl.onboard.skip",
				actions = { click = "skip-onboarding" },
				title = "跳过选择：只保留账号身份，不读取群消息",
			}),
		}),
		line({ t("选择「指定会话」并填写群名后会立即按此范围同步；跳过会显示「尚未选择群聊」。", "muted") },
			{ key = "note", role = "fl.onboard.note" }),
	})
end

local function notices(model: any, lines: { any })
	if model.runtime_warning then
		table.insert(lines, line({ t(model.runtime_warning, "warning") }, { key = "runtime-warning", role = "fl.notice" }))
	end
	if model.event_warning then
		table.insert(lines, line({ t(model.event_warning, "warning") }, { key = "event-warning", role = "fl.notice" }))
	end
	if model.problem then
		table.insert(lines, line({ t("检索失败 ", "warning strong"), model.problem }, { key = "problem", role = "fl.notice" }))
	end
	if model.bot_problem then
		table.insert(lines, line({ t("机器人状态 ", "warning strong"), model.bot_problem }, { key = "bot-problem", role = "fl.notice" }))
	end
end

-- `compact` (a phone) keeps the heading and refresh/settings on one thin bar and
-- puts navigation on a single toolbar row underneath: `nav` is
-- queue.nav(model, facts, true), whose source options appear only when open.
function layout.header(model: any, facts: any, compact: boolean, nav: any?): any
	local show_health = not compact and model.page ~= "settings"
	local h = if show_health then views.pipeline_health(model) else nil
	local bar_left: { any } = { heading(model, facts) }
	if h then table.insert(bar_left, health_inline(model, h)) end
	local lines: { any } = {
		ui.node("row", {
			key = "bar", role = if compact then "fl.bar.compact" else "fl.bar",
			justify = "between", gap = "sm", align = "center", wrap = not compact,
		}, {
			ui.node("row", { key = "left", role = "fl.bar.left", gap = "md", align = "center", wrap = true }, bar_left),
			actions(model, compact),
		}),
	}
	if nav then
		table.insert(lines, ui.node("row", {
			key = "tools", role = "fl.toolbar", gap = "sm", align = "center", wrap = true,
		}, {nav}))
	end
	if h then
		local drawer = health_sources(model, h)
		if drawer then
			table.insert(lines, ui.node("col", { key = "health", role = "fl.health.strip", gap = "none" }, { drawer }))
		end
	end
	notices(model, lines)
	return ui.node("col", { key = "head", gap = "none" }, lines)
end

-- The home review entry owns its own bar and sections; the layout only places
-- it in the reading column. Nil when nothing is waiting to be reviewed.
function layout.review_strip(model: any, _compact: boolean): any?
	return review.home(model)
end

-- A phone's message page: back to the list, where this topic sits in it, and
-- the neighbours, since there is no list beside it to tap.
function layout.reader(model: any, facts: any): any
	local at, total = 0, #facts.queue
	for i, item in facts.queue do
		if item.id == model.selected then at = i end
	end
	local lines: { any } = {
		ui.node("row", { key = "bar", role = "fl.bar.reader", justify = "between", gap = "sm" }, {
			ui.button("‹ 议题", { key = "back", variant = "quiet", actions = { click = "back" } }),
			line({ t(tostring(at) .. " / " .. tostring(total), "muted") }, { key = "position", role = "fl.reader.position" }),
			ui.node("row", { key = "steps", gap = "xs" }, {
				ui.button("上一条", { key = "previous", variant = "quiet", disabled = at <= 1, actions = { click = "move=-1" } }),
				ui.button("下一条", { key = "next", variant = "quiet", disabled = at >= total, actions = { click = "move=1" } }),
			}),
		}),
	}
	notices(model, lines)
	table.insert(lines, layout.health_bar(model))
	return ui.node("col", { key = "head", gap = "none" }, lines)
end

-- `density`: "wide", "narrow" (short key hints) or "compact" (a phone: no key
-- hints at all).
function layout.dock(model: any, _facts: any, density: string): any?
	local activity: { any } = {}
	if model.flash then
		table.insert(activity, line(model.flash, { key = "flash", role = "fl.activity" }))
	elseif model.last_refresh then
		table.insert(activity, line({ t("上次刷新 " .. os.date("%H:%M", model.last_refresh), "muted") },
			{ key = "refreshed", role = "fl.activity" }))
	end
	if density == "compact" then
		return if #activity > 0 then ui.node("row", { role = "fl.dock.compact", gap = "sm" }, {
			ui.node("row", { key = "activity", role = "fl.activity.row", gap = "sm" }, activity),
		}) else nil
	end
	local hints = {}
	for _, hint in keymap.hints(model.page, density == "narrow") do
		local k, label = string.match(hint, "^(%S+) (.+)$")
		table.insert(hints, t(k :: string, "strong"))
		table.insert(hints, t(" " .. (label :: string) .. "   ", "muted"))
	end
	return ui.node("row", { role = "fl.dock", justify = "between", gap = "sm", wrap = true }, {
		ui.node("row", { key = "activity", role = "fl.activity.row", gap = "sm" }, activity),
		line(hints, { key = "shortcuts", role = "fl.shortcuts" }),
	})
end

return layout
