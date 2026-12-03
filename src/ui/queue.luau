-- The observer queue: newest topics first, behind the reader's three shelves
-- (全部议题 / 关注 / 已收起) and one subordinate source control. A row's title
-- and progress are sibling buttons that select the topic; the follow star is
-- another adjacent button, so starring never selects the row or marks it read.
-- Only one page is rendered and rows never carry a to-do, triage or reply state.
local p = require("./primitives")
local views = require("../core/views")
local markup = require("../shared/markup")
local time = require("../shared/time")
local ui, t, line = p.ui, p.t, p.line

local queue = {}

local NO_PROGRESS = "暂未识别到实质进展"
local NEW_PROGRESS = "有新进展"

-- Storage keeps the filter id "all"; the source control names it 全部 so the
-- visible text never collides with the 进行中 shelf.
local SOURCE_LABELS = { all = "全部", mine = "涉及我", ambient = "仅群发现", cross = "跨群" }

local SHELF_EMPTY = {
	all = "当前没有进行中的动态。已沉寂、历史归档或无进展的记录可在「历史」中查看。",
	following = "还没有关注的事项。点行末的 ☆，它就会出现在这里。",
	shelved = "已收起的事项会放在这里。打开详情后，用「··· 更多」收起至下次进展，或一直收起。",
	history = "这里收纳已沉寂、未追踪、历史归档以及暂未识别到实质进展的记录。",
}
local FILTER_EMPTY = {
	all = "当前筛选下没有进行中的动态。切回「全部」查看全部。",
	following = "「关注」里没有符合当前筛选的记录。",
	shelved = "「已收起」里没有符合当前筛选的记录。",
	history = "「历史」里没有符合当前筛选的记录。",
}

local function chat_count(topic: any): number
	local count = 0
	for _ in topic.buckets or {} do count += 1 end
	return count
end

-- The single chat that owns a one-chat topic; multi-chat topics show a count.
local function chat_name(topic: any): string?
	local only = nil
	for _, bucket in topic.buckets or {} do
		if only then return nil end
		only = bucket
	end
	local name = if only then only.chat_name else nil
	return if type(name) == "string" and string.find(name, "%S") then markup.clean(name) else nil
end

local function title(topic: any): string
	local raw = topic.title
	if type(raw) == "string" and string.find(raw, "%S") then
		return markup.clean(raw)
	end
	return "（无标题议题）"
end

-- The shelf switch: the primary navigation, one button per shelf with the
-- current one pressed. Counts are the topics each shelf holds under the
-- current source.
local function shelf_tabs(model: any, facts: any, compact: boolean?): any?
	local nodes = {}
	local current = model.shelf or "all"
	for _, def in facts.shelves or {} do
		local caption = tostring(def.label or def.id)
		if not compact and def.count and def.count > 0 then caption ..= " " .. tostring(def.count) end
		table.insert(nodes, ui.button(caption, {
			key = def.id,
			role = if current == def.id then "fl.nav.shelf.current" else "fl.nav.shelf",
			variant = "quiet", on = current == def.id, size = "sm",
			actions = { click = "shelf=" .. tostring(def.id) },
		}))
	end
	if #nodes == 0 then return nil end
	return ui.node("row", { key = "shelves", role = "fl.nav.shelves", gap = "xs", wrap = true }, nodes)
end

local function source_label(def: any): string
	return SOURCE_LABELS[def.id] or tostring(def.label or def.id)
end

-- The current source and, when the reader expands it, the four involvement
-- filters (全部 / 涉及我 / 仅群发现 / 跨群). The toggle always names the active
-- source, so a keyboard q/s cycle never hides what is in force.
local CATEGORY_TONE: { [string]: string } = {
	decision = "accent",
	customer = "accent",
	oncall = "warning",
	delivery = "muted",
	issue = "warning",
	intel = "muted",
}

local function category_tabs(model: any, facts: any): any?
	local cat_nodes = {}
	local cur_cat = model.category or "all"
	for _, def in facts.categories or {} do
		local label = if def.id == "all" then "全部" else tostring(def.label or def.id)
		local caption = label
		if def.id ~= "all" and def.count and def.count > 0 then caption ..= " " .. tostring(def.count) end
		table.insert(cat_nodes, ui.button(caption, {
			key = "cat-" .. tostring(def.id),
			role = if cur_cat == def.id then "fl.nav.source.option.current" else "fl.nav.source.option",
			variant = "quiet", on = cur_cat == def.id, size = "sm",
			title = def.hint,
			actions = { click = "category=" .. tostring(def.id) },
		}))
	end
	if #cat_nodes == 0 then return nil end
	return ui.node("row", { key = "category-options", role = "fl.nav.source.options", gap = "xs", wrap = true }, cat_nodes)
end

local function source_toggle(model: any): any
	local current = model.filter or "all"
	local caption = "来源：" .. (SOURCE_LABELS[current] or current)
	local open = model.sources_open == true
	return ui.button(caption, {
		key = "source-toggle",
		role = if open then "fl.nav.source.toggle.on" else "fl.nav.source.toggle",
		variant = "quiet", on = open, size = "sm",
		title = if open then "收起来源筛选" else "展开来源筛选",
		actions = { click = "toggle-sources" },
	})
end

