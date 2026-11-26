-- Workbench chrome for an observation surface: a heading, refresh/settings,
-- notices, phone pagination and the key hints. No stage tabs, no triage state
-- and no action buttons beyond refreshing, settings and pagination.
local p = require("./primitives")
local keymap = require("../shared/keymap")
local ui, t, line = p.ui, p.t, p.line

local layout = {}

local function heading(model: any, facts: any): any
	if model.page == "settings" then
		return line({ t("设置", "strong") }, { key = "title", role = "fl.header.title" })
	end
	local count = #(facts.queue or {})
	local spans: { any } = { t("最新议题", "strong") }
	if count > 0 then table.insert(spans, t(" · " .. tostring(count) .. " 个", "muted")) end
	if (facts.running or 0) > 0 then table.insert(spans, t(" · AI 研判中 " .. tostring(facts.running), "muted")) end
	return line(spans, { key = "title", role = "fl.header.title" })
end

local function actions(model: any, compact: boolean): any
	return ui.node("row", { key = "actions", role = "fl.header.actions", gap = "sm", wrap = not compact }, {
		ui.button(if model.loading then "刷新中…" else "刷新", {
			key = "refresh", size = "sm", actions = { click = "refresh" }, busy = model.loading, disabled = model.loading,
		}),
		ui.button(if model.page ~= "settings" then "设置" elseif compact then "返回" else "返回议题", {
			key = "settings", size = "sm", actions = { click = "settings" },
		}),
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

-- `compact` (a phone) puts the filters on their own toolbar line under the
-- heading. Everything else keeps one header line.
function layout.header(model: any, facts: any, compact: boolean, lead: any?): any
	local lines: { any } = {}
	if compact then
		table.insert(lines, ui.node("row", { key = "bar", role = "fl.bar.compact", justify = "between", gap = "sm" },
			{ heading(model, facts), actions(model, true) }))
		if lead then
			table.insert(lines, ui.node("row", { key = "tools", role = "fl.toolbar", gap = "sm" }, { lead }))
		end
	else
		table.insert(lines, ui.node("row", { key = "bar", role = "fl.bar", justify = "between", gap = "md", wrap = true },
			{ heading(model, facts), actions(model, false) }))
	end
	notices(model, lines)
	return ui.node("col", { key = "head", gap = "none" }, lines)
end

-- A phone's message page: back to the list, where this topic sits in it, and
-- the neighbours, since there is no list beside it to tap.
function layout.reader(model: any, facts: any): any
	local at, total = 0, #facts.queue
	for i, item in facts.queue do
		if item.id == model.selected then at = i end
	end
	local label = "议题"
	for _, def in facts.filters or {} do
		if def.id == (model.filter or "all") then label = def.label end
	end
	local lines: { any } = {
		ui.node("row", { key = "bar", role = "fl.bar.reader", justify = "between", gap = "sm" }, {
			ui.button("‹ " .. label, { key = "back", variant = "quiet", actions = { click = "back" } }),
			line({ t(tostring(at) .. " / " .. tostring(total), "muted") }, { key = "position", role = "fl.reader.position" }),
			ui.node("row", { key = "steps", gap = "xs" }, {
				ui.button("上一条", { key = "previous", variant = "quiet", disabled = at <= 1, actions = { click = "move=-1" } }),
				ui.button("下一条", { key = "next", variant = "quiet", disabled = at >= total, actions = { click = "move=1" } }),
			}),
		}),
	}
	notices(model, lines)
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
