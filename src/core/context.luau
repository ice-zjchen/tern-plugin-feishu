--!strict
-- A context plan describes missing data, not semantic/topic similarity. Native
-- judge probabilities are evidence, not calibrated accuracy or an authorization.
local context = {}
local markup = require("../shared/markup")
export type Plan = "none" | "message" | "conversation" | "unknown"
export type Need = "required" | "not_required" | "unknown"
export type Choice = { choice: Need, probabilities: { [string]: number }? }
export type Answer = { plan: Plan, materials: Choice, discussion: Choice }

function context.use_vision(evidence: { any }): boolean
	for _, entry in evidence do
		if entry.selected == true then return true end
	end
	return false
end

local function resolved(materials: Choice, discussion: Choice): Answer
	local plan: Plan = if materials.choice == "unknown" or discussion.choice == "unknown" then "unknown"
		elseif discussion.choice == "required" then "conversation"
		elseif materials.choice == "required" then "message" else "none"
	return { plan = plan, materials = materials, discussion = discussion }
end

local function parse_choice(value: any, name: string): (Choice?, string?)
	if type(value) ~= "table" or value.type ~= "choice"
		or (value.choice ~= "required" and value.choice ~= "not_required" and value.choice ~= "unknown") then
		return nil, "判断工具返回了无效的 " .. name .. " 需求"
	end
	if type(value.probabilities) ~= "table" then return nil, name .. " 判断没有返回选择概率" end
	local total = 0
	for _, key in { "required", "not_required", "unknown" } do
		local p = value.probabilities[key]
		if type(p) ~= "number" or p ~= p or p < 0 or p > 1 then return nil, name .. " 选择概率无效" end
		total += p
	end
	if math.abs(total - 1) > 0.02 then return nil, name .. " 选择概率之和无效" end
	return { choice = value.choice, probabilities = table.clone(value.probabilities) }, nil
end

function context.parse(value: any): (Answer?, string?)
	if type(value) ~= "table" then return nil, "判断工具没有返回材料和讨论需求" end
	local materials, material_error = parse_choice(value.materials, "materials")
	if not materials then return nil, material_error end
	local discussion, discussion_error = parse_choice(value.discussion, "discussion")
	if not discussion then return nil, discussion_error end
	return resolved(materials, discussion), nil
end

-- Vision returns explicit requirements, not native judge distributions. Do not
-- invent confidence/probability values for a model's textual assessment.
function context.from_vision(value: any): (Answer?, string?)
	if type(value) ~= "table" then return nil, "视觉判断未返回材料与讨论需求" end
	for _, key in { "materials", "discussion" } do
		if value[key] ~= "required" and value[key] ~= "not_required" and value[key] ~= "unknown" then
			return nil, "视觉判断返回了无效的 " .. key .. " 需求"
		end
	end
	return resolved({ choice = value.materials }, { choice = value.discussion }), nil
end

-- A locator scopes retrieval; it never proves the located contents are known.
function context.has_locator(task: string, message_id: string): boolean
	if message_id == "" then return false end
	local offset = 1
	while true do
		local first, last = string.find(task, message_id, offset, true)
		if not first or not last then return false end
		local before = if first > 1 then string.sub(task, first - 1, first - 1) else ""
		local after = string.sub(task, last + 1, last + 1)
		if not string.find(before, "[%w_-]") and not string.find(after, "[%w_-]") then return true end
		offset = last + 1
	end
end

function context.blocker(answer: Answer, evidence_array: { any }): string?
	if answer.plan == "unknown" then
		return "仍无法确定任务的材料或讨论需求；请明确缺少的内容，不会自动扩大聊天检索。"
	end
	if answer.materials.choice == "required" then
		for _, evidence in evidence_array do
			if evidence.selected ~= false and evidence.status ~= "inspected" then
				return "任务需要材料，但相关图片未能读取并核实；请提供可读图片或其内容后重试。"
			end
		end
	end
	return nil
end

-- Topic evidence: deterministic per-chat slices built from Topic.buckets. These
-- carry only what the model may read; they never advance a bucket watermark.
export type EvidenceMessage = {
	message_id: string, chat_id: string, sender: string, sender_id: string,
	time: string, content: string, mine: boolean, mention: boolean, deleted: boolean,
}
export type EvidenceBucket = { chat_id: string, chat_name: string, chat_type: string, messages: { EvidenceMessage } }
export type EvidenceOptions = {
	-- Per chat, send only messages after this watermark.
	after: { [string]: string }?,
	-- Restrict to these chats (per-target drafting).
	chat_ids: { [string]: boolean }?,
}

-- Buckets in a stable order so prompts and tests do not depend on table hashing.
function context.buckets(topic: any): { any }
	local list = {}
	if type(topic) ~= "table" or type(topic.buckets) ~= "table" then return list end
	for _, bucket in topic.buckets do
		if type(bucket) == "table" and type(bucket.chat_id) == "string" then
			table.insert(list, bucket)
		end
	end
	table.sort(list, function(a: any, b: any): boolean return a.chat_id < b.chat_id end)
	return list
