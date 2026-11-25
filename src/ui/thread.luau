local p = require("./primitives")
local status = require("../core/status")
local markup = require("../shared/markup")
local time = require("../shared/time")
local ui, t, line = p.ui, p.t, p.line

local thread = {}
local INLINE_MESSAGES = 6

local function chat_name(bucket: any): string
	return tostring(bucket.chat_name or bucket.chat_id or "会话")
end

-- Buckets newest first. v4 migration guarantees every topic has buckets.
local function buckets(topic: any): { any }
	local list = {}
	for _, bucket in topic.buckets do table.insert(list, bucket) end
	table.sort(list, function(a, b) return tostring(a.latest_time or "") > tostring(b.latest_time or "") end)
	return list
end

local function message_total(topic: any): number
	local total = 0
	for _, bucket in topic.buckets do
		total += math.max(#bucket.message_ids, #bucket.messages)
	end
	return total
end

local function images(model: any, message: any): any
	local nodes = {}
	if model.cfg.settings.show_images and not message.deleted then
		for _, key in markup.images(tostring(message.content), 4) do
			local image = model.images[key]
			if image and image.blob then
				table.insert(nodes, ui.node("image", { key = key, blob = image.blob, role = "fl.image", alt = "消息图片", max = { h = "14lines" } }))
			elseif image and image.failed then
				table.insert(nodes, line({ t("[图片加载失败]", "muted") }, { key = key }))
			else
				table.insert(nodes, line({ t(if image then "[图片加载中…]" else "[图片未加载，重新选择消息或刷新]", "muted") }, { key = key }))
			end
		end
	end
	return ui.node("col", { key = "images", gap = "xs" }, nodes)
end

local function message_node(model: any, topic: any, key: string, message: any, chat: string?, allow_mark: boolean?): any
	local short, full = time.format(tostring(message.time or ""))
	local id = tostring(message.id or "")
	local marked = model.marked and model.marked[id] == true
	local hit = status.is_trigger(topic, id)
	local head: { any } = {}
	if chat then table.insert(head, t("[" .. chat .. "] ", "accent")) end
	table.insert(head, t(tostring(message.sender or ""), "strong"))
	local role = if marked then "fl.msg.marked" elseif hit then "fl.msg.hit" else "fl.msg"
	local right: { any } = { line({ t(short, "muted") }, { title = full }) }
	if allow_mark ~= false then
		table.insert(right, ui.button(if marked then "已选" else "选", {
			key = "mark_" .. id, size = "sm", variant = "quiet", on = marked,
			title = "标记这条消息，用于拆分为新 Topic 或移入其他 Topic",
			actions = { click = "mark=" .. id },
		}))
	end
	return ui.node("col", { key = key, role = role, gap = "xs" }, {
		ui.node("row", { justify = "between", gap = "sm", wrap = true }, {
			line(head),
			ui.node("row", { key = "right", gap = "xs", wrap = true }, right),
		}),
		line(if message.deleted then { t("[消息已撤回]", "muted") } else markup.clean(tostring(message.content or "")), { role = "fl.msg.text" }),
		images(model, message),
	})
end

local function grouped(model: any, topic: any, allow_mark: boolean?): { any }
	local nodes = {}
	for _, bucket in buckets(topic) do
		local list = bucket.messages or {}
		local actions: { any } = {}
		if bucket.latest_link then
			table.insert(actions, ui.button("在飞书打开", { key = "open-chat_" .. tostring(bucket.chat_id), size = "sm", variant = "quiet", actions = { click = "open-chat=" .. tostring(bucket.chat_id) } }))
		end
		local children: { any } = {
			ui.node("row", { key = "head", role = "fl.group.head", justify = "between", gap = "sm", wrap = true }, {
				line({ t(chat_name(bucket), "strong"), t(" · " .. tostring(#list) .. " 条", "muted") }),
				ui.node("row", { key = "actions", gap = "xs", wrap = true }, actions),
			}),
		}
		if #list == 0 then
			table.insert(children, line({ t("还没有缓存的消息", "muted") }))
		end
		for i, message in list do
			table.insert(children, message_node(model, topic, tostring(bucket.chat_id) .. "_" .. tostring(i), message, nil, allow_mark))
		end
		table.insert(nodes, p.folded("group_" .. tostring(bucket.chat_id), chat_name(bucket), children, true))
	end
	return nodes
end

-- Metadata alongside the live message, never a copy of it.
local function timeline_entries(topic: any): { any }
	local entries = {}
	for _, bucket in buckets(topic) do
		local chat = chat_name(bucket)
		for _, message in bucket.messages do
			table.insert(entries, { message = message, chat = chat, id = tostring(message.id or ""), time = tostring(message.time or "") })
		end
	end
	table.sort(entries, function(a, b)
		if a.time ~= b.time then return a.time < b.time end
		return a.id < b.id
	end)
	return entries
end

local function timeline(model: any, topic: any, allow_mark: boolean?): { any }
	local nodes = {}
	for i, entry in timeline_entries(topic) do
		table.insert(nodes, message_node(model, topic, "timeline_" .. tostring(i), entry.message, entry.chat, allow_mark))
	end
	return nodes
end

local function header(model: any, topic: any, total: number): any
	local mode = model.thread_view or "chat"
	return ui.node("row", { key = "head", role = "fl.context.head", justify = "between", gap = "sm", wrap = true }, {
		line({ t("原始证据", "strong"), t(" · " .. tostring(#buckets(topic)) .. " 个群 · " .. tostring(total) .. " 条", "muted") }),
		ui.node("row", { key = "actions", gap = "xs", wrap = true }, {
			ui.button("按群分组", { key = "chat", size = "sm", variant = "quiet", on = mode == "chat", actions = { click = "thread-view=chat" } }),
			ui.button("统一时间线", { key = "timeline", size = "sm", variant = "quiet", on = mode == "timeline", actions = { click = "thread-view=timeline" } }),
			if total > INLINE_MESSAGES then ui.button("全部 " .. tostring(total) .. " 条", { key = "all", size = "sm", variant = "quiet", actions = { click = "open-thread" } }) else nil,
		}),
	})
end

local function scope(topic: any): string
	return tostring(#buckets(topic)) .. " 个群 · 触发消息高亮 · 点「选」标记后可拆分"
end

-- The right-hand pane: grouped by chat, or one timeline. Both keep the latest
-- evidence visible; the full overlay lists everything.
function thread.render(model: any, topic: any): any
	local mode = model.thread_view or "chat"
	local total = message_total(topic)
	local children: { any } = {
		header(model, topic, total),
		line({ t(scope(topic), "muted") }, { role = "fl.context.meta" }),
	}
	if mode == "timeline" then
		local entries = timeline_entries(topic)
		local first, last = math.max(1, #entries - INLINE_MESSAGES + 1), #entries
		-- Keep the newest trigger visible even when the tail no longer contains it.
		for i, entry in entries do
			if status.is_trigger(topic, entry.id) and i < first then
				first = math.max(1, i - 1)
				last = math.min(#entries, first + INLINE_MESSAGES - 1)
			end
		end
		for i = first, last do
			local entry = entries[i]
			table.insert(children, message_node(model, topic, "timeline_" .. tostring(i), entry.message, entry.chat))
		end
	else
		for _, node in grouped(model, topic, true) do table.insert(children, node) end
	end
	if topic.thread_error then
		table.insert(children, line({ t("未能读取会话上下文：" .. tostring(topic.thread_error), "muted") }))
	end
	return ui.node("col", { key = "thread", role = "fl.context.thread", gap = "sm" }, children)
end

-- The same evidence without the inline window, for the overlay.
function thread.full(model: any, topic: any, allow_mark: boolean?): any
	local mode = model.thread_view or "chat"
	local children: { any } = {
		header(model, topic, message_total(topic)),
		line({ t(scope(topic), "muted") }, { role = "fl.context.meta" }),
	}
	if mode == "timeline" then
		for _, node in timeline(model, topic, allow_mark) do table.insert(children, node) end
	else
		for _, node in grouped(model, topic, allow_mark) do table.insert(children, node) end
	end
	return ui.node("col", { key = "full", role = "fl.context.thread.full", gap = "sm" }, children)
end

-- A phone's compact quote of the newest evidence, with a way to the full list.
function thread.quote(model: any, topic: any): any
	local list = buckets(topic)
	local children: { any } = {}
	local total = message_total(topic)
	for i = 1, math.min(#list, 2) do
		local bucket = list[i]
		local messages = bucket.messages or {}
		local newest = messages[#messages]
		if newest then
			table.insert(children, message_node(model, topic, "quote_" .. tostring(i), newest, chat_name(bucket)))
		end
	end
	if #children == 0 then
		table.insert(children, line({ t("这条议题还没有缓存的证据。", "muted") }))
	end
	local actions: { any } = {}
	if total > 1 then
		table.insert(actions, ui.button("查看全部 " .. tostring(total) .. " 条证据", { key = "all", size = "sm", variant = "quiet", actions = { click = "open-thread" } }))
	end
	if list[1] and list[1].latest_link then
		table.insert(actions, ui.button("在飞书打开", { key = "open-chat_" .. tostring(list[1].chat_id), size = "sm", variant = "quiet", actions = { click = "open-chat=" .. tostring(list[1].chat_id) } }))
	end
	table.insert(children, ui.node("row", { key = "actions", gap = "xs", wrap = true }, actions))
	return ui.node("col", { key = "quote", role = "fl.quote", gap = "xs" }, children)
end

return thread
