-- The evidence pane: every observed message of a topic, grouped per chat or on
-- one timeline. Each message names its chat and can open that exact message in
-- Feishu. Nothing here marks, splits or mutates evidence.
local p = require("./primitives")
local evidence = require("./evidence")
local markup = require("../shared/markup")
local shared = require("../shared/text")
local time = require("../shared/time")
local ui, t, line = p.ui, p.t, p.line

local thread = {}
-- Inline keeps the newest messages only, whatever the mode; the overlay has all.
local INLINE_MESSAGES = 8

local function is_trigger(topic: any, id: string): boolean
	for _, bucket in topic.buckets or {} do
		if table.find(bucket.trigger_ids or {}, id) then return true end
		for _, message in bucket.messages or {} do
			if message.id == id and message.trigger == true then return true end
		end
	end
	return false
end

local function message_total(topic: any): number
	local total = 0
	for _, bucket in topic.buckets or {} do
		total += math.max(#bucket.message_ids, #bucket.messages)
	end
	return total
end

local function images(model: any, message: any): any
	local nodes = {}
	if model.cfg.settings.show_images and not message.deleted then
		for _, key in markup.images(tostring(message.content), 4) do
			local image = model.images and model.images[key]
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

-- `link` is the evidence message's own Feishu link, resolved by the caller from
-- `message.link` (or the bucket's newest link for that exact message).
local function message_node(model: any, topic: any, key: string, message: any, chat: string?, chat_id: string?, link: string?): any
	local short, full = time.format(tostring(message.time or ""))
	local id = tostring(message.id or "")
	local hit = is_trigger(topic, id)
	local head: { any } = {}
	if chat then table.insert(head, t("[" .. chat .. "] ", "accent")) end
	table.insert(head, t(tostring(message.sender or ""), "strong"))
	local right: { any } = { line({ t(short, "muted") }, { title = full }) }
	if id ~= "" and shared.is_chat_link(link) then
		table.insert(right, ui.button("在飞书打开", {
			key = "open_" .. id, size = "sm", variant = "quiet",
			title = (if chat then chat .. " · " else "") .. id,
			actions = { click = "open-evidence=" .. tostring(chat_id or message.chat_id or "") .. ":" .. id },
		}))
	end
	return ui.node("col", { key = key, role = if hit then "fl.msg.hit" else "fl.msg", gap = "xs" }, {
		ui.node("row", { justify = "between", gap = "sm", wrap = true }, {
			line(head),
			ui.node("row", { key = "right", gap = "xs", wrap = true }, right),
		}),
		line(if message.deleted then { t("[消息已撤回]", "muted") } else markup.clean(tostring(message.content or "")), { role = "fl.msg.text" }),
		images(model, message),
	})
end

local function open_chat(bucket: any): any?
	if not shared.is_chat_link(bucket.latest_link) then return nil end
	return ui.button("在飞书打开", {
		key = "open-chat_" .. tostring(bucket.chat_id), size = "sm", variant = "quiet",
		actions = { click = "open-chat=" .. tostring(bucket.chat_id) },
	})
end

-- Grouped by chat, newest chat first. Only the chats the window actually kept
-- are rendered; nothing collapses, because the header already owns the cap.
local function grouped(model: any, topic: any, entries: { evidence.Entry }, full: boolean): { any }
	local kept: { [string]: { evidence.Entry } } = {}
	for _, entry in entries do
		kept[entry.chat_id] = kept[entry.chat_id] or {}
		table.insert(kept[entry.chat_id], entry)
	end
	local nodes: { any } = {}
	for _, bucket in evidence.buckets(topic) do
		local chat_id = tostring(bucket.chat_id or "")
		local list = kept[chat_id]
		if list and #list > 0 then
			local caption: { any } = { t(tostring(bucket.chat_name or chat_id), "strong") }
			if full then table.insert(caption, t(" · " .. tostring(#list) .. " 条", "muted")) end
			local actions: { any } = {}
			local link = open_chat(bucket)
			if link then table.insert(actions, link) end
			local children: { any } = {
				ui.node("row", { key = "head", role = "fl.group.head", justify = "between", gap = "sm", wrap = true }, {
					line(caption),
					ui.node("row", { key = "actions", gap = "xs", wrap = true }, actions),
				}),
			}
			for _, entry in list do
				table.insert(children, message_node(model, topic, chat_id .. "_" .. entry.id, entry.message, nil, chat_id, entry.link))
			end
			table.insert(nodes, ui.node("col", { key = "group_" .. chat_id, role = "fl.context.group", gap = "xs" }, children))
		end
	end
	return nodes
end

local function timeline(model: any, topic: any, entries: { evidence.Entry }): { any }
	local nodes: { any } = {}
	for _, entry in entries do
		table.insert(nodes, message_node(model, topic, "timeline_" .. evidence.key(entry.chat_id, entry.id), entry.message, entry.chat, entry.chat_id, entry.link))
	end
	return nodes
end

-- Quiet header: one title line with the only cap count in the pane, then the
-- mode switch and (inline) the way to the unwindowed overlay.
local function header(model: any, total: number, shown: number, full: boolean): any
	local mode = model.thread_view or "chat"
	local caption: { any } = { t("原始证据", "strong") }
	if total > 0 and not full then
		if shown < total then
			table.insert(caption, t(" · 最近 " .. tostring(shown) .. "/" .. tostring(total) .. " 条", "muted"))
		else
			table.insert(caption, t(" · 共 " .. tostring(total) .. " 条", "muted"))
		end
	end
	local actions: { any } = {
		ui.button("按群分组", { key = "chat", size = "sm", variant = "quiet", on = mode == "chat", actions = { click = "thread-view=chat" } }),
		ui.button("统一时间线", { key = "timeline", size = "sm", variant = "quiet", on = mode == "timeline", actions = { click = "thread-view=timeline" } }),
	}
	if not full and shown < total then
		table.insert(actions, ui.button("全部 " .. tostring(total) .. " 条", {
			key = "all", size = "sm", variant = "quiet", title = "打开全部原始消息",
			actions = { click = "open-thread" },
		}))
	end
	return ui.node("row", { key = "head", role = "fl.context.head", justify = "between", gap = "sm", wrap = true }, {
		line(caption),
		ui.node("row", { key = "actions", gap = "xs", wrap = true }, actions),
	})
end

local function body(model: any, topic: any, mode: string, entries: { evidence.Entry }, full: boolean): { any }
	local children: { any } = {}
	if #entries == 0 then
		table.insert(children, line({ t(if message_total(topic) == 0 then "这条议题还没有缓存的证据。" else "还没有缓存的消息。", "muted") }, { role = "fl.empty" }))
	elseif mode == "timeline" then
		for _, node in timeline(model, topic, entries) do table.insert(children, node) end
	else
		for _, node in grouped(model, topic, entries, full) do table.insert(children, node) end
	end
	if topic.thread_error then
		table.insert(children, line({ t("未能读取会话上下文：" .. tostring(topic.thread_error), "muted") }, { role = "fl.context.error" }))
	end
	return children
end

-- The wide right-hand inspector: a fixed header and one independently scrolling
-- list, hard-capped so a huge chat never takes over the workbench.
function thread.render(model: any, topic: any): any
	local all = evidence.entries(topic)
	local window = evidence.window(all, INLINE_MESSAGES)
	local mode = model.thread_view or "chat"
	return ui.node("col", { key = "thread", role = "fl.context", gap = "none" }, {
		header(model, #all, #window, false),
		ui.node("col", { key = "list", role = "fl.context.list", gap = "sm" }, body(model, topic, mode, window, false)),
	})
end

-- The same evidence without the window, for the overlay. The overlay body owns
-- scrolling, so this column does not scroll itself.
function thread.full(model: any, topic: any): any
	local mode = model.thread_view or "chat"
	local all = evidence.entries(topic)
	return ui.node("col", { key = "full", role = "fl.context.full", gap = "sm" }, {
		header(model, #all, #all, true),
		ui.node("col", { key = "list", role = "fl.context.list", gap = "sm" }, body(model, topic, mode, all, true)),
	})
end

-- Narrow/tablet: an entry line, not a second transcript. 「查看原始消息」 always
-- opens the overlay, even for a single message, so a phone never hides evidence.
function thread.evidence_entry(model: any, topic: any): any
	local entries = evidence.entries(topic)
	local total = #entries
	local latest = evidence.latest(entries)
	local actions: { any } = {
		ui.button(if model.dialog == topic.id then "正在查看原始消息" else "查看原始消息", {
			key = "open", size = "sm", variant = "quiet", on = model.dialog == topic.id,
			title = "打开原始消息，可按群分组或按时间线查看",
			actions = { click = "open-thread" },
		}),
	}
	if latest and shared.is_chat_link(latest.link) then
		table.insert(actions, ui.button("在飞书打开", {
			key = "latest", size = "sm", variant = "quiet",
			title = latest.chat .. " · " .. latest.id,
			actions = { click = "open-evidence=" .. latest.chat_id .. ":" .. latest.id },
		}))
	end
	local caption: { any } = { t("原始证据", "strong") }
	table.insert(caption, t(if total > 0 then " · 共 " .. tostring(total) .. " 条" else " · 暂无缓存", "muted"))
	local children: { any } = {
		ui.node("row", { key = "head", role = "fl.evidence.head", justify = "between", gap = "sm", wrap = true }, {
			line(caption),
			ui.node("row", { key = "actions", gap = "xs", wrap = true }, actions),
		}),
	}
	if latest then
		local short, full = time.format(latest.time)
		table.insert(children, line({
			t("最近：", "muted"), t(latest.chat, "strong"),
			t(" · " .. (if short ~= "" then short else latest.time), "muted"),
		}, { key = "meta", role = "fl.evidence.meta", title = full .. " · " .. latest.chat_id .. " · " .. latest.id }))
	end
	return ui.node("col", { key = "evidence", role = "fl.evidence", gap = "xs" }, children)
end

return thread
