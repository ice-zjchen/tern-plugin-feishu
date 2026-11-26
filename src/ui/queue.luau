-- The observer queue: newest topics first, behind the reader's three shelves
-- (全部议题 / 关注 / 已收起) and the secondary source filters. A row's title and
-- progress are sibling buttons that select the topic; the follow star is another
-- adjacent button, so starring never selects the row or marks it read. Only one
-- page is rendered and rows never carry a to-do, triage or reply state.
local p = require("./primitives")
local views = require("../core/views")
local markup = require("../shared/markup")
local time = require("../shared/time")
local ui, t, line = p.ui, p.t, p.line

local queue = {}

local NO_PROGRESS = "暂无进展"
local NEW_PROGRESS = "有新进展"
local SOURCE_ALL = "全部来源"

-- The source filter keeps its storage id "all"; only the visible name changes,
-- so 「全部来源」 cannot be mistaken for the 「全部议题」 shelf.
local FILTER_LABELS = { all = SOURCE_ALL }

local SHELF_EMPTY = {
	all = "还没有可观察的议题。",
	following = "还没有关注的议题。点议题行末的 ☆，它就会出现在这里。",
	shelved = "已收起的议题会放在这里。打开议题后，用「··· 更多」收起至下次进展，或一直收起。",
}
local FILTER_EMPTY = {
	all = "当前来源筛选下没有议题。切回「全部来源」查看全部议题。",
	following = "「关注」里没有符合当前来源筛选的议题。",
	shelved = "「已收起」里没有符合当前来源筛选的议题。",
}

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

-- The shelf switch: one compact button per shelf, current one pressed. Counts
-- are the observed topics each shelf holds under the current source filter.
function queue.shelves(model: any, facts: any): any?
	local nodes = {}
	local current = model.shelf or "all"
	for _, def in facts.shelves or {} do
		local caption = tostring(def.label or def.id)
		if def.count and def.count > 0 then caption ..= " " .. tostring(def.count) end
		table.insert(nodes, ui.button(caption, {
			key = def.id,
			role = if current == def.id then "fl.shelf.current" else "fl.shelf",
			variant = "quiet", on = current == def.id, size = "sm",
			actions = { click = "shelf=" .. tostring(def.id) },
		}))
	end
	if #nodes == 0 then return nil end
	return ui.node("row", { key = "shelves", role = "fl.shelves", gap = "xs", wrap = true }, nodes)
end

-- The four involvement filters: 全部来源 / 涉及我 / 仅群发现 / 跨群. They browse
-- what is observed inside the current shelf; they never change a topic's state.
function queue.filters(model: any, facts: any): any
	local nodes = {}
	local current = model.filter or "all"
	for _, def in facts.filters or {} do
		local caption = FILTER_LABELS[def.id] or def.label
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

-- One row: title, optional 有新进展, the current progress/time line, and an
-- adjacent star. Title and progress are separate sibling buttons; both select
-- the topic, while the star only toggles 关注. No button is nested inside
-- another, so a star click can never open or mark the topic read.
local function row(topic: any, selected: boolean): any
	local current = views.current_progress(topic)
	local summary = if current then markup.clean(current.summary) else NO_PROGRESS
	local short, full = time.format(views.latest(topic))
	local chats = chat_count(topic)
	local meta: { string } = {}
	if short ~= "" then table.insert(meta, short) end
	if chats > 1 then table.insert(meta, tostring(chats) .. " 群") end
	if topic.shelved == "until_progress" then
		table.insert(meta, "有进展时恢复")
	elseif topic.shelved == "always" then
		table.insert(meta, "手动恢复")
	end
	table.insert(meta, summary)
	local title_row: { any } = {
		ui.button(title(topic), {
			key = "title", role = "fl.queue.title", variant = "quiet", size = "sm",
			title = if full ~= "" then full else short,
			actions = { click = "select=" .. topic.id },
		}),
	}
	if views.has_new_progress(topic) then
		table.insert(title_row, line({ t(NEW_PROGRESS, "accent") }, { key = "new", role = "fl.queue.new" }))
	end
	return ui.node("row", {
		key = topic.id,
		role = if selected then "fl.queue.row.current" else "fl.queue.row",
		gap = "xs", align = "center",
	}, {
		ui.node("col", { key = "label", role = "fl.queue.label", grow = 1, gap = "none" }, {
			ui.node("row", { key = "titleline", role = "fl.queue.titleline", gap = "xs", align = "center" }, title_row),
			ui.button(table.concat(meta, " · "), {
				key = "summary", role = "fl.queue.summary", variant = "quiet", size = "sm",
				title = if full ~= "" then full else short,
				actions = { click = "select=" .. topic.id },
			}),
		}),
		ui.button(if topic.followed then "★" else "☆", {
			key = "follow", role = if topic.followed then "fl.queue.star.on" else "fl.queue.star",
			size = "sm", variant = "quiet",
			title = if topic.followed then "取消关注" else "关注",
			actions = { click = "follow=" .. topic.id },
		}),
	})
end

local function empty_copy(model: any): string
	if model.loading then return "正在聚合飞书消息…" end
	local shelf = model.shelf or "all"
	if (model.filter or "all") ~= "all" then
		return FILTER_EMPTY[shelf] or FILTER_EMPTY.all
	end
	return SHELF_EMPTY[shelf] or SHELF_EMPTY.all
end

-- Only one page of rows is built, so a snapshot with thousands of topics stays
-- cheap. The window always contains the selected topic; a page step moves that
-- selection without marking it read (the reducer owns that rule).
local PAGE_SIZE = views.PAGE_SIZE

local function page_window(total: number, selected_at: number): (number, number)
	if total <= 0 then return 1, 0 end
	local at = math.max(1, math.min(selected_at, total))
	local from = math.floor((at - 1) / PAGE_SIZE) * PAGE_SIZE + 1
	return from, math.min(from + PAGE_SIZE - 1, total)
end

local function pager(total: number, from: number, to: number): any
	return ui.node("row", { key = "pager", role = "fl.queue.pager", justify = "between", gap = "sm", wrap = true }, {
		line({ t(tostring(from) .. "–" .. tostring(to) .. " / " .. tostring(total), "muted") }, { key = "range", role = "fl.queue.range" }),
		ui.node("row", { key = "steps", gap = "xs" }, {
			ui.button("上一页", {
				key = "prev", role = "fl.queue.prev", size = "sm", variant = "quiet", disabled = from <= 1,
				actions = { click = "queue-page=-1" },
			}),
			ui.button("下一页", {
				key = "next", role = "fl.queue.next", size = "sm", variant = "quiet", disabled = to >= total,
				actions = { click = "queue-page=1" },
			}),
		}),
	})
end

function queue.render(model: any, facts: any): any
	local all = facts.queue or {}
	local total = #all
	local selected_at = 1
	for i, topic in all do
		if model.selected == topic.id then selected_at = i; break end
	end
	local from, to = page_window(total, selected_at)
	local rows: { any } = {}
	for i = from, to do
		table.insert(rows, row(all[i], model.selected == all[i].id))
	end
	if total == 0 then
		table.insert(rows, line({ t(empty_copy(model), "muted") }, { key = "empty", role = "fl.queue.empty" }))
	end
	local children: { any } = {
		ui.node("col", { key = "items", role = "fl.queue", gap = "none", grow = 1 }, rows),
	}
	if total > PAGE_SIZE then
		table.insert(children, pager(total, from, to))
	end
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
