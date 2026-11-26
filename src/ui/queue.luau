-- The observer queue: newest topics first, each row showing the topic title,
-- its current recorded progress (or an explicit "暂无进展" line) and
-- when its evidence last moved. Rows are read-only and never carry a to-do,
-- triage or reply state.
local p = require("./primitives")
local ids = require("./ids")
local views = require("../core/views")
local markup = require("../shared/markup")
local text = require("../shared/text")
local time = require("../shared/time")
local ui, t, line = p.ui, p.t, p.line

local queue = {}

local NO_PROGRESS = "暂无进展"

local function chat_count(topic: any): number
	local count = 0
	for _ in topic.buckets or {} do count += 1 end
	return count
end

local function title(topic: any): string
	local raw = topic.title
	if type(raw) == "string" and string.find(raw, "%S") then
		return markup.clean(raw)
	end
	return "（无标题议题）"
end

local function row(topic: any, cells: number): any
	local current = views.current_progress(topic)
	local summary = if current then markup.clean(current.summary) else NO_PROGRESS
	local short, full = time.format(views.latest(topic))
	local chats = chat_count(topic)
	local spans: { any } = {
		text.fit(title(topic), cells),
		"\n",
		t(text.fit(summary, cells), if current then nil else "muted"),
	}
	local value: { any } = { t(short, "muted") }
	if chats > 1 then
		table.insert(value, "\n")
		table.insert(value, t(tostring(chats) .. " 群", "muted"))
	end
	return ui.node("item", {
		key = topic.id,
		role = "fl.queue.topic",
		title = if full ~= "" then full else short,
		label = spans,
		value = value,
	})
end

-- The four involvement filters: 全部 / 涉及我 / 仅群发现 / 跨群. They browse
-- what is observed; they never change a topic's state.
function queue.filters(model: any, facts: any): any
	local nodes = {}
	local current = model.filter or "all"
	for _, def in facts.filters or {} do
		local caption = def.label
		if def.count and def.count > 0 then caption ..= " " .. tostring(def.count) end
		table.insert(nodes, ui.button(caption, {
			key = def.id,
			role = if current == def.id then "fl.filter.current" else "fl.filter",
			variant = "quiet", on = current == def.id,
			actions = { click = "filter=" .. def.id },
		}))
	end
	return ui.node("row", { key = "filters", role = "fl.filters", gap = "xs", wrap = true }, nodes)
end

function queue.render(model: any, facts: any, list_cells: number): any
	local items = {}
	for _, topic in facts.queue or {} do
		table.insert(items, row(topic, math.max(8, list_cells)))
	end
	local empty = if model.loading then "正在聚合飞书消息…" else "还没有可观察的议题。"
	local children: { any } = {
		ui.node("list", {
			key = "items", role = "fl.queue",
			selected = if model.selected then ids.QUEUE_PREFIX .. model.selected else nil,
			-- Only hand the list an empty state when it is actually empty; Tern
			-- draws `empty` beside rows otherwise.
			empty = if #items == 0 then { t(empty, "muted") } else nil,
			max = 1, grow = 1,
		}, items),
	}
	if facts.has_more then
		table.insert(children, ui.node("row", { key = "more", role = "fl.queue.foot", justify = "between", gap = "sm" }, {
			line({ t("还有更早的议题", "muted") }),
			ui.button(if model.loading_more then "加载中…" else "加载更早", {
				key = "load", size = "sm", variant = "quiet", keys = { "m" },
				actions = { click = "load-more" }, busy = model.loading_more == true, disabled = model.loading == true,
			}),
		}))
	end
	return ui.node("col", { key = "queue", role = "fl.queue.panel", grow = 1, gap = "none" }, children)
end

return queue
