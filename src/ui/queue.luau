local p = require("./primitives")
local ids = require("./ids")
local status = require("../core/status")
local views = require("../core/views")
local text = require("../shared/text")
local time = require("../shared/time")
local ui, t, line = p.ui, p.t, p.line

local queue = {}


local function totals(topic: any): (number, number, number)
	local chats, total, mentions = 0, 0, 0
	for _, bucket in topic.buckets do
		chats += 1
		total += #bucket.message_ids
		for _, message in bucket.messages do
			if message.mention then mentions += 1 end
		end
	end
	return chats, total, mentions
end

local function pending_targets(topic: any): number
	local count = 0
	for _, target in topic.reply_targets or {} do
		if target.status == nil then count += 1 end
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

local function title(topic: any): string
	local judgment = topic.analysis and topic.analysis.judgment
	if judgment and not judgment.manual and judgment.summary ~= "" then return judgment.summary end
	if type(topic.title) == "string" and topic.title ~= "" then return topic.title end
	for _, bucket in topic.buckets do
		local messages = bucket.messages
		if messages[#messages] then return messages[#messages].content end
	end
	return "（无标题议题）"
end

local function meta(topic: any): string
	local parts = {}
	local groups, total, mentions = totals(topic)
	table.insert(parts, tostring(groups) .. " 个会话")
	table.insert(parts, tostring(total) .. " 条")
	local signals = topic.signals
	if mentions > 0 then table.insert(parts, "@我 " .. tostring(mentions)) end
	if signals.has_dm then table.insert(parts, "私聊") end
	if (signals.starred_count or 0) > 0 then table.insert(parts, "星标 " .. tostring(signals.starred_count)) end
	local pending = pending_targets(topic)
	if pending > 0 then table.insert(parts, tostring(pending) .. " 待回复") end
	local who = participants(topic, 2)
	if who ~= "" then table.insert(parts, who) end
	return table.concat(parts, " · ")
end

local function label(topic: any): { string }
	local value = status.LABELS[status.of(topic)] or { status.of(topic), "muted" }
	if topic.disposition == "muted" then
		return { "已静默", "muted" }
	elseif topic.resolution_hint and not status.settled(topic) then
		return { "可能已解决", "warning" }
	elseif topic.task and (topic.task.new_messages or 0) > 0 then
		return { "任务期间有新消息", "warning" }
	end
	return value
end

-- The queue's involvement filters: 全部 / 涉及我 / 仅群发现 / 跨群. Counts come
-- from core/update; without them the buttons still switch filters.
function queue.filters(model: any, facts: any): any
	if model.view == "bot" then
		return ui.node("row", { key = "filters", role = "fl.filters", gap = "xs", wrap = true }, {
			line({ t(views.bot_label(model.cfg.bot_name) .. " · 指令与任务 · 含已处理", "muted") }),
		})
	end
	local defs = facts.filters
	local current = model.filter or "all"
	local nodes = {}
	for _, def in defs do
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

local function foot(model: any, facts: any): any?
	if model.view == "bot" then return nil end
	local count = 0
	for _, def in facts.views do
		if def.id == "fyi" then count = def.count end
	end
	if model.view == "fyi" and not model.person then
		return ui.node("row", { key = "quiet", role = "fl.queue.foot", justify = "between", gap = "sm" }, {
			line({ t("正在看可忽略与已静默的议题", "muted") }),
			ui.button("返回", { key = "back", size = "sm", variant = "quiet", actions = { click = "view=pending" } }),
		})
	elseif count == 0 then
		return nil
	end
	return ui.node("row", { key = "quiet", role = "fl.queue.foot", justify = "between", gap = "sm" }, {
		line({ t("可忽略 " .. tostring(count) .. " 个议题", "muted") }),
		ui.button("查看", { key = "show", size = "sm", variant = "quiet", actions = { click = "view=fyi" } }),
	})
end

function queue.render(model: any, facts: any, list_cells: number): any
	local items = {}
	for _, topic in facts.queue do
		local judgment = topic.analysis and topic.analysis.judgment
		local state = label(topic)
		local timestamp, full_time = time.format(tostring(topic.updated_at or topic.created_at or ""))
		local cells = math.max(8, list_cells)
		local pri = if judgment and not judgment.manual then "[" .. judgment.pri .. "] " else ""
		local spans: { any } = {
			t(pri, "strong"),
			text.fit(title(topic), math.max(6, cells - text.cells(pri) - 2)),
		}
		if status.unread(topic) then table.insert(spans, t(" ●", "accent")) end
		if topic.disposition == "muted" then table.insert(spans, t(" ⏸", "muted")) end
		table.insert(spans, "\n")
		table.insert(spans, t(text.fit(meta(topic), cells), "muted"))
		table.insert(items, ui.node("item", {
			key = topic.id, role = if topic.disposition == "muted" then "fl.queue.topic.muted" else "fl.queue.topic", title = full_time,
			label = spans,
			value = { t(timestamp, "muted"), "\n", t(state[1], state[2]) },
		}))
	end
	local empty = if model.loading then "正在聚合飞书消息…" else "这里没有待处理的议题了。"
	if model.view == "bot" then
		empty = if (model.cfg.settings.bot_profile or "") == "" then "尚未配置专用机器人。请在设置中填写 lark-cli profile，再按提示绑定你的账号。"
			elseif not model.cfg.bot_owner then "请按上方提示绑定 " .. views.bot_label(model.cfg.bot_name) .. "，之后在群里 @ 它发送指令。"
			else views.bot_label(model.cfg.bot_name) .. " 暂无已接收的指令。这里汇总当前机器人的指令与任务，包含已处理事项。"
	end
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
	if facts.has_more and model.view ~= "bot" then
		table.insert(children, ui.node("row", { key = "more", role = "fl.queue.foot", justify = "between", gap = "sm" }, {
			line({ t("还有更早的议题", "muted") }),
			ui.button(if model.loading_more then "加载中…" else "加载更早", {
				key = "load", size = "sm", variant = "quiet", keys = { "m" },
				actions = { click = "load-more" }, busy = model.loading_more == true, disabled = model.loading == true,
			}),
		}))
	end
	local footer = foot(model, facts)
	if footer then
		table.insert(children, footer)
	end
	return ui.node("col", { key = "queue", role = "fl.queue.panel", grow = 1, gap = "none" }, children)
end

return queue
