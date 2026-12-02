-- Pure workbench rendering for an observation surface. Styles live in
-- styles/inbox.css; focus stays in runtime.
local p = require("./primitives")
local layout = require("./layout")
local queue = require("./queue")
local detail = require("./detail")
local thread = require("./thread")
local settings = require("./settings")
local views = require("../core/views")
local ui, t, line = p.ui, p.t, p.line

local inbox = {}

-- Tern reports the pane width in terminal cells, including split panes. Give
-- the transcript a separate column only when all three reading areas fit.
local THREE_PANES = 174
local TWO_PANES = 100
local SHORT_HINTS = 122

function inbox.has_inspector(cols: number): boolean
	return cols >= THREE_PANES
end

local function root(compact: boolean, children: { any }): any
	return ui.node("col", { role = if compact then "fl.root.compact" else "fl.root", gap = "none" }, children)
end

local function bucket_count(topic: any): number
	local count = 0
	for _ in topic.buckets or {} do count += 1 end
	return count
end

-- A message overlay shows the full transcript, not a second copy of the current reader.
local function overlay(model: any, item: any, compact: boolean): any
	local related = model.dialog ~= model.selected
	local children = {
		ui.node("row", { key = "bar", role = "fl.overlay.bar", justify = "between", gap = "sm" }, {
			line({ t(if related then "历史记录" else item.title, "strong") }),
			ui.button("关闭", { key = "close", variant = "quiet", keys = { "esc" }, actions = { click = "close-thread" } }),
		}),
	}
	if related then table.insert(children, detail.preview(model, item)) end
	table.insert(children, thread.full(model, item))
	return ui.node("col", { role = if compact then "fl.layer.compact" else nil }, {
		ui.node("overlay", {
			key = "thread", head = if related then "关联议题" else "消息原文", size = "lg", modal = true,
			meta = { t(tostring(bucket_count(item)) .. " 个会话", "muted") },
			["end"] = "layer.thread.close",
		}, children),
	})
end

-- Phone width: the list, or the topic it opened with a way back.
local function single(model: any, facts: any): any
	local dock = layout.dock(model, facts, "compact")
	local layer = if facts.dialog_item then overlay(model, facts.dialog_item, true) else nil
	if model.reading and facts.item then
		return { main = root(true, { layout.reader(model, facts), detail.render(model, facts, false) }), dock = dock, layer = layer }
	end
	local middle: { any } = { layout.health_bar(model) }
	local strip = layout.review_strip(model, true)
	if strip then table.insert(middle, strip) end
	if not strip or not model.review_open then table.insert(middle, queue.render(model, facts)) end
	local body = ui.node("col", { key = "body", role = "fl.layout.single", gap = "none" }, {
		ui.node("col", { key = "middle", role = "fl.sidebar", gap = "none" }, middle),
	})
	return {
		main = root(true, { layout.header(model, facts, true, queue.nav(model, facts, true)), body }),
		dock = dock, layer = layer,
	}
end

function inbox.render(model: any, facts: any, cx: any): any
	local compact = cx.cols < TWO_PANES
	local density = if compact then "compact" elseif cx.cols < SHORT_HINTS then "narrow" else "wide"
	if model.page == "settings" then
		return {
			main = root(compact, {
				layout.header(model, facts, compact),
				settings.render(model),
			}),
			dock = layout.dock(model, facts, density),
		}
	end
	-- Before consent only the account and the selection panel are shown; no
	-- queue implies data that has not been read yet.
	if views.needs_onboarding(model) then
		return {
			main = root(compact, { layout.header(model, facts, compact), layout.onboarding(model) }),
			dock = layout.dock(model, facts, "compact"),
		}
	end
	if compact then
		return single(model, facts)
	end
	local wide = inbox.has_inspector(cx.cols)
	local narrow = density == "narrow"
	local sidebar: { any } = { queue.nav(model, facts, false) }
	local strip = layout.review_strip(model, false)
	if strip then table.insert(sidebar, strip) end
	if not strip or not model.review_open then table.insert(sidebar, queue.render(model, facts)) end
	local middle = ui.node("col", { key = "middle", role = "fl.sidebar", gap = "none" }, sidebar)
	local parts: { any } = { middle, detail.render(model, facts, wide) }
	if wide and facts.item then
		table.insert(parts, thread.render(model, facts.item))
	end
	local body = ui.node("row", {
		key = "body", role = if narrow then "fl.layout.narrow" else "fl.layout", gap = "none", align = "stretch",
	}, parts)
	return {
		main = root(false, { layout.header(model, facts, false), body }),
		dock = layout.dock(model, facts, density),
		layer = if facts.dialog_item then overlay(model, facts.dialog_item, false) else nil,
	}
end

return inbox