end

local function triggered(bucket: any, id: string): boolean
	for _, trigger in bucket.trigger_ids or {} do
		if trigger == id then return true end
	end
	return false
end

-- A chat's newest message id, or nil when it holds none.
function context.latest_id(bucket: any): string?
	local messages = if type(bucket) == "table" and type(bucket.messages) == "table" then bucket.messages else {}
	for index = #messages, 1, -1 do
		local message = messages[index]
		if type(message) == "table" and type(message.id) == "string" then return message.id end
	end
	return nil
end

-- Evidence plus the newest message id actually sent per chat. A fresh session
-- sends every cached message in scope (silent-period absorption included); a
-- continuation sends only what came after each verified watermark.
function context.evidence(topic: any, opts: EvidenceOptions?): ({ EvidenceBucket }, { [string]: string })
	local out: { EvidenceBucket }, watermarks: { [string]: string } = {}, {}
	local options: EvidenceOptions = opts or {}
	for _, bucket in context.buckets(topic) do
		if not options.chat_ids or options.chat_ids[bucket.chat_id] == true then
			local messages = if type(bucket.messages) == "table" then bucket.messages else {}
			local from = 1
			local watermark = if options.after then options.after[bucket.chat_id] else nil
			if watermark then
				local found: number? = nil
				for index, message in messages do
					if type(message) == "table" and message.id == watermark then found = index end
				end
				-- A watermark that is no longer cached cannot identify a suffix;
				-- resend the chat instead of silently dropping messages.
				from = if found then (found :: number) + 1 else 1
			end
			local kept: { EvidenceMessage } = {}
			for index = from, #messages do
				local message = messages[index]
				if type(message) == "table" and type(message.id) == "string" then
					-- Prefer the message's own provenance; trigger ids are the fallback
					-- for older cached slices that predate the mention field.
					local mention = if type(message.mention) == "boolean" then message.mention
						else triggered(bucket, message.id)
					table.insert(kept, {
						message_id = message.id,
						chat_id = bucket.chat_id,
						sender = tostring(message.sender or ""),
						sender_id = tostring(message.sender_id or ""),
						time = tostring(message.time or ""),
						content = markup.clean(tostring(message.content or "")),
						mine = message.mine == true,
						mention = mention,
						deleted = message.deleted == true,
					})
				end
			end
			if #kept > 0 then
				table.insert(out, {
					chat_id = bucket.chat_id,
					chat_name = tostring(bucket.chat_name or bucket.chat_id),
					chat_type = tostring(bucket.chat_type or "group"),
					messages = kept,
				})
				watermarks[bucket.chat_id] = kept[#kept].message_id
			end
		end
	end
	return out, watermarks
end

-- What one per-target draft may read: the target chat plus only the chats the
-- user explicitly selected, and nothing else from the topic. Deterministic order
-- (target first, then the stored selection) so a request snapshot is stable.
export type DraftScope = {
	chat_ids: { string },
	cited_chat_ids: { string },
	evidence: { EvidenceBucket },
}

function context.draft_scope(topic: any, target: any): DraftScope
	local chat_id = tostring((type(target) == "table" and target.chat_id) or "")
	local allowed: { [string]: boolean } = {}
	local chat_ids: { string } = {}
	local function allow(id: string)
		if id ~= "" and not allowed[id] then
			allowed[id] = true
			table.insert(chat_ids, id)
		end
	end
	allow(chat_id)
	local cited: { string } = {}
	if type(target) == "table" and type(target.cited_chat_ids) == "table" then
		for _, other in target.cited_chat_ids do
			if type(other) == "string" then
				table.insert(cited, other)
				-- A selected chat that is no longer part of the topic cannot
				-- widen the draft's scope.
				if other ~= chat_id and topic.buckets and topic.buckets[other] then
					allow(other)
				end
			end
		end
	end
	local evidence = context.evidence(topic, { chat_ids = allowed })
	return { chat_ids = chat_ids, cited_chat_ids = cited, evidence = evidence }
end

-- A session can continue only when every chat that holds messages has a
-- watermark still present in that chat's cached slice. Otherwise the caller
-- must build a fresh session from all evidence.
function context.continuation(topic: any): { [string]: string }?
	local after: { [string]: string } = {}
	for _, bucket in context.buckets(topic) do
		local messages = if type(bucket.messages) == "table" then bucket.messages else {}
		if #messages > 0 then
			local watermark = bucket.watermark
			if type(watermark) ~= "string" or watermark == "" then return nil end
			local found = false
			for _, message in messages do
				if type(message) == "table" and message.id == watermark then found = true end
			end
			if not found then return nil end
			after[bucket.chat_id] = watermark
		end
	end
	return after
end

return context