local function source_options(model: any, facts: any): any?
	if model.sources_open ~= true then return nil end
	local nodes = {}
	local current = model.filter or "all"
	for _, def in facts.filters or {} do
		local caption = source_label(def)
		if def.count and def.count > 0 then caption ..= " " .. tostring(def.count) end
		table.insert(nodes, ui.button(caption, {
			key = def.id,
			role = if current == def.id then "fl.nav.source.option.current" else "fl.nav.source.option",
			variant = "quiet", on = current == def.id, size = "sm",
			actions = { click = "filter=" .. def.id },
		}))
	end
	if #nodes == 0 then return nil end
	return ui.node("row", { key = "source-options", role = "fl.nav.source.options", gap = "xs", wrap = true }, nodes)
end


-- Primary shelf switch, always-visible category filter bar, and subordinate
-- source control.
function queue.nav(model: any, facts: any, compact: boolean?): any
	local shelves = shelf_tabs(model, facts, compact)
	local categories = category_tabs(model, facts)
	local toggle = source_toggle(model)
	local options = source_options(model, facts)
	local top_bar: { any } = {}
	if shelves then table.insert(top_bar, shelves) end
	table.insert(top_bar, toggle)
	local children: { any } = {
		ui.node("row", { key = "bar", role = "fl.nav.row", justify = "between", gap = "xs", align = "center", wrap = true }, top_bar),
	}
	if categories then table.insert(children, categories) end
	if options then table.insert(children, options) end
	return ui.node("col", { key = "nav", role = if compact then "fl.nav.compact" else "fl.nav", gap = "xs" }, children)
end

-- One row: title with an optional 有新进展 badge, the current progress summary
-- on its own line, then the latest evidenced change and the monitoring coverage
-- boundary: what was read, what is still backlog and whether a source stopped.
-- Title and summary are separate sibling buttons; both select the topic, while
-- the star only toggles 关注. No button is nested inside another, so a star click
-- can never open or mark the topic read.
local function row(model: any, topic: any, selected: boolean): any
	local current = views.current_progress(topic)
	local summary = if current then markup.clean(current.summary) else NO_PROGRESS
	local coverage = views.topic_coverage(model, topic)
	local chats = chat_count(topic)
	local progress_count = if topic.progress then #topic.progress else 0

	-- Row 1 (headline): unread dot + bold title + right-aligned compact time.
	local when_raw = if current and current.at ~= "" then current.at else views.latest(topic)
	local when_short = if when_raw ~= "" then time.format(when_raw) else ""
	local when_text = if when_short ~= "" then when_short else when_raw

	local title_row: { any } = {}
	if views.has_new_progress(topic) then
		table.insert(title_row, line({ t("●", "accent") }, { key = "new", role = "fl.queue.dot", title = NEW_PROGRESS }))
	end
	table.insert(title_row, ui.button(title(topic), {
		key = "title", role = "fl.queue.title", variant = "quiet", size = "sm",
		title = if when_raw ~= "" then title(topic) .. " · " .. when_raw else title(topic),
		actions = { click = "select=" .. topic.id },
	}))
	if when_text ~= "" then
		table.insert(title_row, line({ t(when_text, "muted") }, { key = "time", role = "fl.queue.time", title = when_raw }))
	end

	-- Row 3 (footer): category pill + source chat + milestone count + alerts only.
	local footer_items: { any } = {}
	local cat_label = views.category_label(topic.category)
	if cat_label then
		local tone = CATEGORY_TONE[tostring(topic.category)] or "muted"
		table.insert(footer_items, line({ t(cat_label, tone) }, {
			key = "cat", role = "fl.queue.cat", title = views.category_hint(topic.category),
		}))
	end
	local meta: { any } = {}
	local function add(text: string, token: string?)
		if #meta > 0 then table.insert(meta, t(" · ", "muted")) end
		table.insert(meta, t(text, token or "muted"))
	end
	local name = chat_name(topic)
	if name then add(name) elseif chats > 1 then add(tostring(chats) .. " 群") end
	if progress_count > 1 then
		add(tostring(progress_count) .. " 条进展")
	end
	if coverage.all_stopped then
		add("来源已退出")
	elseif coverage.has_gaps then
		add("有缺口", "warning")
	end
	local backlog = 0
	for _, source in coverage.pending_by_source do backlog += source.count end
	if backlog > 0 then add("积压 " .. tostring(backlog), "accent") end
	if coverage.undecided_count > 0 then add("未判定 " .. tostring(coverage.undecided_count), "warning") end
	if topic.observation_stopped then
		add("未追踪")
	elseif topic.dormant_at then
		add("已沉寂")
	end
	if topic.shelved == "until_progress" then
		add("有进展恢复")
	elseif topic.shelved == "always" then
		add("手动恢复")
	end
	if #meta > 0 then
		table.insert(footer_items, line(meta, { key = "meta", role = "fl.queue.meta" }))
	end

	local label: { any } = {
		ui.node("row", { key = "titleline", role = "fl.queue.titleline", gap = "xs", align = "center" }, title_row),
		ui.button(summary, {
			key = "summary", role = "fl.queue.summary", variant = "quiet", size = "sm",
			title = summary,
			actions = { click = "select=" .. topic.id },
		}),
		ui.node("row", { key = "footer", role = "fl.queue.footer", gap = "xs", align = "center" }, footer_items),
	}
	return ui.node("row", {
		key = topic.id,
		role = if selected then "fl.queue.row.current" else "fl.queue.row",
		gap = "xs", align = "start",
	}, {
		ui.node("col", { key = "label", role = "fl.queue.label", grow = 1, gap = "none" }, label),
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
		table.insert(rows, row(model, all[i], model.selected == all[i].id))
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
