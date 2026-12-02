--!strict
-- Manual review of what observation decided: the ignored (`noise`) receipts
-- with their bounded body cache, the explicitly admitted 「已检查、无变化」
-- evidence of a topic, and the 「未判定」 quarantine. Every list is a view over
-- stored receipts and markers; nothing here infers a verdict from a missing
-- citation and no preview is fabricated when a body is unavailable.
local p = require("./primitives")
local markup = require("../shared/markup")
local time = require("../shared/time")
local text = require("../shared/text")
local ui, t, line = p.ui, p.t, p.line

local review = {}

local PAGE = 30
local TARGET_PAGE = 10

local function topic_label(topic: any): string
	local title = if type(topic.title) == "string" then markup.clean(topic.title) else ""
	if string.find(title, "%S") then return title end
	return "（无标题议题）"
end

local function target_title(model: any, topic_id: any): string?
	if type(topic_id) ~= "string" or topic_id == "" then return nil end
	for _, topic in model.topics or {} do
		if topic.id == topic_id then return topic_label(topic) end
	end
	return nil
end

-- The latest correction for one message, so the row can state where it stands
-- instead of the list silently dropping a corrected message.
local function correction_for(model: any, msg_id: string): any?
	local latest = nil
	for _, rec in model.corrections or {} do
		if rec.message_id == msg_id and (not latest or (rec.corrected_at or 0) >= (latest.corrected_at or 0)) then
			latest = rec
		end
	end
	return latest
end

local function body_for(model: any, msg_id: string): any?
	return if model.review_bodies then model.review_bodies[msg_id] else nil
end

local function message_in(topic: any, chat_id: string, msg_id: string): any?
	local bucket = topic.buckets and topic.buckets[chat_id]
	if not bucket then return nil end
	for _, message in bucket.messages or {} do
		if message.id == msg_id then return message end
	end
	return nil
end

-- On a body-backed move the message no longer lives in the old topic, but a
-- correction pending or missing-body must stay visible. Prefer the locator the
-- topic still holds; never invent one from a citation-less absence.
local function located_body(model: any, chat_id: string, msg_id: string): any?
	local cached = body_for(model, msg_id)
	if cached and type(cached.message) == "table" then return cached.message end
	for _, topic in model.topics or {} do
		if chat_id ~= "" then
			local message = message_in(topic, chat_id, msg_id)
			if message then return message end
		else
			for _, bucket in topic.buckets or {} do
				for _, message in bucket.messages or {} do
					if message.id == msg_id then return message end
				end
			end
		end
	end
	return nil
end

local function status_line(model: any, msg_id: string): any?
	local rec = correction_for(model, msg_id)
	if not rec then return nil end
	if rec.reeval_status == "pending" then
		return line({ t("归属已改，进展待判", "accent") }, { key = "correction", role = "fl.review.status.pending" })
	elseif rec.reeval_status == "missing_body" then
		return line({ t("缺少原文，无法重评", "warning") }, { key = "correction", role = "fl.review.status.missing" })
	end
	local target = target_title(model, rec.target_topic_id)
	return line({ t(if target then "已重评 · 归入 " .. target else "已重评", "muted") },
		{ key = "correction", role = "fl.review.status.done" })
end

local function preview_of(message: any): any
	if type(message) ~= "table" then
		return t("正文未缓存或已过期，仅保留收据定位", "muted")
	end
	if message.deleted == true then return t("[消息已撤回]", "muted") end
	local content = markup.clean(text.clip(tostring(message.content or ""), 200))
	if not string.find(content, "%S") then return t("（空正文）", "muted") end
	return t(content)
end

local function shared_link(link: any): boolean
	return type(link) == "string" and text.is_chat_link(link)
end

