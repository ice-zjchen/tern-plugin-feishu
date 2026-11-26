--!strict
-- Read-only topic detail: the title and its coverage, the latest recorded
-- progress with all of its sources, the ordered progress history, historic
-- links, and (on the narrow layout) a quote of the newest evidence. There are
-- no reply, task, mute, split, merge or triage affordances here.
local p = require("./primitives")
local thread = require("./thread")
local views = require("../core/views")
local markup = require("../shared/markup")
local shared = require("../shared/text")
local time = require("../shared/time")
local ui, t, line, folded = p.ui, p.t, p.line, p.folded

local detail = {}

local function buckets(topic: any): { any }
	local list = {}
	for _, bucket in topic.buckets or {} do table.insert(list, bucket) end
	table.sort(list, function(a, b) return tostring(a.latest_time or "") > tostring(b.latest_time or "") end)
	return list
end

local function message_count(topic: any): number
	local count = 0
	for _, bucket in topic.buckets or {} do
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
	for _, bucket in buckets(topic) do
		local messages = bucket.messages or {}
		if messages[#messages] then return markup.clean(tostring(messages[#messages].content or "")) end
	end
	return "（无标题议题）"
end

-- Every source is shown with its chat name and message id. The link uses
-- core's `open-evidence` action, which resolves the message inside this topic
-- before opening Feishu; only sources that actually have a link get a button.
local function source_rows(item: any, entry: any, key: string): { any }
	local rows: { any } = {}
	for index, source in views.progress_sources(item, entry) do
		local children: { any } = {
			line({ t("来源 ", "muted"), t(source.chat_name, "strong"), t(" · " .. source.message_id, "muted") },
				{ key = "from", role = "fl.progress.meta" }),
		}
		if shared.is_chat_link(source.link) then
			table.insert(children, ui.button("在飞书打开", {
				key = "open_" .. key .. "_" .. tostring(index), size = "sm", variant = "quiet",
				title = source.chat_name .. " · " .. source.message_id,
				actions = { click = "open-evidence=" .. source.chat_id .. ":" .. source.message_id },
			}))
		end
		table.insert(rows, ui.node("row", {
			key = key .. "_" .. tostring(index), role = "fl.progress.source", gap = "xs", wrap = true,
		}, children))
	end
	return rows
end

local function progress_block(item: any, facts: any?): any
	local current = if facts and facts.current_progress then facts.current_progress else views.current_progress(item)
	local children: { any } = {
		line({ t("当前进展", "strong") }, { key = "head", role = "fl.progress.title" }),
	}
	if current then
		local short, full = time.format(current.at)
		local rows: { any } = {
			line({ markup.clean(current.summary) }, { key = "summary", role = "fl.progress.summary" }),
			line({ t(if short ~= "" then short else current.at, "muted") },
				{ key = "at", title = full, role = "fl.progress.meta" }),
		}
		for _, node in source_rows(item, current, "current") do
			table.insert(rows, node)
		end
		table.insert(children, ui.node("col", { key = "current", role = "fl.progress.current", gap = "xs" }, rows))
	else
		table.insert(children, line({ t("暂无进展，等待新的消息变化。", "muted") }, { key = "empty", role = "fl.progress.empty" }))
	end
	return ui.node("col", { key = "progress", role = "fl.progress", gap = "sm" }, children)
end

-- Only the entries before the current understanding. The newest accepted change
-- is shown above as 当前进展, so repeating it here would duplicate the same
-- conclusion.
local function history(item: any, facts: any?): any?
	local entries = if facts and facts.progress then facts.progress else views.progress(item)
	local older = #entries - 1
	if older < 1 then return nil end
	local rows: { any } = {}
	for i = 1, older do
		local entry = entries[i]
		local short, full = time.format(entry.at)
		local sources = views.progress_sources(item, entry)
		local head: { any } = { t(if short ~= "" then short else entry.at, "muted") }
		if sources[1] then table.insert(head, t(" · " .. sources[1].chat_name, "muted")) end
		local children: { any } = {
			line(head, { role = "fl.progress.meta", title = full }),
			line({ markup.clean(entry.summary) }, { role = "fl.progress.summary" }),
		}
		for _, node in source_rows(item, entry, "history_" .. tostring(i)) do
			table.insert(children, node)
		end
		table.insert(rows, ui.node("col", { key = "p" .. tostring(i), role = "fl.progress.entry", gap = "xs" }, children))
	end
	return folded("progress-history", "进展记录 · " .. tostring(older), rows, true)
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

local function summary(item: any, model: any?, interactive: boolean): any
	local parts = {}
	table.insert(parts, if item.involvement == "ambient" then "仅群发现" else "涉及我")
	table.insert(parts, tostring(#buckets(item)) .. " 个会话")
	table.insert(parts, tostring(message_count(item)) .. " 条消息")
	local who = participants(item, 3)
	if who ~= "" then table.insert(parts, who) end
	if item.shelved == "until_progress" then
		table.insert(parts, "已收起 · 有进展时恢复")
	elseif item.shelved == "always" then
		table.insert(parts, "已收起 · 手动恢复")
	end
	local short, full = time.format(views.latest(item))
	if short ~= "" then table.insert(parts, "最近消息 " .. short) end
	local children: { any } = {
		line({ t(topic_title(item), "strong") }, { key = "title", role = "fl.summary.title" }),
		line({ t(table.concat(parts, " · "), "muted") }, { key = "meta", role = "fl.summary.meta", title = full }),
	}
	if interactive and model then table.insert(children, actions(item, model)) end
	return ui.node("col", { key = "summary", role = "fl.summary", gap = "xs" }, children)
end

local function chips(item: any): any?
	local nodes: { any } = {}
	for _, bucket in buckets(item) do
		table.insert(nodes, line({ t(tostring(bucket.chat_name or bucket.chat_id or "会话"), "strong") }, {
			key = "chat_" .. tostring(bucket.chat_id), role = "fl.chip",
			title = if bucket.chat_type == "p2p" then "私聊" else "群聊",
		}))
	end
	if #nodes == 0 then return nil end
	return ui.node("row", { key = "chips", role = "fl.chips", gap = "xs", wrap = true }, nodes)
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
	return folded("history", "关联历史 · " .. tostring(#list), rows, true)
end

-- The overlay's read-only conclusion: a related history topic can be inspected
-- without becoming the editable selection.
function detail.preview(_model: any, item: any): any
	return ui.node("col", { key = "preview", role = "fl.preview", gap = "sm" }, {
		summary(item, nil, false),
		progress_block(item, nil),
	})
end

function detail.render(model: any, facts: any, wide: boolean): any
	local item = facts.item
	if not item then
		return ui.node("col", { key = "right", role = "fl.detail", gap = "lg" }, {
			line({ t("选择一个议题，查看当前进展、变化记录和跨群原始证据。", "muted") }, { role = "fl.empty" }),
		})
	end
	local children: { any } = { summary(item, model, true) }
	if model.more_for == item.id then table.insert(children, more_menu(item)) end
	table.insert(children, progress_block(item, facts))
	local log = history(item, facts)
	if log then table.insert(children, log) end
	local chat_row = chips(item)
	if chat_row then table.insert(children, chat_row) end
	local past = related(item)
	if past then table.insert(children, past) end
	if not wide then
		table.insert(children, thread.quote(model, item))
	end
	return ui.node("col", { key = "right", role = "fl.detail", gap = "lg" }, children)
end

return detail
