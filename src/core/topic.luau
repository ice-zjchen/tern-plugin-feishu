--!strict
-- Topics are semantic issues gathered across chats. This module owns their pure
-- operations: creation, per-chat evidence buckets, multi-target reply states,
-- lifecycle (mute/settle), manual split/merge and rule gating. Deterministic
-- clustering and Topicizer batch validation live in core/chunker and core/cluster.
local types = require("./types")
local status = require("./status")
local time = require("../shared/time")
local markup = require("../shared/markup")

type Model = types.Model
type Topic = types.Topic
type ChatBucket = types.ChatBucket
type ReplyTarget = types.ReplyTarget
type ThreadMessage = types.ThreadMessage

local topic = {}

local topic_message_ids: (Topic) -> { string }
local starred_sender: (types.Config, string) -> boolean

-- A chat that is still moving gets a moment to finish before AI reads it.
topic.SETTLE_SECONDS = 90
-- Shown as why a topic is asked for by you; also marks it as a bot command.
local BOT_VIA = "@机器人"
topic.BOT_VIA = BOT_VIA

local function iso(now: number): string
	return os.date("%Y-%m-%d %H:%M", now) :: string
end

-- Generated permanent ids must round-trip through shared/bridge.id_of.
function topic.linkable_id(id: any): boolean
	return type(id) == "string" and id ~= "" and string.match(id, "^[%w_%-]+$") ~= nil
end

function topic.new_id(model: Model, now: number): string
	model.topic_seq += 1
	return "t" .. tostring(now) .. "-" .. tostring(model.topic_seq)
end

-- The old protocol's identity for task-request/workbench-events is the topic id.
function topic.protocol_id(t: Topic): string
	return t.id
end

function topic.log(model: Model, who: string, text: string)
	table.insert(model.log, 1, { t = os.date("%H:%M", model.cfg.now) :: string, who = who, text = text })
	while #model.log > 100 do
		table.remove(model.log)
	end
end

function topic.find(model: Model, id: string?): Topic?
	if not id then
		return nil
	end
	for _, t in model.topics do
		if t.id == id then
			return t
		end
	end
	return nil
end

-- A bot-authenticated topic is a protected instruction slot. Ordinary messages
-- never attach to it automatically and clustering never recalls it.
function topic.protected(t: Topic): boolean
	return t.bot_profile ~= nil or t.instruction ~= nil
end

function topic.manual(t: Topic, cfg: types.Config): boolean
	for chat_id in t.buckets do
		local rule = cfg.rules[chat_id]
		if rule and rule.mode == "manual" then
			return true
		end
	end
	return false
end

function topic.bucket(t: Topic, chat_id: string): ChatBucket?
	return t.buckets[chat_id]
end

-- Deterministic order for prompts and tests: by chat id.
function topic.bucket_list(t: Topic): { ChatBucket }
	local list = {}
	for _, bucket in t.buckets do
		table.insert(list, bucket)
	end
	table.sort(list, function(a: ChatBucket, b: ChatBucket): boolean
		return a.chat_id < b.chat_id
	end)
	return list
end

local function message_before(a: ThreadMessage, b: ThreadMessage): boolean
	if a.time ~= b.time then
		return a.time < b.time
	end
	return a.id < b.id
end

-- Raw evidence as the workbench shows it: oldest first, optionally one chat.
function topic.messages(t: Topic, chat_id: string?): { ThreadMessage }
	local out = {}
	for _, bucket in topic.bucket_list(t) do
		if chat_id == nil or bucket.chat_id == chat_id then
			for _, message in bucket.messages do
				table.insert(out, message)
			end
		end
	end
	table.sort(out, message_before)
	return out
end

local function clean_message(message: ThreadMessage): any
	return {
		id = message.id, chat_id = message.chat_id, sender = message.sender, sender_id = message.sender_id,
		time = message.time, content = markup.clean(message.content), mention = message.mention == true,
		mine = message.mine, deleted = message.deleted,
	}
end

-- Evidence grouped per chat for the analysis prompt. With `chat_id`, only that
-- chat's bucket: the isolation boundary for an outward draft.
function topic.agent_context(t: Topic, chat_id: string?): { any }
	local out = {}
	for _, bucket in topic.bucket_list(t) do
		if chat_id == nil or bucket.chat_id == chat_id then
			local messages = {}
			for _, message in bucket.messages do
				table.insert(messages, clean_message(message))
			end
			table.insert(out, {
				chat_id = bucket.chat_id, chat_name = bucket.chat_name, chat_type = bucket.chat_type,
				watermark = bucket.watermark, messages = messages,
			})
		end
	end
	return out
end

-- The flat form old consumers used; images become marks.
function topic.agent_thread(t: Topic, chat_id: string?): { any }
	local out = {}
	for _, message in topic.messages(t, chat_id) do
		table.insert(out, clean_message(message))
	end
	return out
end

-- Accepted changes are append-only: one entry per material, evidence-backed
-- change. `at` is the cited message's own time, never the model/process clock.
-- The summary bound counts characters, not UTF-8 bytes, so Chinese text is not
-- cut at an arbitrary byte offset.
topic.MAX_PROGRESS = 30
topic.MAX_PROGRESS_SUMMARY = 120
topic.MAX_PROGRESS_EVIDENCE = 6

type ProgressEntry = types.ProgressEntry
type ProgressEvidence = types.ProgressEvidence

local function trim(value: string): string
	return (string.gsub(value, "^%s*(.-)%s*$", "%1"))
end

-- True only when source time `a` is strictly later than `b`. Unparseable values
-- compare as text; equal instants are not ordered here (callers keep append order).
local function source_after(a: string, b: string): boolean
	local ea, eb = time.parse(a), time.parse(b)
	if ea and eb then return ea > eb end
	if ea then return true end
	if eb then return false end
	return a > b
end

-- What this topic can actually cite: chat id -> message id presence, plus the
-- source time when the message body is still loaded. `message_ids` counts even
-- when older content was pruned; deleted messages are never citable.
local function evidence_index(t: Topic): ({ [string]: { [string]: boolean } }, { [string]: { [string]: string } })
	local present: { [string]: { [string]: boolean } } = {}
	local times: { [string]: { [string]: string } } = {}
	for _, bucket in t.buckets do
		local ids = present[bucket.chat_id] or {}
		local known = times[bucket.chat_id] or {}
		present[bucket.chat_id], times[bucket.chat_id] = ids, known
		for _, id in bucket.message_ids do ids[id] = true end
		for _, message in bucket.messages do
			if message.deleted == true then
				ids[message.id] = nil
			else
				ids[message.id] = true
				if message.time ~= "" then known[message.id] = message.time end
			end
		end
	end
	return present, times
end

local function entry_key(entry: ProgressEntry): string
	local parts = {}
	for _, pair in entry.evidence do
		table.insert(parts, pair.chat_id .. "\0" .. pair.message_id)
	end
	table.sort(parts)
	return table.concat(parts, "\1") .. "\0" .. entry.summary
end

-- Chronological order (stable for equal source times) with the last entry as the
-- current understanding.
local function sort_progress(list: { ProgressEntry }): { ProgressEntry }
	local decorated = {}
	for index, entry in list do
		decorated[index] = { entry = entry, seq = index }
	end
	table.sort(decorated, function(a: any, b: any): boolean
		if a.entry.at ~= b.entry.at then
			return source_after(b.entry.at, a.entry.at)
		end
		return a.seq < b.seq
	end)
	local out = {}
	for index, item in decorated do out[index] = item.entry end
	return out
end

local function trim_progress(list: { ProgressEntry })
	while #list > topic.MAX_PROGRESS do table.remove(list, 1) end