local function body_row(model: any, chat_id: string, msg_id: string, link: string?): any
	local cached = body_for(model, msg_id)
	local located = located_body(model, chat_id, msg_id)
	local target_link = link
	if not shared_link(target_link) and type(located) == "table" then target_link = located.link end
	local actions: { any } = {
		ui.button("其实相关", { key = "pick", role = "fl.review.correct", size = "sm", variant = "quiet", actions = { click = "review-pick=" .. msg_id } }),
	}
	if shared_link(target_link) then
		table.insert(actions, ui.button("在飞书打开", {
			key = "open", size = "sm", variant = "quiet", title = chat_id .. " · " .. msg_id,
			actions = { click = "review-open=" .. msg_id },
		}))
	end
	local textNode: any
	if cached and cached.pending then
		textNode = line({ t("正在读取原文…", "muted") }, { key = "body", role = "fl.review.body" })
	elseif cached and cached.error then
		textNode = line({ t("当前无法核实：" .. tostring(cached.error), "muted") },
			{ key = "body", role = "fl.review.body.unavailable" })
	elseif cached and type(cached.message) == "table" then
		textNode = line({ preview_of(cached.message) }, { key = "body", role = "fl.review.body" })
	else
		textNode = if located then line({ preview_of(located) }, { key = "body", role = "fl.review.body" })
			else line({ t("正文未缓存或已过期，仅保留收据定位", "muted") }, { key = "body", role = "fl.review.body.missing" })
	end
	local needs_reread = not (cached and type(cached.message) == "table" and not cached.error and cached.message.deleted ~= true)
	if needs_reread then
		table.insert(actions, ui.button("重读原文", {
			key = "reread", role = "fl.review.reread", size = "sm", variant = "quiet", title = "重新读取仍在授权的原消息；失败不等于撤回",
			actions = { click = "review-reread=" .. msg_id },
		}))
	end
	return ui.node("col", { key = "row_" .. msg_id, role = "fl.review.item", gap = "xs" }, {
		textNode,
		ui.node("row", { key = "actions", role = "fl.review.actions", gap = "xs", wrap = true }, actions),
	})
end

