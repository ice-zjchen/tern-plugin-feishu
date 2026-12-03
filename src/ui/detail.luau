--!strict
-- Read-only topic detail, built for reading rather than a stack of cards: one
-- lede (title + follow/更多, a compact metadata line), the latest progress with
-- its exact sources, earlier milestones as a newest-first timeline, historic
-- links, and (narrow) an on-demand entry to the full evidence overlay. There are
-- no reply, task, mute, split, merge or triage affordances here.
local p = require("./primitives")
local thread = require("./thread")
local evidence = require("./evidence")
local views = require("../core/views")
local review = require("./review")
local markup = require("../shared/markup")
local shared = require("../shared/text")
local time = require("../shared/time")
local ui, t, line, folded = p.ui, p.t, p.line, p.folded

local detail = {}

local function message_count(topic: any): number
	local count = 0
	for _, bucket in evidence.buckets(topic) do
		count += math.max(#bucket.message_ids, #bucket.messages)
	end
	return count
end

local function participants(topic: any, limit: number): string
	local names = (topic.signals and topic.signals.participants) or {}
	local shown = {}
	for i = 1, math.min(#names, limit) do table.insert(shown, tostring(names[i])) end
	if #names > limit then table.insert(shown, "等") end
	return table.concat(shown, ", ")
end

local function topic_title(topic: any): string
	if type(topic.title) == "string" and string.find(topic.title, "%S") then
		return markup.clean(topic.title)
	end
	local latest = evidence.latest(evidence.entries(topic))
	if latest then return markup.clean(tostring(latest.message.content or "")) end
	return "（无标题议题）"
end

-- Keep machine identifiers in the tooltip; every link still targets exactly
-- one cached source. A source without an app link is text, not a dead button.
local function sources(item: any, entry: any, key: string): any?
	local refs = views.progress_sources(item, entry)
	if #refs == 0 then return nil end
	local children: { any } = { line({t("来源", "muted")}, {role = "fl.progress.meta"}) }
	for index, source in refs do
		local caption = if #refs > 1 then tostring(index) .. ". " .. source.chat_name else source.chat_name
		local locator = source.chat_id .. " · " .. source.message_id
		if shared.is_chat_link(source.link) then
			table.insert(children, ui.button(caption .. " ↗", {
				key = tostring(index), size = "sm", variant = "quiet", title = "在飞书打开：" .. locator,
				actions = { click = "open-evidence=" .. source.chat_id .. ":" .. source.message_id },
			}))
		else
			table.insert(children, line({t(caption, "muted")}, {key = tostring(index), role = "fl.progress.meta", title = locator}))
		end
	end
	return ui.node("row", { key = key, role = "fl.progress.source", gap = "xs", wrap = true }, children)
end

local function progress_head(at: string?): any
	local children: { any } = {
		line({ t("当前进展", "strong") }, { key = "title", role = "fl.progress.title" }),
	}
	if at and at ~= "" then
		local short, full = time.format(at)
		table.insert(children, line({ t(if short ~= "" then short else at, "muted") }, {
			key = "at", role = "fl.progress.meta", title = if full ~= "" then full else at,
		}))
	end
	return ui.node("row", { key = "head", role = "fl.progress.head", justify = "between", gap = "sm", wrap = true }, children)
end

local function progress_block(item: any, facts: any?): any
	local current = if facts and facts.current_progress then facts.current_progress else views.current_progress(item)
	local children: { any } = {}
	if current then
		table.insert(children, progress_head(current.at))
		table.insert(children, line({ markup.clean(current.summary) }, { key = "summary", role = "fl.progress.summary" }))
		local list = sources(item, current, "current_sources")
		if list then table.insert(children, list) end
	else
		table.insert(children, progress_head(nil))
		table.insert(children, line({ t("未识别到新进展", "muted") }, { key = "empty", role = "fl.progress.empty" }))
	end
	return ui.node("col", { key = "progress", role = "fl.progress", gap = "sm" }, children)
end

-- Only the entries before the current understanding, newest first so the
-- closest previous milestone reads first. A plain timeline, not nested cards.
local function history(item: any, facts: any?): any?
	local entries = if facts and facts.progress then facts.progress else views.progress(item)
	local older = #entries - 1
	if older < 1 then return nil end
	local rows: { any } = {}
	for i = older, 1, -1 do
		local entry = entries[i]
		local short, full = time.format(entry.at)
		local meta: { any } = { t(if short ~= "" then short else entry.at, "strong") }
		local children: { any } = {
			line(meta, { key = "meta", role = "fl.timeline.meta", title = if full ~= "" then full else entry.at }),
			line({ markup.clean(entry.summary) }, { key = "summary", role = "fl.progress.summary" }),
		}
		local list = sources(item, entry, "sources_" .. tostring(i))
		if list then table.insert(children, list) end
		table.insert(rows, ui.node("col", { key = "p" .. tostring(i), role = "fl.timeline.row", gap = "xs" }, children))
	end
	local timeline = ui.node("col", { key = "timeline", role = "fl.timeline", gap = "md" }, rows)
	return folded("progress-history", "进展记录 · " .. tostring(older), { timeline }, true)
end

-- Reader bookmarks live next to the topic they describe: a quiet star toggles
-- 关注, and 更多 opens the two hide durations plus restore. Both only change
-- the list; the topic keeps being observed.
local function actions(item: any, model: any): any
	return ui.node("row", { key = "actions", role = "fl.detail.actions", gap = "xs", wrap = true }, {
		ui.button(if item.followed then "★" else "☆", {
			key = "follow", size = "sm", variant = "quiet",
			on = item.followed == true,
			role = if item.followed then "fl.follow.on" else "fl.follow",
			title = if item.followed then "取消关注" else "关注",
			actions = { click = "follow=" .. item.id },
		}),
		ui.button("··· 更多", {
			key = "more", size = "sm", variant = "quiet", on = model.more_for == item.id,
			role = if model.more_for == item.id then "fl.more.open" else "fl.more",
			actions = { click = "more=" .. item.id },
		}),
	})
end

local function menu_button(item: any, label: string, key: string, act: string): any
	return ui.button(label, {
		key = key, size = "sm", variant = "quiet", role = "fl.more.item",
		actions = { click = act .. "=" .. item.id },
	})
end

local function more_menu(item: any): any
	local options = {}
	if item.shelved then
		table.insert(options, menu_button(item, "恢复显示", "restore", "restore"))
	end
	if item.shelved ~= "until_progress" then
		table.insert(options, menu_button(item, "收起至下次进展", "until", "shelve-until"))
	end
	if item.shelved ~= "always" then
		table.insert(options, menu_button(item, "一直收起", "always", "shelve-always"))
	end
	return ui.node("col", { key = "more", role = "fl.more.menu", gap = "xs" }, {
		ui.node("row", { key = "items", role = "fl.more.items", gap = "xs", wrap = true }, options),
		line({ t("收起后仍会记录新进展。", "muted") }, { key = "hint", role = "fl.more.hint" }),
	})
end

-- One compact metadata line: what it is, how much, its state, when it last
-- moved and who spoke. No repeated labels, names or ids.
local function meta_line(item: any): any
	local parts: { string } = { if item.involvement == "ambient" then "仅群发现" else "涉及我" }
	local chats = #evidence.buckets(item)
	if chats > 0 then table.insert(parts, tostring(chats) .. " 个会话") end
	local count = message_count(item)
	if count > 0 then table.insert(parts, tostring(count) .. " 条消息") end
	if item.shelved == "until_progress" then
		table.insert(parts, "已收起 · 有进展时恢复")
	elseif item.shelved == "always" then
		table.insert(parts, "已收起 · 手动恢复")
	end
	local short, full = time.format(views.latest(item))
	if short ~= "" then table.insert(parts, "最近消息 " .. short) end
	local who = participants(item, 3)
	if who ~= "" then table.insert(parts, who) end
	local cat_label = views.category_label(item.category)
	if cat_label then table.insert(parts, 1, "[" .. cat_label .. "]") end
	return line({ t(table.concat(parts, " · "), "muted") }, {
		key = "meta", role = "fl.summary.meta", title = if full ~= "" then full else nil,
	})
end

local function lede(item: any, model: any?, interactive: boolean): any
	local cat_label = views.category_label(item.category)
	local title_spans: { any } = {}
	if cat_label then
		local tone = if item.category == "issue" or item.category == "oncall" then "warning"
			elseif item.category == "decision" or item.category == "customer" then "accent"
			else "muted"
		table.insert(title_spans, t("[" .. cat_label .. "] ", tone))
	end
	table.insert(title_spans, t(topic_title(item), "strong"))
	local head: { any } = {
		line(title_spans, { key = "title", role = "fl.summary.title" }),
	}
	if interactive and model then table.insert(head, actions(item, model)) end
	local children: { any } = {
		ui.node("row", { key = "head", role = "fl.lede.head", justify = "between", gap = "sm", wrap = true }, head),
		meta_line(item),
	}
	return ui.node("col", { key = "lede", role = "fl.lede", gap = "xs" }, children)
end

local function related(item: any): any?
	local list = item.related_topics or {}
	if #list == 0 then return nil end
	local rows: { any } = {}
	for _, entry in list do
		local meta: { any } = { t(tostring(entry.reason or "历史关联"), "muted") }
		local full = ""
		if type(entry.settled_at) == "string" and entry.settled_at ~= "" then
			local short
			short, full = time.format(entry.settled_at)
			table.insert(meta, t(" · 记录于 " .. (if short ~= "" then short else entry.settled_at), "muted"))
		end
		table.insert(rows, ui.node("col", { key = tostring(entry.id), role = "fl.related.item", gap = "xs" }, {
			line({ t(tostring(entry.title or entry.id), "strong") }),
			line(meta, { role = "fl.progress.meta", title = full }),
			ui.node("row", { key = "actions", gap = "xs" }, {
				ui.button("查看历史结论", {
					key = "related-open_" .. tostring(entry.id), size = "sm", variant = "quiet",
					actions = { click = "related=" .. tostring(entry.id) },
				}),
			}),
		}))
	end
	return folded("related", "关联历史 · " .. tostring(#list), rows, true)
end

-- The overlay's read-only conclusion: a related history topic can be inspected
-- without becoming the editable selection.
function detail.preview(_model: any, item: any): any
	return ui.node("col", { key = "preview", role = "fl.preview", gap = "sm" }, {
		lede(item, nil, false),
		progress_block(item, nil),
	})
end

-- The per-topic coverage boundary: how far the topic's monitored sources were
-- actually read, where the gaps are, what is still backlog, and which sources
-- stopped being observed. Never inferred from message timestamps.
local function coverage_block(model: any, item: any): any
	local cov = views.topic_coverage(model, item)
	local rows: { any } = {
		line({ t("关联来源覆盖", "strong") }, { key = "title", role = "fl.coverage.title" }),
	}
	if cov.all_stopped then
		table.insert(rows, line({ t("关联群聊均已移出追踪范围，不再阻塞归入历史。", "muted") }, { role = "fl.coverage.note" }))
	elseif not views.history_scope(model.cfg.settings.chat_scope) then
		table.insert(rows, line({ t("当前按个人提及或强信号检索，未做群历史分页，因此没有「采集至」水位。", "muted") },
			{ role = "fl.coverage.note" }))
	elseif cov.covered_until then
		local parts: { any } = { t("已采集至 ", "muted"), t(views.coverage_time(cov.covered_until) or cov.covered_until, "strong") }
		if cov.start then
			table.insert(parts, t("（自 " .. (views.coverage_time(cov.start) or cov.start) .. "）", "muted"))
		end
		if cov.has_gaps then table.insert(parts, t(" · 有缺口", "warning")) end
		table.insert(rows, line(parts, { role = "fl.coverage.boundary" }))
	else
		table.insert(rows, line({ t("没有共同覆盖区间，按来源分别标注：", "muted") }, { role = "fl.coverage.note" }))
	end
	local per_source = cov.covered_until == nil
	if per_source and views.history_scope(model.cfg.settings.chat_scope) and not cov.all_stopped then
		for _, source in cov.sources do
			local parts: { any } = { t(source.chat_name, "strong") }
			if source.watermark then
				table.insert(parts, t(" · 采集至 " .. (views.coverage_time(source.watermark) or source.watermark), "muted"))
			else
				table.insert(parts, t(" · 尚未完成分页", "muted"))
			end
			if source.start then
				table.insert(parts, t(" · 自 " .. (views.coverage_time(source.start) or source.start), "muted"))
			end
			if source.error then table.insert(parts, t(" · " .. tostring(source.error), "warning")) end
			table.insert(rows, line(parts, { key = "src_" .. source.chat_id, role = "fl.coverage.gap" }))
		end
	else
		for _, gap in cov.gaps do
			local parts: { any } = { t(gap.chat_name, "strong") }
			if gap.watermark then
				table.insert(parts, t(" · 仅覆盖至 " .. (views.coverage_time(gap.watermark) or gap.watermark), "muted"))
			else
				table.insert(parts, t(" · 尚未完成分页", "muted"))
			end
			if gap.error and gap.error ~= "" then table.insert(parts, t(" · " .. tostring(gap.error), "warning")) end
			table.insert(rows, line(parts, { key = gap.chat_id, role = "fl.coverage.gap" }))
		end
	end
	for _, source in cov.pending_by_source do
		table.insert(rows, line({ t("积压：", "muted"), t(source.chat_name .. " " .. tostring(source.count) .. " 条", "accent") },
			{ key = "p_" .. source.chat_id, role = "fl.coverage.pending" }))
	end
	for _, source in cov.stopped_sources do
		table.insert(rows, line({ t("未追踪：", "muted"), t(source.chat_name, "strong") },
			{ key = "s_" .. source.chat_id, role = "fl.coverage.stopped" }))
	end
	if cov.undecided_count > 0 then
		table.insert(rows, line({ t("未判定：", "muted"), t(tostring(cov.undecided_count) .. " 条", "warning") },
			{ role = "fl.coverage.undecided" }))
	end
	return ui.node("col", { key = "coverage", role = "fl.coverage", gap = "xs" }, rows)
end

function detail.render(model: any, facts: any, wide: boolean): any
	local item = facts.item
	local children: { any } = {}
	if item then
		table.insert(children, lede(item, model, true))
		if model.more_for == item.id then table.insert(children, more_menu(item)) end
		table.insert(children, progress_block(item, facts))
		local cov = coverage_block(model, item)
		if cov then table.insert(children, cov) end
		local log = history(item, facts)
		if log then table.insert(children, log) end
		local unchanged = review.unchanged(model, item)
		if unchanged then
			table.insert(children, folded("unchanged", "已检查、无变化", { unchanged }, false))
		end
		local past = related(item)
		if past then table.insert(children, past) end
		if not wide then table.insert(children, thread.evidence_entry(model, item)) end
	else
		table.insert(children, line({ t("选择一个议题，查看当前进展、变化记录和跨群原始证据。", "muted") }, { role = "fl.empty" }))
	end
	return ui.node("col", { key = "right", role = "fl.detail", gap = "none" }, {
		ui.node("col", { key = "body", role = "fl.detail.body", gap = "lg" }, children),
	})
end

return detail