end

-- One entry, requiring every cited message to still live in this topic. A
-- partially surviving set may no longer support the claim, so the whole entry is
-- dropped rather than narrowed. Re-derives `at` from the cited messages when
-- their bodies are loaded and otherwise keeps the stored source time.
local function normalize_entry(
	raw: any,
	present: { [string]: { [string]: boolean } },
	times: { [string]: { [string]: string } },
	keep_seq: boolean?
): ProgressEntry?
	if type(raw) ~= "table" then return nil end
	local summary = if type(raw.summary) == "string" then trim(raw.summary) else ""
	local summary_chars = utf8.len(summary)
	if summary == "" or (summary_chars or #summary) > topic.MAX_PROGRESS_SUMMARY then return nil end
	if type(raw.evidence) ~= "table" or #raw.evidence == 0 or #raw.evidence > topic.MAX_PROGRESS_EVIDENCE then
		return nil
	end
	local kept: { ProgressEvidence } = {}
	local seen: { [string]: boolean } = {}
	local newest: string? = nil
	for _, pair in raw.evidence do
		if type(pair) ~= "table" or type(pair.chat_id) ~= "string" or type(pair.message_id) ~= "string" then
			return nil
		end
		local chat_id, message_id = pair.chat_id, pair.message_id
		if present[chat_id] == nil or not present[chat_id][message_id] then
			return nil
		end
		local key = chat_id .. "\0" .. message_id
		if not seen[key] then
			seen[key] = true
			table.insert(kept, { chat_id = chat_id, message_id = message_id })
			local at = times[chat_id] and times[chat_id][message_id]
			if at and at ~= "" and (newest == nil or source_after(at, newest)) then newest = at end
		end
	end
	table.sort(kept, function(a: ProgressEvidence, b: ProgressEvidence): boolean
		if a.chat_id ~= b.chat_id then return a.chat_id < b.chat_id end
		return a.message_id < b.message_id
	end)
	local at = newest
	if at == nil then
		at = if type(raw.at) == "string" and trim(raw.at) ~= "" then trim(raw.at) else nil
	end
	if at == nil then return nil end
	-- Only internal copies (load, split, merge) keep an identity. Model-authored
	-- entries never choose their own acceptance sequence.
	local seq: number? = nil
	if keep_seq == true then
		local raw_seq = raw.seq
		if type(raw_seq) == "number" and raw_seq >= 0 and raw_seq % 1 == 0 then seq = raw_seq end
	end
	return { summary = summary, at = at, evidence = kept, seq = seq }
end

local function store_progress(t: Topic, list: { ProgressEntry })
	local seen: { [string]: boolean } = {}
	local kept = {}
	for _, entry in list do
		local key = entry_key(entry)
		if not seen[key] then
			seen[key] = true
			table.insert(kept, entry)
		end
	end
	kept = sort_progress(kept)
	-- Acceptance identity is assigned once and never reused. Assign before the
	-- cap trims, so a burst beyond the trail still advances the high-water mark
	-- and a reader checkpoint stays comparable.
	local high = 0
	if t.progress_seq ~= nil and t.progress_seq > 0 then high = t.progress_seq :: number end
	for _, entry in kept do
		local seq = entry.seq
		if type(seq) == "number" and seq >= 0 and seq % 1 == 0 then
			if seq > high then high = seq end
		else
			high += 1
			entry.seq = high
		end
	end
	trim_progress(kept)
	t.progress_seq = high
	t.progress = if #kept > 0 then kept else nil
end

-- Rebuilds a topic's trail from its own evidence: drops entries whose messages
-- left this topic, de-duplicates replays, and restores chronological order.
-- Used after split/merge and when loading storage; it never adds a claim.
function topic.normalize_progress(t: Topic): number
	local stored = t.progress
	if not stored or #stored == 0 then
		t.progress = nil
		return 0
	end
	local present, times = evidence_index(t)
	local kept = {}
	for _, raw in stored do
		local entry = normalize_entry(raw, present, times, true)
		if entry then table.insert(kept, entry) end
	end
	store_progress(t, kept)
	return if t.progress then #t.progress else 0
end

-- The newest accepted change's durable identity, 0 when there is no trail.
function topic.latest_progress_seq(t: Topic): number
	local list = t.progress
	if not list then return 0 end
	local high = 0
	for _, entry in list do
		local seq = entry.seq
		if type(seq) == "number" and seq > high then high = seq end
	end
	return high
end

-- The reader has seen everything the topic currently says. This moves only the
-- checkpoint: read state is never work state, revision or disposition.
function topic.mark_read(t: Topic)
	t.read_progress = topic.latest_progress_seq(t)
end

-- The current understanding: the newest accepted change, if any.
function topic.current_progress(t: Topic): ProgressEntry?
	local list = t.progress
	if list and #list > 0 then return list[#list] end
	return nil
end

-- Atomically append validated changes. Existing entries never change: a replay
-- is ignored, a change whose source time is older than the last accepted one
-- cannot rewrite the current understanding, and a repeated current state is not
-- a change even when another source reports it with different evidence. A real
-- reversal (A then B then A) still appends. Returns how many entries appended.
function topic.commit_progress(t: Topic, entries: { any }?): number
	if type(entries) ~= "table" or #entries == 0 then return 0 end
	local present, times = evidence_index(t)
	local existing: { ProgressEntry } = t.progress or {}
	local keys: { [string]: boolean } = {}
	for _, entry in existing do keys[entry_key(entry)] = true end
	-- The last accepted source time, or "" when the trail is empty (entry times
	-- are validated nonempty, so "" is a safe sentinel).
	local last = ""
	if #existing > 0 then last = existing[#existing].at end
	local candidates = {}
	for _, raw in entries do
		local entry = normalize_entry(raw, present, times)
		if entry then
			local key = entry_key(entry)
			local advances = last == "" or not source_after(last, entry.at)
			if not keys[key] and advances then
				keys[key] = true
				table.insert(candidates, entry)
			end
		end
	end
	if #candidates == 0 then return 0 end
	candidates = sort_progress(candidates)
	-- The model decides materiality by its summary. Identical consecutive
	-- summaries are the same state, not a new change; any different summary in
	-- between makes a repeat a real reversal.
	local fresh = {}
	local current = if #existing > 0 then existing[#existing].summary else nil
	for _, entry in candidates do
		if current == nil or entry.summary ~= current then
			current = entry.summary
			table.insert(fresh, entry)
		end
	end
	if #fresh == 0 then return 0 end
	local combined = {}
	for _, entry in existing do table.insert(combined, entry) end
	for _, entry in fresh do table.insert(combined, entry) end
	store_progress(t, combined)
	-- Only an accepted latest change wakes a collapsed topic. A replay, an
	-- out-of-order entry, a repeated state or a deleted-evidence claim never
	-- reaches this point.
	if t.shelved == "until_progress" then t.shelved = nil end
	return #fresh
end

function topic.find_target(t: Topic, chat_id: string, reply_to_id: string): ReplyTarget?
	for _, target in t.reply_targets do
		if target.chat_id == chat_id and target.reply_to_id == reply_to_id then
			return target
		end
	end
	return nil
end

topic.match_target = topic.find_target

local function unique_target_id(t: Topic, seed: string): string
	local used: { [string]: boolean } = {}
	for _, target in t.reply_targets do used[target.target_id] = true end
	if not used[seed] then return seed end
	local index = 2
	while used[seed .. "-" .. tostring(index)] do index += 1 end
	return seed .. "-" .. tostring(index)
end

local function exact_link(bucket: ChatBucket, reply_to_id: string): string?
	for _, message in bucket.messages do
		if message.id == reply_to_id then
			return message.link
		end
	end
	-- `latest_link` belongs to the bucket's newest message only. Reuse it only
	-- when the target is exactly that message, never for a different target.
	if bucket.message_ids[#bucket.message_ids] == reply_to_id then
		return bucket.latest_link
	end
	return nil
end

export type TargetSeed = {
	chat_id: string, chat_name: string?, reply_to_id: string,
	link: string?, based_on_revision: number?,
}

-- Match by (chat_id, reply_to_id); keep the existing target id and never clear
-- a manual edit or a processed status.
function topic.ensure_target(t: Topic, seed: TargetSeed): ReplyTarget
	local existing = topic.find_target(t, seed.chat_id, seed.reply_to_id)
	if existing then
		if seed.chat_name and seed.chat_name ~= "" then existing.chat_name = seed.chat_name end
		if existing.link == nil then existing.link = seed.link end
		return existing
	end
	local bucket = t.buckets[seed.chat_id]
	local link = seed.link
	if bucket then
		link = exact_link(bucket, seed.reply_to_id) or link
	end
	local target: ReplyTarget = {
		target_id = unique_target_id(t, "target-" .. tostring(#t.reply_targets + 1)),
		chat_id = seed.chat_id,
		chat_name = seed.chat_name or (if bucket then bucket.chat_name else seed.chat_id),
		reply_to_id = seed.reply_to_id,
		link = link,
		draft = "",
		edit = nil,
		cited_chat_ids = {},
		status = nil,
		handoff_at = nil,
		spoken = nil,
		based_on_revision = seed.based_on_revision,
	}
	table.insert(t.reply_targets, target)
	return target
end

topic.add_target = topic.ensure_target

-- A model may only replace a draft while the target is still open. Edit, status,
-- handoff_at and spoken are user state and are never touched here.
function topic.set_draft(t: Topic, target_id: string, draft: string, based_on_revision: number?): boolean
	if status.settled(t) then return false end
	for _, target in t.reply_targets do
		if target.target_id == target_id then
			if target.status == "replied" or target.status == "dismissed" then return false end
			target.draft = draft
			target.based_on_revision = based_on_revision
			return true
		end
	end
	return false
end

-- A stale callback or a manual correction invalidates the analysis lineage:
-- a new epoch, no session, no per-chat watermarks and no accepted draft basis.
function topic.bump_epoch(t: Topic)
	t.context_epoch += 1
	t.analysis.session = nil
	t.analysis.stopping = nil
	t.analysis.reanalyze = false
	for _, bucket in t.buckets do bucket.watermark = nil end
	for _, target in t.reply_targets do target.based_on_revision = nil end
end

topic.release_analysis = topic.bump_epoch

-- Automated settlement requires an existing judgment, no active task and at
-- least one reply target, all of which are replied or dismissed. Zero targets
-- and fresh, unanalyzed topics never settle themselves.
function topic.resolve_targets(t: Topic): string?
	if t.analysis.judgment == nil then return nil end
	if #t.reply_targets == 0 then return nil end
	if t.task and (t.task.phase == "starting" or t.task.phase == "working" or t.task.phase == "waiting") then
		return nil
	end
	for _, target in t.reply_targets do
		if target.status ~= "replied" and target.status ~= "dismissed" then
			return nil
		end
	end
	return "replied"
end

function topic.maybe_settle(t: Topic): boolean
	if t.disposition ~= nil then return false end
	if topic.resolve_targets(t) == "replied" then
		t.disposition = "replied"
		t.revision += 1
		return true
	end
	return false
end

-- Deduplicated model reply positioning for the requested targets.
function topic.target_hints(t: Topic): { types.ReplyTargetHint }
	local hints = {}
	local judgment = t.analysis.judgment
	if not judgment or not judgment.targets then return hints end
	local seen: { [string]: boolean } = {}
	for _, hint in judgment.targets do
		if hint.chat_id ~= "" and hint.reply_to_id ~= "" then
			local key = hint.chat_id .. "\0" .. hint.reply_to_id
			if not seen[key] then
				seen[key] = true
				table.insert(hints, hint)
			end
		end
	end
	return hints
end

export type MessageSeed = {
	chat_id: string, chat_name: string, chat_type: string,
	messages: { any }, mention: boolean?,
}

local function sender_type(value: any): "user" | "bot" | "unknown"
	if value == "bot" or value == "app" then return "bot" end
	if value == "user" then return "user" end
	return "unknown"
end

-- Normalize either a lark-cli message or an already-threaded message.
local function normalize(raw: any, chat_id: string?, chat_name: string?, chat_type: string?): ThreadMessage
	local from = if type(raw.sender) == "table" then raw.sender else nil
	local sender_name = if from then tostring(from.name or from.id or "未知发送者")
		elseif raw.sender_name ~= nil then tostring(raw.sender_name)
		elseif raw.sender ~= nil then tostring(raw.sender)
		else "未知发送者"
	local sender_id = if from then tostring(from.id or "") elseif raw.sender_id ~= nil then tostring(raw.sender_id) else ""
	local raw_sender_type = if from then from.sender_type elseif raw.sender_type ~= nil then raw.sender_type else nil
	local content = if raw.content ~= nil then tostring(raw.content) else "[无正文]"
	return {
		id = tostring(raw.id or raw.message_id or ""),
		sender = sender_name,
		sender_id = sender_id,
		sender_type = sender_type(raw_sender_type),
		time = tostring(raw.time or raw.create_time or ""),
		content = content,
		deleted = raw.deleted == true,
		mine = raw.mine == true,
		chat_id = tostring(raw.chat_id or chat_id or ""),
		mention = raw.mention == true,
		trigger = raw.trigger == true,
		at_all = raw.at_all == true or markup.mentions_all(content),
		starred = raw.starred == true,
		link = if type(raw.link) == "string" then raw.link
			elseif type(raw.message_app_link) == "string" then raw.message_app_link else nil,
		images = if type(raw.images) == "table" then table.clone(raw.images) else markup.images(content, 8),
		root_id = if raw.root_id ~= nil then tostring(raw.root_id) else nil,
		parent_id = if raw.parent_id ~= nil then tostring(raw.parent_id) else nil,
	}
end

local function new_bucket(chat_id: string, chat_name: string, chat_type: string): ChatBucket
	return {
		chat_id = chat_id, chat_name = chat_name, chat_type = chat_type,
		message_ids = {}, trigger_ids = {}, latest_time = "", latest_link = nil,
		unread_count = 0, watermark = nil, messages = {},
	}
end

local function add_unique(list: { string }, value: string)
	if value == "" then return end
	if not table.find(list, value) then table.insert(list, value) end
end

local function merge_signals(t: Topic, message: ThreadMessage, starred: boolean, bot: boolean)
	local s = t.signals
	local bucket = t.buckets[message.chat_id or ""]
	s.mentions_me = s.mentions_me or message.mention == true
	s.has_dm = s.has_dm or (bucket ~= nil and bucket.chat_type == "p2p")
	s.has_bot_cmd = s.has_bot_cmd or bot
	s.at_all = s.at_all or message.at_all == true
	if starred or message.starred then s.starred_count += 1 end
	add_unique(s.participants, message.sender)
	add_unique(s.participant_ids, message.sender_id or "")
	if s.mentions_me or s.has_dm or s.has_bot_cmd or s.starred_count > 0 then
		t.involvement = "direct"
	elseif t.involvement ~= "direct" then
		t.involvement = "ambient"
	end
end

export type AddOptions = { trigger: boolean?, silent: boolean?, unread: boolean?, starred: boolean?, bot: boolean?, now: number? }

-- Append one message to its bucket. Returns false when the id is already known.
-- Muted topics absorb evidence silently: no revision, unread or analysis queue.
function topic.add_message(t: Topic, raw: any, options: AddOptions?): boolean
	local opts: AddOptions = options or {}
	local message = normalize(raw, nil, nil, nil)
	if message.id == "" then return false end
	for _, existing in t.buckets do
		if table.find(existing.message_ids, message.id) then return false end
	end
	local chat_id = if message.chat_id and message.chat_id ~= "" then message.chat_id else "unknown:" .. message.id
	message.chat_id = chat_id
	local bucket = t.buckets[chat_id]
	if not bucket then
		local raw_name = if type(raw.chat_name) == "string" and raw.chat_name ~= "" then raw.chat_name :: string
			elseif type(raw.chat) == "string" and raw.chat ~= "" then raw.chat :: string
			else (if chat_id ~= "" then chat_id else "未知会话")
		local raw_type = if raw.chat_type == "p2p" then "p2p" else "group"
		bucket = new_bucket(chat_id, raw_name, raw_type)
		t.buckets[chat_id] = bucket
	end
	table.insert(bucket.messages, message)
	table.insert(bucket.message_ids, message.id)
	local trigger = opts.trigger == true or message.trigger == true or message.mention == true
		or bucket.chat_type == "p2p" or opts.starred == true or message.starred == true
	if trigger then add_unique(bucket.trigger_ids, message.id) end
	if message.time > bucket.latest_time then
		bucket.latest_time = message.time
		bucket.latest_link = message.link
	end
	t.updated_at = if message.time > t.updated_at then message.time else t.updated_at
	local silent = opts.silent == true or t.disposition == "muted"
	if not silent and (opts.unread == true or (not message.mine and not message.deleted)) then
		bucket.unread_count += 1
	end
	merge_signals(t, message, opts.starred == true, opts.bot == true)
	if silent then return true end
	t.revision += 1
	if t.disposition == "doing" then
		if t.task then t.task.new_messages += 1 end
		if t.analysis.phase == "running" then t.analysis.reanalyze = true end
		return true
	end
	if t.analysis.phase == "running" then
		t.analysis.reanalyze = true
	elseif not (t.analysis.judgment and t.analysis.judgment.manual) then
		t.analysis.phase, t.analysis.error = "queued", nil
		local at = time.parse(message.time)
		t.analysis.settle_at = if at then at + topic.SETTLE_SECONDS else nil
	end
	return true
end

-- Fill a previously locator-only message with its real body after a reread.
-- Identity, chat and time stay those of the locator when the new copy omits
-- them; nothing is invented and the bucket's latest boundary is refreshed.
function topic.fill_message(t: Topic, raw: any): boolean
	local message = normalize(raw, nil, nil, nil)
	if message.id == "" then return false end
	for chat_id, bucket in t.buckets do
		for i, existing in bucket.messages do
			if existing.id == message.id then
				if message.chat_id == "" then message.chat_id = chat_id end
				if message.time == "" then message.time = existing.time end
				if message.link == nil then message.link = existing.link end
				message.mine = message.mine or existing.mine
				bucket.messages[i] = message
				if message.time >= bucket.latest_time then
					bucket.latest_time, bucket.latest_link = message.time, message.link
				end
				merge_signals(t, message, message.starred == true, false)
				return true
			end
		end
	end
	return false
end

local function initial_analysis(): types.Analysis
	return { phase = "queued", gen = 0, backlog = false, force = false, reanalyze = false, run = nil }
end

local function derive_signals(t: Topic)
	t.signals = {
		mentions_me = false, has_dm = false, has_bot_cmd = t.bot_profile ~= nil, at_all = false,
		starred_count = 0, participants = {}, participant_ids = {}, entities = {},
	}
	for _, bucket in topic.bucket_list(t) do
		if bucket.chat_type == "p2p" then t.signals.has_dm = true end
		for _, message in bucket.messages do
			t.signals.mentions_me = t.signals.mentions_me or message.mention == true
			t.signals.at_all = t.signals.at_all or message.at_all == true
			if message.starred then t.signals.starred_count += 1 end
			add_unique(t.signals.participants, message.sender)
			add_unique(t.signals.participant_ids, message.sender_id or "")
		end
	end
	t.involvement = if t.signals.mentions_me or t.signals.has_dm or t.signals.has_bot_cmd
		or t.signals.starred_count > 0 then "direct" else "ambient"
end

-- A new topic from one source message. It is not inserted into the model.
function topic.make(message: any, now: number): Topic
	local p2p = message.chat_type == "p2p"
	local chat_id = tostring(message.chat_id or "")
	local head = normalize(message, chat_id, nil, if p2p then "p2p" else "group")
	local head_chat = head.chat_id or ""
	if head_chat == "" then head_chat = "unknown:" .. head.id; head.chat_id = head_chat end
	local chat_name = if p2p then head.sender else tostring(message.chat_name or message.chat_id or "未知会话")
	local bucket = new_bucket(head_chat, chat_name, if p2p then "p2p" else "group")
	table.insert(bucket.messages, head)
	table.insert(bucket.message_ids, head.id)
	if head.mention == true or p2p then table.insert(bucket.trigger_ids, head.id) end
	bucket.latest_time, bucket.latest_link = head.time, head.link
	bucket.unread_count = if head.mine or head.deleted then 0 else 1
	local clean = markup.clean(head.content)
	local title = if clean ~= "" then clean else head.id
	local t: Topic = {
		id = head.id, revision = 0, context_epoch = 0, title = title,
		created_at = if head.time ~= "" then head.time else iso(now),
		updated_at = if head.time ~= "" then head.time else iso(now),
		buckets = { [head_chat] = bucket },
		signals = {
			mentions_me = head.mention == true, has_dm = p2p, has_bot_cmd = false, at_all = head.at_all == true,
			starred_count = if head.starred == true then 1 else 0,
			participants = { head.sender },
			participant_ids = if head.sender_id ~= nil and head.sender_id ~= "" then { head.sender_id } else {},
			entities = {},
		},
		involvement = if head.mention == true or p2p or head.starred == true then "direct" else "ambient",
		related_topics = {}, resolution_hint = nil, reply_targets = {},
		progress_seq = 0, read_progress = 0,
		analysis = initial_analysis(), disposition = nil, task = nil,
		edits = {}, talk = {}, reopened = nil,
		bot_profile = nil, instruction = nil, auto_task = nil,
		hidden = false, no_agent = false,
	}
	return t
end

-- The protected `@机器人` topic. The command message is evidence; it never
-- becomes an outward reply target.
function topic.bot_make(message: any, command: any, instruction: string?, profile: string?, now: number): Topic
	local t = topic.make(message, now)
	t.bot_profile, t.instruction = profile, instruction
	t.auto_task = instruction ~= nil and instruction ~= ""
	t.signals.has_bot_cmd = true
	t.involvement = "direct"
	if type(command) == "table" and type(command.message_id) == "string" and command.message_id ~= message.message_id then
		local command_message = normalize(command, tostring(message.chat_id or ""), message.chat_name, message.chat_type)
		command_message.mine = true
		command_message.trigger = true
		topic.add_message(t, command_message, { trigger = true, bot = true, now = now })
	end
	return t
end

-- A creator for deterministic clustering and local routing. Inserts the topic.
export type Seed = {
	title: string?, summary: string?, entities: { string }?,
	category: types.TopicCategory?,
	involvement: string?, related_topics: { any }?,
	buckets: { MessageSeed }, signals: any?, created_at: string?, updated_at: string?,
}

function topic.new(model: Model, seed: Seed, now: number): Topic
	local timestamp = iso(now)
	local t: Topic = {
		id = topic.new_id(model, now), revision = 0, context_epoch = 0,
		title = if seed.title and seed.title ~= "" then seed.title
			elseif seed.summary and seed.summary ~= "" then seed.summary else "新话题",
		created_at = seed.created_at or timestamp, updated_at = seed.updated_at or timestamp,
		buckets = {}, signals = {
			mentions_me = false, has_dm = false, has_bot_cmd = false, at_all = false, starred_count = 0,
			participants = {}, participant_ids = {}, entities = if seed.entities then table.clone(seed.entities) else {},
		},
		involvement = "ambient", related_topics = {}, resolution_hint = nil, reply_targets = {},
		progress_seq = 0, read_progress = 0, category = seed.category,
		analysis = initial_analysis(), disposition = nil, task = nil,
		edits = {}, talk = {}, reopened = nil,
		bot_profile = nil, instruction = nil, auto_task = nil,
		hidden = false, no_agent = false,
	}
	for _, raw_bucket in seed.buckets or {} do
		local chat_id = tostring(raw_bucket.chat_id or "")
		local chat_type = if raw_bucket.chat_type == "p2p" then "p2p" else "group"
		local bucket = new_bucket(chat_id, tostring(raw_bucket.chat_name or chat_id), chat_type)
		local added: { [string]: boolean } = {}
		for _, raw in raw_bucket.messages or {} do
			local message = normalize(raw, chat_id, raw_bucket.chat_name, chat_type)
			if message.chat_id == "" then message.chat_id = chat_id end
			if message.id ~= "" and not added[message.id] then
				added[message.id] = true
				table.insert(bucket.messages, message)
			end
		end
		for _, message in bucket.messages do
			table.insert(bucket.message_ids, message.id)
			if message.mention or message.trigger then table.insert(bucket.trigger_ids, message.id) end
			if message.time > bucket.latest_time then
				bucket.latest_time, bucket.latest_link = message.time, message.link
			end
			if not message.mine and not message.deleted then bucket.unread_count += 1 end
		end
		if #bucket.message_ids > 0 then
			t.buckets[chat_id] = bucket
			for _, message in bucket.messages do
				local starred = message.starred or (message.sender_id ~= nil and message.sender_id ~= ""
					and starred_sender(model.cfg, message.sender_id))
				message.starred = starred
				merge_signals(t, message, starred, false)
			end
		end
	end
	for _, related in seed.related_topics or {} do
		table.insert(t.related_topics, {
			id = tostring(related.id or ""), title = tostring(related.title or ""),
			settled_at = tostring(related.settled_at or ""), reason = tostring(related.reason or "历史关联"),
		})
	end
	if seed.involvement == "direct" then t.involvement = "direct" elseif seed.involvement == "ambient" then t.involvement = "ambient" end
	table.insert(model.topics, t)
	return t
end

function topic.relate(t: Topic, other: Topic, reason: string?)
	if other.id == t.id then return end
	for _, related in t.related_topics do
		if related.id == other.id then return end
	end
	table.insert(t.related_topics, {
		id = other.id, title = other.title, settled_at = other.updated_at, reason = reason or "历史关联",
	})
end

function topic.settle_at(t: Topic): number?
	local latest = ""
	for _, bucket in t.buckets do
		if bucket.latest_time > latest then latest = bucket.latest_time end
	end
	local at = time.parse(latest)
	return if at then at + topic.SETTLE_SECONDS else nil
end

function topic.clear_mute(t: Topic)
	t.muted_until = nil
end

-- A muted topic is archived once its fixed retention window passes. Evidence
-- never changes muted_until; restarts read the persisted timestamp unchanged.
function topic.expire_muted(model: Model, now: number): number
	local count = 0
	for _, t in model.topics do
		if t.disposition == "muted" and t.muted_until ~= nil and t.muted_until <= now then
			t.disposition, t.muted_until, t.reopened = "archived", nil, nil
			for _, bucket in t.buckets do bucket.unread_count = 0 end
			t.revision += 1
			topic.log(model, "agent", "静默到期，已归档：" .. t.title)
			count += 1
		end
	end
	return count
end

local function parse_any_time(value: any): number?
	if type(value) ~= "string" or value == "" then return nil end
	return time.parse_iso(value) or time.parse(value)
end

function topic.is_dormant(t: Topic): boolean
	return t.dormant_at ~= nil or t.observation_stopped == true
end

-- Restores a dormant or observation-stopped topic back into the active recall
-- pool without modifying its ID, reading bookmarks, or synthesizing progress.
function topic.revive(t: Topic)
	t.dormant_at = nil
	t.observation_stopped = nil
end

local function whitelist_matches(raw_list: any, chat_id: string, chat_name: string?): boolean
	if type(raw_list) ~= "string" then return false end
	local normalized = string.gsub(raw_list, "，", ",")
	local lower_name = string.lower(chat_name or "")
	local lower_id = string.lower(chat_id)
	for token in string.gmatch(normalized, "[^,]+") do
		local trimmed = (string.gsub(token, "^%s*(.-)%s*$", "%1"))
		if trimmed ~= "" then
			local needle = string.lower(trimmed)
			if needle == lower_id or (lower_name ~= "" and string.find(lower_name, needle, 1, true) ~= nil) then
				return true
			end
		end
	end
	return false
end

-- Whether `chat_id` is currently within the active observation scope.
-- Exited/hidden/removed chats return false so they do not block dormancy.
function topic.monitored_chat(model: Model, chat_id: string, chat_name: string?): boolean
	local cov = model.source_coverage and model.source_coverage[chat_id]
	if cov and cov.stopped == true then return false end
	local rule = model.cfg.rules and model.cfg.rules[chat_id]
	if rule and rule.mode == "hide" then return false end
	local settings: { [string]: any } = model.cfg.settings or {}
	if type(settings.ignore_keywords) == "string" and settings.ignore_keywords ~= "" then
		local normalized = string.gsub(settings.ignore_keywords, "，", ",")
		local lower_name = string.lower(chat_name or "")
		for word in string.gmatch(normalized, "[^,%s]+") do
			if lower_name ~= "" and string.find(lower_name, string.lower(word), 1, true) ~= nil then
				return false
			end
		end
	end
	if settings.chat_scope == "whitelist" then
		return whitelist_matches(settings.chat_whitelist, chat_id, chat_name)
	end
	return true
end

local function chat_watermark_epoch(model: Model, chat_id: string): number?
	local cov = model.source_coverage and model.source_coverage[chat_id]
	local raw = (cov and cov.watermark) or (model.chat_watermarks and model.chat_watermarks[chat_id])
	return parse_any_time(raw)
end

local function has_pending_before(model: Model, chat_id: string, expiry: number): boolean
	for _, pending in model.pending_clusters or {} do
		if pending.chat_id == chat_id then
			for _, message in pending.messages or {} do
				local at = parse_any_time(message.time)
				if not at or at <= expiry then
					return true
				end
			end
		end
	end
	return false
end

-- Moves topics into the historical recall pool once continuous coverage on all
-- currently monitored sources passes `last_message_time + dormant_days` with no
-- pending messages inside that window. Topics whose sources have all exited
-- monitoring move out of the active pool immediately as `observation_stopped`.
-- Never implies business completion, never alters reading bookmarks or progress.
function topic.expire_dormant(model: Model, now: number): { dormant: number, stopped: number }
	local result = { dormant = 0, stopped = 0 }
	local raw_days = tonumber(model.cfg.settings and model.cfg.settings.dormant_days) or 7
	local days = if raw_days == 3 or raw_days == 7 or raw_days == 14 or raw_days == 30 then raw_days else 7
	local window_sec = days * 86400
	for _, t in model.topics do
		if topic.protected(t) or status.settled(t) or t.observation_stopped then
			continue
		end
		local monitored: { string } = {}
		local bucket_count = 0
		local last_epoch: number? = nil
		for chat_id, bucket in t.buckets do
			bucket_count += 1
			local at = parse_any_time(bucket.latest_time)
			if at and (last_epoch == nil or at > (last_epoch :: number)) then
				last_epoch = at
			end
			if topic.monitored_chat(model, chat_id, bucket.chat_name) then
				table.insert(monitored, chat_id)
			end
		end
		if bucket_count == 0 then continue end
		if #monitored == 0 then
			-- Every source left observation (whitelist/rule/keyword/coverage exit),
			-- even a topic that already went quiet: record the exit once without
			-- rewriting its dormancy timestamp, bookmarks or progress.
			t.observation_stopped = true
			if t.dormant_at == nil then t.dormant_at = iso(now) end
			result.stopped += 1
			continue
		end
		if t.dormant_at ~= nil then continue end
		local anchor = last_epoch or parse_any_time(t.updated_at)
		if not anchor then continue end
		local expiry = anchor + window_sec
		if now < expiry then continue end
		local covered = true
		for _, chat_id in monitored do
			local wm = chat_watermark_epoch(model, chat_id)
			if not wm or wm < expiry or has_pending_before(model, chat_id, expiry) then
				covered = false
				break
			end
		end
		if covered then
			t.dormant_at = iso(now)
			result.dormant += 1
		end
	end
	return result
end

starred_sender = function(cfg: types.Config, sender_id: string): boolean
	for _, star in cfg.stars do
		if star.id == sender_id then return true end
	end
	return false
end

-- Remove one message from its owning topic for a manual attribution move.
-- Ownership is either a stored body or a durable `checked` marker (a locator
-- whose body was never cached), so both are removed. Returns false when the
-- message is cited by a progress entry (its claim would become unsupported) or
-- does not belong to the topic. Empty buckets are dropped; a topic left without
-- evidence is removed from the model.
function topic.remove_message(model: Model, topic_id: string, chat_id: string, msg_id: string): boolean
	local t = topic.find(model, topic_id)
	if not t then return false end
	for _, entry in t.progress or {} do
		for _, pair in entry.evidence or {} do
			if pair.chat_id == chat_id and pair.message_id == msg_id then return false end
		end
	end
	local bucket = t.buckets[chat_id]
	local at, listed, trigger = nil, nil, nil
	if bucket then
		for i, message in bucket.messages do
			if message.id == msg_id then at = i; break end
		end
		listed = table.find(bucket.message_ids, msg_id)
		trigger = table.find(bucket.trigger_ids, msg_id)
	end
	local checked_at = nil
	for i, entry in t.checked or {} do
		if entry.id == msg_id then checked_at = i; break end
	end
	if at == nil and listed == nil and checked_at == nil then return false end
	if bucket then
		if at ~= nil then table.remove(bucket.messages, at) end
		if listed ~= nil then table.remove(bucket.message_ids, listed) end
		if trigger ~= nil then table.remove(bucket.trigger_ids, trigger) end
		if #bucket.message_ids == 0 then
			t.buckets[chat_id] = nil
		else
			bucket.latest_time, bucket.latest_link, bucket.unread_count = "", nil, 0
			for _, message in bucket.messages do
				if message.time >= bucket.latest_time then bucket.latest_time, bucket.latest_link = message.time, message.link end
				if not message.mine and not message.deleted then bucket.unread_count += 1 end
			end
			bucket.watermark = nil
		end
	end
	if checked_at ~= nil then
		table.remove(t.checked :: { types.CheckedMessage }, checked_at)
		if #(t.checked :: { types.CheckedMessage }) == 0 then t.checked = nil end
	end
	if next(t.buckets) == nil then
		for i, item in model.topics do
			if item == t then
				table.remove(model.topics, i)
				break
			end
		end
		if model.selected == t.id then model.selected = nil end
		return true
	end
	local entities = t.signals.entities
	derive_signals(t)
	t.signals.entities = entities
	t.updated_at = iso(model.cfg.now)
	t.revision += 1
	topic.bump_epoch(t)
	t.analysis.phase = if t.analysis.judgment and t.analysis.judgment.manual then "done" else "queued"
	t.analysis.error = nil
	return true
end

-- Split selected message ids out of a topic. Both halves get a new epoch, no
-- session, no watermarks and a permanent forbidden-merge constraint.
function topic.split(model: Model, id: string, message_ids: { string }, out: { any }): Topic?
	local source = topic.find(model, id)
	if not source or status.settled(source) or topic.protected(source) then return nil end
	local selected: { [string]: boolean } = {}
	local count = 0
	for _, message_id in message_ids do
		if type(message_id) == "string" and message_id ~= "" and not selected[message_id] then
			selected[message_id] = true
			count += 1
		end
	end
	if count == 0 then return nil end
	local total = 0
	for _, bucket in source.buckets do total += #bucket.message_ids end
	if count >= total then return nil end
	local now = model.cfg.now
	local timestamp = iso(now)
	local split: Topic = {
		id = topic.new_id(model, now), revision = 0, context_epoch = 0,
		title = source.title .. " · 拆分", created_at = timestamp, updated_at = timestamp,
		buckets = {}, signals = {
			mentions_me = false, has_dm = false, has_bot_cmd = false, at_all = false, starred_count = 0,
			participants = {}, participant_ids = {}, entities = table.clone(source.signals.entities),
		},
		involvement = "ambient", related_topics = {}, resolution_hint = nil, reply_targets = {},
		progress_seq = 0, read_progress = 0,
		analysis = initial_analysis(), disposition = if source.disposition == "muted" then "muted" else nil,
		muted_until = if source.disposition == "muted" then source.muted_until else nil,
		task = nil, edits = {}, talk = {}, reopened = nil,
		bot_profile = nil, instruction = nil, auto_task = nil,
		hidden = false, no_agent = false,
	}
	for chat_id, bucket in source.buckets do
		local ids, triggers, messages = {}, {}, {}
		for _, message_id in bucket.message_ids do
			if selected[message_id] then table.insert(ids, message_id) end
		end
		for _, message_id in bucket.trigger_ids do
			if selected[message_id] then table.insert(triggers, message_id) end
		end
		for _, message in bucket.messages do
			if selected[message.id] then table.insert(messages, message) end
		end
		if #ids > 0 then
			table.sort(messages, message_before)
			local latest_time, latest_link = "", nil
			for _, message in messages do
				if message.time >= latest_time then latest_time, latest_link = message.time, message.link end
			end
			if latest_time == "" and selected[bucket.message_ids[#bucket.message_ids]] then
				latest_time, latest_link = bucket.latest_time, bucket.latest_link
			end
			split.buckets[chat_id] = {
				chat_id = chat_id, chat_name = bucket.chat_name, chat_type = bucket.chat_type,
				message_ids = ids, trigger_ids = triggers, latest_time = latest_time,
				latest_link = latest_link, unread_count = 0, watermark = nil, messages = messages,
			}
		end
	end
	if next(split.buckets) == nil then return nil end
	derive_signals(split)
	-- Targets bound to a moved message move with it.
	local kept_targets = {}
	for _, target in source.reply_targets do
		if selected[target.reply_to_id] then
			table.insert(split.reply_targets, target)
		else
			table.insert(kept_targets, target)
		end
	end
	source.reply_targets = kept_targets
	-- Remove the selection from the source, dropping empty buckets.
	for chat_id, bucket in source.buckets do
		local ids, triggers, messages = {}, {}, {}
		for _, message_id in bucket.message_ids do
			if not selected[message_id] then table.insert(ids, message_id) end
		end
		for _, message_id in bucket.trigger_ids do
			if not selected[message_id] then table.insert(triggers, message_id) end
		end
		for _, message in bucket.messages do
			if not selected[message.id] then table.insert(messages, message) end
		end
		if #ids == 0 then
			source.buckets[chat_id] = nil
		else
			bucket.message_ids, bucket.trigger_ids, bucket.messages = ids, triggers, messages
			bucket.latest_time, bucket.latest_link = "", nil
			for _, message in messages do
				if message.time >= bucket.latest_time then
					bucket.latest_time, bucket.latest_link = message.time, message.link
				end
			end
			bucket.watermark = nil
		end
	end
	-- Progress follows its cited evidence. A claim whose evidence straddles the
	-- split keeps a supported copy on each side instead of citing a message that
	-- now lives elsewhere.
	if source.progress and #source.progress > 0 then
		local inherited = source.progress
		source.progress, split.progress = nil, nil
		local source_present, source_times = evidence_index(source)
		local split_present, split_times = evidence_index(split)
		local kept, moved = {}, {}
		for _, entry in inherited do
			local source_part = normalize_entry(entry, source_present, source_times, true)
			if source_part then table.insert(kept, source_part) end
			local split_part = normalize_entry(entry, split_present, split_times, true)
			if split_part then table.insert(moved, split_part) end
		end
		store_progress(source, kept)
		store_progress(split, moved)
		-- The split inherits already-seen history: it opens read, not as a burst.
		topic.mark_read(split)
	end
	derive_signals(source)
	topic.bump_epoch(source)
	source.analysis.phase = if source.analysis.judgment and source.analysis.judgment.manual then "done" else "queued"
	source.analysis.error = nil
	source.revision += 1
	source.updated_at = timestamp
	-- Persist the manual correction: forbid re-merge and route the moved roots.
	local constraints = model.split_constraints
	local existing = false
	for _, pair in constraints.pairs do
		if (pair.a == source.id and pair.b == split.id) or (pair.a == split.id and pair.b == source.id) then existing = true end
	end
	if not existing then
		table.insert(constraints.pairs, { a = source.id, b = split.id, reason = "manual split" })
	end
	for _, message in split.buckets do
		for _, entry in message.messages do
			constraints.thread_route_overrides[message.chat_id .. ":" .. (entry.root_id or entry.id)] = split.id
		end
	end
	local at = 1
	for index, candidate in model.topics do
		if candidate == source then at = index end
	end
	table.insert(model.topics, at + 1, split)
	table.insert(out, { type = "record", ids = topic_message_ids(source), outcome = source.disposition })
	table.insert(out, { type = "record", ids = topic_message_ids(split), outcome = split.disposition })
	return split
end

local function copy_bucket(bucket: ChatBucket): ChatBucket
	local messages = {}
	for _, message in bucket.messages do table.insert(messages, message) end
	return {
		chat_id = bucket.chat_id, chat_name = bucket.chat_name, chat_type = bucket.chat_type,
		message_ids = table.clone(bucket.message_ids), trigger_ids = table.clone(bucket.trigger_ids),
		latest_time = bucket.latest_time, latest_link = bucket.latest_link,
		unread_count = bucket.unread_count, watermark = nil, messages = messages,
	}
end

local function merge_bucket(dst: ChatBucket, src: ChatBucket)
	local seen: { [string]: boolean } = {}
	for _, id in dst.message_ids do seen[id] = true end
	for _, id in src.message_ids do
		if not seen[id] then seen[id] = true; table.insert(dst.message_ids, id) end
	end
	for _, id in src.trigger_ids do add_unique(dst.trigger_ids, id) end
	for _, message in src.messages do
		local found = false
		for _, existing in dst.messages do found = found or existing.id == message.id end
		if not found then table.insert(dst.messages, message) end
	end
	if src.latest_time > dst.latest_time then
		dst.latest_time, dst.latest_link = src.latest_time, src.latest_link
	end
	dst.unread_count += src.unread_count
	dst.watermark = nil
end

-- Manual merge: move all evidence and targets into the destination. Automated
-- task execution is cancelled because ordinary messages entered the topic.
-- One refusal reason for both the domain call and the reducer flash.
function topic.merge_blocker(model: Model, src_id: string, dst_id: string): string?
	if src_id == dst_id then return "不能合并到自身" end
	local src, dst = topic.find(model, src_id), topic.find(model, dst_id)
	if not src or not dst then return "目标 Topic 不存在" end
	if status.settled(src) or status.settled(dst) then return "已完结的 Topic 不能合并" end
	-- Runtime task polling and pane binding are keyed by the source topic id, so
	-- a topic with any task history may only be a merge destination.
	if src.task ~= nil then return "源 Topic 已有任务记录，请改为合并到它里面" end
	if topic.protected(src) and topic.protected(dst) then return "机器人 Topic 不能互相合并" end
	if topic.protected(src) and not topic.protected(dst) then return "机器人 Topic 不能并入普通 Topic" end
	return nil
end

function topic.merge_topics(model: Model, src_id: string, dst_id: string, out: { any }): boolean
	if topic.merge_blocker(model, src_id, dst_id) ~= nil then return false end
	local src, dst = topic.find(model, src_id), topic.find(model, dst_id)
	assert(src and dst)
	for chat_id, bucket in src.buckets do
		local target = dst.buckets[chat_id]
		if target then
			merge_bucket(target, bucket)
		else
			dst.buckets[chat_id] = copy_bucket(bucket)
		end
	end
	local signals = dst.signals
	signals.mentions_me = signals.mentions_me or src.signals.mentions_me
	signals.has_dm = signals.has_dm or src.signals.has_dm
	signals.has_bot_cmd = signals.has_bot_cmd or src.signals.has_bot_cmd
	signals.at_all = signals.at_all or src.signals.at_all
	signals.starred_count += src.signals.starred_count
	for _, name in src.signals.participants do add_unique(signals.participants, name) end
	for _, id in src.signals.participant_ids do add_unique(signals.participant_ids, id) end
	for _, entity in src.signals.entities do add_unique(signals.entities, entity) end
	if src.involvement == "direct" then dst.involvement = "direct" end
	for _, related in src.related_topics do
		local found = false
		for _, existing in dst.related_topics do found = found or existing.id == related.id end
		if not found then table.insert(dst.related_topics, related) end
	end
	if dst.resolution_hint == nil then dst.resolution_hint = src.resolution_hint end
	for _, target in src.reply_targets do
		local copy = table.clone(target)
		copy.cited_chat_ids = table.clone(target.cited_chat_ids)
		for _, existing in dst.reply_targets do
			if existing.target_id == copy.target_id then
				copy.target_id = unique_target_id(dst, copy.target_id)
				break
			end
		end
		table.insert(dst.reply_targets, copy)
	end
	if dst.edits.task == nil then dst.edits.task = src.edits.task end
	if dst.edits.workspace == nil then dst.edits.workspace = src.edits.workspace end
	for _, entry in src.talk do table.insert(dst.talk, entry) end
	if dst.bot_profile == nil then dst.bot_profile = src.bot_profile end
	if dst.instruction == nil then dst.instruction = src.instruction end
	-- The merged evidence supports both trails; normalize drops anything that no
	-- longer has a cited message and restores chronological order.
	if src.progress and #src.progress > 0 then
		local combined = {}
		for _, entry in dst.progress or {} do table.insert(combined, entry) end
		for _, entry in src.progress do table.insert(combined, entry) end
		dst.progress = combined
		topic.normalize_progress(dst)
		-- A manual merge is not a material change the reader has yet to see.
		topic.mark_read(dst)
	end
	-- Any manual merge requires a human to start work again.
	dst.auto_task = nil
	dst.analysis.phase = if dst.analysis.judgment and dst.analysis.judgment.manual then "done" else "queued"
	topic.bump_epoch(dst)
	dst.revision += 1
	dst.updated_at = iso(model.cfg.now)
	-- Routing overrides keep Topicizer from re-forming the merged halves.
	local constraints = model.split_constraints
	for _, bucket in src.buckets do
		for _, message in bucket.messages do
			constraints.thread_route_overrides[bucket.chat_id .. ":" .. (message.root_id or message.id)] = dst.id
			constraints.thread_route_overrides[bucket.chat_id .. ":" .. message.id] = dst.id
		end
	end
	local kept_pairs = {}
	for _, pair in constraints.pairs do
		if pair.a ~= src.id and pair.b ~= src.id then table.insert(kept_pairs, pair) end
	end
	constraints.pairs = kept_pairs
	local kept = {}
	for _, t in model.topics do
		if t ~= src then table.insert(kept, t) end
	end
	model.topics = kept
	table.insert(out, { type = "record", ids = topic_message_ids(src), outcome = dst.disposition })
	return true
end

topic_message_ids = function(t: Topic): { string }
	local ids = {}
	for _, bucket in topic.bucket_list(t) do
		for _, id in bucket.message_ids do add_unique(ids, id) end
	end
	return ids
end
topic.ids = topic_message_ids

-- Mute keeps the topic in 可忽略 with evidence absorption, but no exposure,
-- notification or Workspace analysis. Unmute rebuilds context from every bucket.
function topic.set_muted(model: Model, id: string, muted: boolean, out: { any }): boolean
	local t = topic.find(model, id)
	if not t then return false end
	if muted and t.disposition == "muted" then return true end
	if not muted and t.disposition ~= "muted" then return false end
	if muted then
		t.disposition = "muted"
		local days = math.max(0, tonumber(model.cfg.settings.topic_history_days) or 14)
		t.muted_until = model.cfg.now + days * 86400
		topic.bump_epoch(t)
		t.analysis.phase = if t.analysis.judgment then "done" else "queued"
		t.analysis.error = nil
		t.analysis.reanalyze = false
		t.analysis.settle_at = nil
		for _, bucket in t.buckets do bucket.unread_count = 0 end
		topic.log(model, "你", "已静默：" .. t.title)
	else
		t.disposition = nil
		t.muted_until = nil
		topic.bump_epoch(t)
		t.analysis.phase = "queued"
		t.analysis.error = nil
		t.analysis.reanalyze = false
		t.analysis.settle_at = topic.settle_at(t)
		topic.log(model, "你", "已解除静默：" .. t.title)
	end
	t.revision += 1
	table.insert(out, { type = "record", ids = topic_message_ids(t), outcome = t.disposition })
	return true
end

function topic.mute(model: Model, id: string, out: { any }): boolean
	return topic.set_muted(model, id, true, out)
end

function topic.unmute(model: Model, id: string, out: { any }): boolean
	return topic.set_muted(model, id, false, out)
end

-- A bucket is blocked when no configured source wants it. Hidden UI visibility
-- is EVERY-bucket; AI gating is ANY-bucket (never leak a hidden chat to AI).
local function bucket_blocked(model: Model, t: Topic, bucket: ChatBucket, ignore_mute: boolean?): boolean
	local s = model.cfg.settings
	local rule = model.cfg.rules[bucket.chat_id]
	if rule and rule.mode == "hide" then return true end
	local name = string.lower(bucket.chat_name or "")
	for word in string.gmatch(s.ignore_keywords or "", "[^,，%s]+") do
		if string.find(name, string.lower(word), 1, true) then return true end
	end
	local messages = bucket.messages
	local any_mention, any_at_all, any_star, any_direct = false, false, false, false
	local all_bots, all_at_all = #messages > 0, #messages > 0
	for _, message in messages do
		any_mention = any_mention or message.mention == true
		any_at_all = any_at_all or message.at_all == true
		any_star = any_star or message.starred == true
			or (message.sender_id ~= nil and starred_sender(model.cfg, message.sender_id))
		any_direct = any_direct or message.mention == true or message.starred == true
			or (message.sender_id ~= nil and starred_sender(model.cfg, message.sender_id))
		if message.sender_type ~= "bot" then all_bots = false end
		if message.at_all ~= true then all_at_all = false end
	end
	if #messages == 0 then
		any_mention = t.signals.mentions_me
		any_at_all = t.signals.at_all
		any_star = t.signals.starred_count > 0
		any_direct = any_mention or any_star
		all_bots, all_at_all = false, false
	end
	if s.hide_bots and all_bots then return true end
	if s.hide_atall and all_at_all and not any_mention and bucket.chat_type ~= "p2p" then return true end
	local scope = s.chat_scope
	if scope == "mentions_only" then
		if not any_mention then return true end
	elseif scope == nil or scope == "strong_signals" then
		local wanted = (any_mention and s.source_mention)
			or (any_at_all and not s.hide_atall)
			or (bucket.chat_type == "p2p" and s.source_dm)
			or (any_star and s.source_star)
		if not wanted then return true end
	end
	if s.hide_muted and not ignore_mute and bucket.chat_type ~= "p2p" then
		local pref = model.chat_settings and model.chat_settings[bucket.chat_id]
		if pref then
			if pref.is_muted or (all_at_all and pref.is_mute_at_all) then return true end
		elseif not status.settled(t) and t.disposition ~= "muted" then
			-- An unknown mute preference must not leak the chat.
			return true
		end
	end
	return false
end

-- hidden = every bucket blocked; no_agent = any bucket blocked/manual or mute.
-- Protected bot topics are exempt from both gates.
function topic.apply_rules(model: Model)
	for _, t in model.topics do
		if topic.protected(t) then
			t.hidden, t.no_agent = false, false
		else
			local any_blocked, all_blocked, manual = false, true, false
			local count = 0
			for chat_id, bucket in t.buckets do
				local rule = model.cfg.rules[chat_id]
				manual = manual or (rule ~= nil and rule.mode == "manual")
				local blocked = bucket_blocked(model, t, bucket)
				any_blocked = any_blocked or blocked
				count += 1
				if not blocked then all_blocked = false end
			end
			t.hidden = count > 0 and all_blocked or count == 0
			local gate = not model.cfg.settings.agent_enabled and not t.analysis.force
			t.no_agent = t.disposition == "muted" or any_blocked or manual or gate
		end
	end
end

-- Group chats whose mute preference still decides what is shown.
function topic.mute_chats(model: Model): { string }
	local ids, seen = {}, {}
	if not model.cfg.settings.hide_muted then return ids end
	for _, t in model.topics do
		if not status.settled(t) and not topic.is_dormant(t) and t.disposition ~= "muted" and not topic.protected(t) then
			for chat_id, bucket in t.buckets do
				local cov = model.source_coverage and model.source_coverage[chat_id]
				if bucket.chat_type ~= "p2p" and chat_id ~= "" and not seen[chat_id]
					and not (cov and cov.stopped == true)
					and not bucket_blocked(model, t, bucket, true) then
					seen[chat_id] = true
					table.insert(ids, chat_id)
				end
			end
		end
	end
	return ids
end

return topic