-- Candidate targets for a correction. Only ordinary observed topics are offered;
-- a protected bot topic is never an ordinary attribution target.
local function picker(model: any, pick: any): any
	local topics: { any } = {}
	for _, topic in model.topics or {} do
		local protected = topic.bot_profile ~= nil and topic.bot_profile ~= ""
		if not topic.hidden and not protected then table.insert(topics, topic) end
	end
	table.sort(topics, function(a: any, b: any): boolean
		return (a.updated_at or "") > (b.updated_at or "")
	end)
	local page = model.review_page_targets or 0
	local shown = math.min(#topics, TARGET_PAGE * (page + 1))
	local buttons: { any } = {}
	for i = 1, shown do
		local topic = topics[i]
		table.insert(buttons, ui.button(topic_label(topic), {
			key = topic.id, size = "sm", variant = "quiet",
			actions = { click = "review-correct=" .. topic.id },
		}))
	end
	if #topics > shown then
		table.insert(buttons, ui.button("更多议题（共 " .. tostring(#topics) .. "）", {
			key = "more-targets", size = "sm", variant = "quiet",
			actions = { click = "review-more=targets" },
		}))
	end
	local footer: { any } = {
		ui.button("取消", { key = "cancel", size = "sm", variant = "quiet", actions = { click = "review-cancel" } }),
		-- A new topic is the user's explicit attribution and needs no body: it is
		-- created with a real locator (id, chat, known time), never invented text.
		ui.button("新建议题", {
			key = "new", size = "sm", variant = "quiet",
			actions = { click = "review-correct=__new__" },
		}),
	}
	return ui.node("col", { key = "pick", role = "fl.review.pick", gap = "xs" }, {
		line({ t("选择要归入的议题", "strong") }, { role = "fl.review.pick.title" }),
		ui.node("row", { key = "targets", role = "fl.review.targets", gap = "xs", wrap = true }, buttons),
		ui.node("row", { key = "footer", role = "fl.review.pick.footer", gap = "xs", wrap = true }, footer),
	})
end

local function pick_matches(model: any, msg_id: string, from_state: string): boolean
	local pick = model.review_pick
	return pick ~= nil and pick.message_id == msg_id and pick.from_state == from_state
end

-- Home 「已忽略」 list. Empty returns nil so the home strip can stay terse.
function review.ignored(model: any, expanded: boolean?): any?
	local receipts: { any } = {}
	for id, raw in model.noise_receipts or {} do
		local receipt: any = raw
		if type(receipt) ~= "table" then
			local seen = model.seen_message_ids and model.seen_message_ids[id]
			receipt = { id = id, chat_id = if type(seen) == "table" then seen.chat_id else nil,
				time = if type(seen) == "table" then seen.time else nil, judged_at = 0 }
		end
		table.insert(receipts, receipt)
	end
	if #receipts == 0 then return nil end
	table.sort(receipts, function(a: any, b: any): boolean return (a.judged_at or 0) > (b.judged_at or 0) end)
	if expanded == false then
		return line({ t(tostring(#receipts) .. " 条已忽略消息，展开可复核归属并重读原文。", "muted") },
			{ role = "fl.review.summary" })
	end
	local rows: { any } = {
		line({ t("保留最近 7 天；正文最多 1,000 条 / 4 MiB。列表保留收据定位，正文过期时只能重读。", "muted") },
			{ key = "retention", role = "fl.review.note" }),
	}
	for i = 1, math.min(#receipts, PAGE * ((model.review_page_ignored or 0) + 1)) do
		local receipt = receipts[i]
		local id = tostring(receipt.id or "")
		local chat_id = tostring(receipt.chat_id or "")
		local short, full = time.format(tostring(receipt.time or ""))
		local meta: { string } = {}
		if chat_id ~= "" then table.insert(meta, tostring(receipt.chat_name or chat_id)) end
		if short ~= "" then table.insert(meta, short) end
		if receipt.sender_name and receipt.sender_name ~= "" then table.insert(meta, tostring(receipt.sender_name)) end
		local children: { any } = {
			line({ t(table.concat(meta, " · "), "muted") }, {
				key = "meta", role = "fl.review.meta",
				title = if full ~= "" then full else (if chat_id ~= "" then chat_id .. " · " .. id else id),
			}),
			body_row(model, chat_id, id, receipt.link),
		}
		local status = status_line(model, id)
		if status then table.insert(children, status) end
		if pick_matches(model, id, "noise") then table.insert(children, picker(model, model.review_pick)) end
		table.insert(rows, ui.node("col", { key = id, role = "fl.review.item", gap = "xs" }, children))
	end
	if #receipts > PAGE * ((model.review_page_ignored or 0) + 1) then
		table.insert(rows, ui.button("显示更多（共 " .. tostring(#receipts) .. " 条）", {
			key = "more-ignored", size = "sm", variant = "quiet",
			actions = { click = "review-more=ignored" },
		}))
	end
	return ui.node("col", { key = "ignored", role = "fl.review.ignored", gap = "sm" }, rows)
end

-- Global 「未判定」 quarantine list.
function review.quarantine(model: any, expanded: boolean?): any?
	local entries: { any } = {}
	for id, entry in model.quarantined or {} do
		table.insert(entries, { id = id, entry = entry })
	end
	if #entries == 0 then return nil end
	table.sort(entries, function(a: any, b: any): boolean
		return (a.entry.failed_at or 0) > (b.entry.failed_at or 0)
	end)
	if expanded == false then
		return line({ t(tostring(#entries) .. " 条未判定消息，展开可查看失败原因并手动重试。", "muted") },
			{ role = "fl.review.summary" })
	end
	local rows: { any } = {}
	for i = 1, math.min(#entries, PAGE * ((model.review_page_undecided or 0) + 1)) do
		local item = entries[i]
		local unit = item.entry.unit or {}
		local messages = unit.messages or {}
		local first = messages[1]
		local when = item.entry.failed_at
		local at = if type(when) == "number" then os.date("%m-%d %H:%M", when) else ""
		local meta: { string } = {}
		if unit.chat_name and unit.chat_name ~= "" then table.insert(meta, tostring(unit.chat_name)) end
		if at ~= "" then table.insert(meta, at) end
		local children: { any } = {
			line({ t(table.concat(meta, " · "), "muted") }, { key = "meta", role = "fl.review.meta" }),
			line({ preview_of(first) }, { key = "body", role = "fl.review.body" }),
			line({ t("失败 " .. tostring(item.entry.failures or 0) .. " 次：" .. tostring(item.entry.reason or ""), "muted") },
				{ key = "reason", role = "fl.review.reason" }),
			ui.node("row", { key = "actions", role = "fl.review.actions", gap = "xs", wrap = true }, {
				ui.button("手动重试", {
					key = "retry", role = "fl.review.retry", size = "sm", variant = "quiet",
					actions = { click = "retry-quarantined=" .. item.id },
				}),
			}),
		}
		local topic_id = item.entry.topic_id
		if type(topic_id) == "string" and topic_id ~= "" then
			local title = target_title(model, topic_id)
			if title then
				table.insert(children, line({ t("相关议题：" .. title, "muted") }, { role = "fl.review.meta" }))
			end
		end
		table.insert(rows, ui.node("col", { key = item.id, role = "fl.review.item", gap = "xs" }, children))
	end
	if #entries > PAGE * ((model.review_page_undecided or 0) + 1) then
		table.insert(rows, ui.button("显示更多（共 " .. tostring(#entries) .. " 条）", {
			key = "more-undecided", size = "sm", variant = "quiet",
			actions = { click = "review-more=undecided" },
		}))
	end
	return ui.node("col", { key = "undecided", role = "fl.review.quarantine", gap = "sm" }, rows)
end

-- Topic 「已检查、无变化」. Only durable `checked` markers written when a route
-- explicitly answered `unchanged`; a legacy or citation-less topic has none.
function review.unchanged(model: any, topic: any, expanded: boolean?): any?
	if type(topic) ~= "table" or type(topic.checked) ~= "table" or #topic.checked == 0 then return nil end
	local list = table.clone(topic.checked)
	table.sort(list, function(a: any, b: any): boolean
		if (a.time or "") ~= (b.time or "") then return (a.time or "") > (b.time or "") end
		return (a.judged_at or 0) > (b.judged_at or 0)
	end)
	if expanded == false then
		return line({ t(tostring(#list) .. " 条已检查未变化的消息，展开可复核归属。", "muted") }, { role = "fl.review.summary" })
	end
	local rows: { any } = {}
	for i = 1, math.min(#list, PAGE * ((model.review_page_unchanged or 0) + 1)) do
		local entry = list[i]
		local chat_id = tostring(entry.chat_id or "")
		local msg_id = tostring(entry.id or "")
		local short, full = time.format(tostring(entry.time or ""))
		local meta: { string } = {}
		if chat_id ~= "" then table.insert(meta, tostring(entry.chat_name or chat_id)) end
		if short ~= "" then table.insert(meta, short) end
		local children: { any } = {
			line({ t(table.concat(meta, " · "), "muted") }, {
				key = "meta", role = "fl.review.meta",
				title = if full ~= "" then full else (if chat_id ~= "" then chat_id .. " · " .. msg_id else msg_id),
			}),
			body_row(model, chat_id, msg_id, entry.link),
		}
		local status = status_line(model, msg_id)
		if status then table.insert(children, status) end
		if pick_matches(model, msg_id, "unchanged") then table.insert(children, picker(model, model.review_pick)) end
		table.insert(rows, ui.node("col", { key = msg_id, role = "fl.review.item", gap = "xs" }, children))
	end
	if #list > PAGE * ((model.review_page_unchanged or 0) + 1) then
		table.insert(rows, ui.button("显示更多（共 " .. tostring(#list) .. " 条）", {
			key = "more-unchanged", size = "sm", variant = "quiet",
			actions = { click = "review-more=unchanged" },
		}))
	end
	return ui.node("col", { key = "unchanged", role = "fl.review.unchanged", gap = "sm" }, rows)
end

function review.counts(model: any): { ignored: number, undecided: number }
	local ignored, undecided = 0, 0
	for _ in model.noise_receipts or {} do ignored += 1 end
	for _ in model.quarantined or {} do undecided += 1 end
	return { ignored = ignored, undecided = undecided }
end

-- The whole 首页「复核」 strip: the entry row plus, when open, both lists. Returns
-- nil when there is nothing to review so the home surface stays terse.
function review.home(model: any): any?
	local counts = review.counts(model)
	if counts.ignored == 0 and counts.undecided == 0 then return nil end
	local open = model.review_open == true
	local badges: { any } = { t("复核", "strong") }
	if counts.ignored > 0 then table.insert(badges, t("  已忽略 " .. tostring(counts.ignored), "muted")) end
	if counts.undecided > 0 then table.insert(badges, t("  未判定 " .. tostring(counts.undecided), "muted")) end
	local children: { any } = {
		ui.node("row", { key = "bar", role = "fl.review.bar", justify = "between", gap = "sm", wrap = true }, {
			line(badges),
			ui.button(if open then "收起复核" else "展开复核", {
				key = "toggle", role = "fl.review.toggle", size = "sm", variant = "quiet", on = open,
				actions = { click = "reopen-review" },
			}),
		}),
	}
	if open then
		table.insert(children, line({ t("已忽略 · " .. tostring(counts.ignored), "strong") }, { role = "fl.review.section.title" }))
		local ignored = review.ignored(model, true)
		table.insert(children, if ignored then ignored
			else line({ t("没有被忽略的消息。", "muted") }, { role = "fl.review.empty" }))
		table.insert(children, line({ t("未判定 · " .. tostring(counts.undecided), "strong") }, { role = "fl.review.section.title" }))
		local undecided = review.quarantine(model, true)
		table.insert(children, if undecided then undecided
			else line({ t("没有未判定单元。", "muted") }, { role = "fl.review.empty" }))
	end
	return ui.node("col", { key = "review", role = "fl.review.home", gap = "sm" }, children)
end

return review
