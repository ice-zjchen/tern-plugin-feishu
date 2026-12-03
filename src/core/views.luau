--!strict
-- What the workbench observes, in what order, and the one filter set over it.
-- There are no stage tabs: an ordinary topic stays in the observed feed for its
-- whole lifecycle (new, archived, muted, migrated). The @机器人 view is a
-- profile-scoped slice of explicit command topics, not a stage.
local types = require("./types")
local topic_lib = require("./topic")
local time = require("../shared/time")

type Topic = types.Topic
type Model = types.Model
type ProgressEntry = types.ProgressEntry

local views = {}
views.PAGE_SIZE = 12

export type View = { id: string, label: string, holds: (Topic) -> boolean }
export type Filter = { id: string, label: string, holds: (Topic) -> boolean }

-- Filters apply on top of the observed feed. Ids are storage format.
views.FILTERS = {
	{ id = "all", label = "全部", holds = function(_t: Topic): boolean return true end },
	{
		id = "mine", label = "涉及我",
		holds = function(t: Topic): boolean
			return t.involvement == "direct" or t.signals.mentions_me or t.signals.has_dm
				or t.signals.has_bot_cmd or t.signals.starred_count > 0
		end,
	},
	{
		id = "ambient", label = "仅群发现",
		holds = function(t: Topic): boolean return t.involvement == "ambient" end,
	},
	{
		id = "cross", label = "跨群",
		holds = function(t: Topic): boolean
			local count = 0
			for _ in t.buckets do count += 1 end
			return count > 1
		end,
	},
} :: { Filter }

local FILTER_BY_ID: { [string]: Filter } = {}
for _, filter in views.FILTERS do
	FILTER_BY_ID[filter.id] = filter
end

-- The reader shelf is orthogonal to the source filter: it never changes which
-- evidence is observed, only which slice of the same feed is on screen. Ids are
-- storage format.
views.SHELVES = { "all", "following", "shelved", "history" } :: { string }

export type CategoryDef = { id: string, label: string, hint: string? }

views.CATEGORY_IDS = { "decision", "customer", "oncall", "delivery", "issue", "intel" } :: { string }
views.CATEGORIES = {
	{ id = "all", label = "全部类别", hint = "显示全部类别的动态" },
	{ id = "decision", label = "决策", hint = "方向拍板、边界取舍、合作洽谈、项目交接与重要方案评审" },
	{ id = "customer", label = "对客", hint = "主动的客户拓展、拜访、POC 交付、商务权益与大客户经营（不含售后工单）" },
	{ id = "oncall", label = "Oncall", hint = "被动的客户售后工单（P1/P2）与客户环境报错排查结单" },
	{ id = "delivery", label = "推进", hint = "已拍板事项的研发与发布节奏：重点需求、日常班车、灰度/AB 放量、上架准出" },
	{ id = "issue", label = "异常", hint = "内部自测 Bug、全站 P1 应急、构建/打包阻塞与安全漏洞" },
	{ id = "intel", label = "情报", hint = "竞品动态、AI 工具/工作流探索、行业信息与观点交流" },
} :: { CategoryDef }

local CATEGORY_HINT: { [string]: string } = {}
for _, def in views.CATEGORIES do
	if def.hint then CATEGORY_HINT[def.id] = def.hint end
end

function views.category_hint(id: any): string?
	return if type(id) == "string" then CATEGORY_HINT[id] else nil
end

local CATEGORY_LABEL: { [string]: string } = {
	decision = "决策",
	customer = "对客",
	oncall = "Oncall",
	delivery = "推进",
	issue = "异常",
	intel = "情报",
}

function views.category_known(id: any): boolean
	return type(id) == "string" and (id == "all" or CATEGORY_LABEL[id] ~= nil)
end

function views.category_label(id: any): string?
	return if type(id) == "string" then CATEGORY_LABEL[id] else nil
end

function views.shelf_known(id: any): boolean
	return type(id) == "string" and (id == "all" or id == "following" or id == "shelved" or id == "history")
end

-- Main active feed keeps only live topics with actual evidence-backed progress
-- (plus explicitly followed topics or topics awaiting manual correction re-eval).
-- Legacy archived/replied matters, dormant/stopped topics, and zero-progress
-- fragments live in the `history` shelf so the main list stays high-signal.
function views.is_main_active(t: Topic): boolean
	if t.disposition == "archived" or t.disposition == "replied" then return false end
	if t.dormant_at ~= nil or t.observation_stopped == true then return false end
	if t.progress ~= nil and #t.progress > 0 then return true end
	if t.followed == true then return true end
	if t.pending_reeval ~= nil and next(t.pending_reeval) ~= nil then return true end
	return false
end

-- `following` always excludes a collapsed topic; the collapsed shelf shows the
-- followed mark independently because following is not changed by collapsing.
local function shelf_holds(shelf: types.Shelf?, t: Topic): boolean
	if shelf == "shelved" then
		return t.shelved ~= nil
	elseif shelf == "following" then
		return t.shelved == nil and t.followed == true
	elseif shelf == "history" then
		return t.shelved == nil and not views.is_main_active(t)
	end
	return t.shelved == nil and views.is_main_active(t)
end

-- The observed feed holds every non-hidden topic, whatever its lifecycle. The
-- bot view is the explicit-command slice of the same feed.
views.LIST = {
	{ id = "observed", label = "动态", holds = function(t: Topic): boolean return not t.hidden end },
} :: { View }

local BY_ID: { [string]: View } = {}
for _, view in views.LIST do
	BY_ID[view.id] = view
end

-- Historical snapshots named a stage; everything now opens the observed feed.
local LEGACY_VIEWS = {
	pending = true, doing = true, later = true, done = true, fyi = true, mention = true, dm = true, settings = true,
}

function views.known(id: any): boolean
	return type(id) == "string" and (BY_ID[id] ~= nil or LEGACY_VIEWS[id] == true)
end

function views.filter_known(id: any): boolean
	return type(id) == "string" and FILTER_BY_ID[id] ~= nil
end

export type Selection = { view: string, filter: string?, category: string?, person: string?, bot_profile: string?, shelf: types.Shelf? }

function views.bot_label(name: string?): string
	return if name and string.find(name, "%S") then "@" .. name else "@机器人"
end

local function filter_holds(sel: Selection, t: Topic): boolean
	local id = sel.filter or "all"
	if not FILTER_BY_ID[id] then id = "all" end
	return FILTER_BY_ID[id].holds(t)
end

local function mentions_person(t: Topic, person: string): boolean
	for _, id in t.signals.participant_ids do
		if id == person then return true end
	end
	for _, bucket in t.buckets do
		for _, message in bucket.messages do
			if message.sender_id == person then return true end
		end
	end
	return false
end

-- The bot source is a profile-scoped record of commands; every filter applies.
-- A protected command topic never leaks into the ordinary observed feed: its
-- saved profile and instruction are provenance for the bot view only.
local function base_shows(sel: Selection, t: Topic): boolean
	if sel.view == "bot" then
		return sel.bot_profile ~= nil and sel.bot_profile ~= ""
			and t.bot_profile == sel.bot_profile and filter_holds(sel, t)
	end
	if t.hidden then return false end
	if t.bot_profile ~= nil and t.bot_profile ~= "" then return false end
	if sel.person and not mentions_person(t, sel.person) then return false end
	if sel.category and sel.category ~= "all" and CATEGORY_LABEL[sel.category] ~= nil then
		if t.category ~= sel.category then return false end
	end
	return filter_holds(sel, t)
end

-- A shelf is a view over that same observation. A hidden chat never returns
-- through a saved bookmark, and a protected bot topic stays out of the ordinary
-- feed on every shelf.
function views.shows(sel: Selection, t: Topic): boolean
	if sel.view == "bot" then return base_shows(sel, t) end
	return base_shows(sel, t) and shelf_holds(sel.shelf, t)
end

function views.latest(t: Topic): string
	local latest = ""
	for _, bucket in t.buckets do
		if bucket.latest_time > latest then latest = bucket.latest_time end
	end
	return if latest ~= "" then latest else t.updated_at
end

function views.before(a: Topic, b: Topic): boolean
	local ta, tb = views.latest(a), views.latest(b)
	if ta ~= tb then return ta > tb end
	return a.id < b.id
end

function views.visible(topics: { Topic }, sel: Selection): { Topic }
	local shown = {}
	for _, t in topics do
		if views.shows(sel, t) then
			table.insert(shown, t)
		end
	end
	table.sort(shown, views.before)
	return shown
end

-- The observed list feeds the window, independent of any stored view name.
function views.observed(topics: { Topic }, filter: string?, person: string?): { Topic }
return views.visible(topics, { view = "observed", filter = filter or "all", person = person })
end

-- How many topics each shelf holds under the same source filter. The shelf is
-- orthogonal: `all` counts the uncollapsed feed, `following` the followed part
-- of it and `shelved` the collapsed part. The selection's own shelf is ignored.
function views.shelf_counts(topics: { Topic }, sel: Selection): { all: number, following: number, shelved: number, history: number }
	local counts: { all: number, following: number, shelved: number, history: number } = { all = 0, following = 0, shelved = 0, history = 0 }
	-- Primary shelf counts are independent of the subordinate category filter.
	local probe: Selection = {
		view = sel.view, filter = sel.filter, category = "all",
		person = sel.person, bot_profile = sel.bot_profile,
	}
	for _, t in topics do
		if base_shows(probe, t) then
			if t.shelved ~= nil then
				counts.shelved += 1
			else
				if views.is_main_active(t) then
					counts.all += 1
				else
					counts.history += 1
				end
				if t.followed == true then counts.following += 1 end
			end
		end
	end
	return counts
end

-- Category counts under the active shelf and source filter, ignoring `sel.category`.
function views.category_counts(topics: { Topic }, sel: Selection): { [string]: number }
	local counts: { [string]: number } = { all = 0, decision = 0, customer = 0, oncall = 0, delivery = 0, issue = 0, intel = 0 }
	local probe: Selection = {
		view = sel.view, filter = sel.filter, category = "all",
		person = sel.person, bot_profile = sel.bot_profile, shelf = sel.shelf,
	}
	for _, t in topics do
		if views.shows(probe, t) then
			counts.all += 1
			if t.category and counts[t.category] ~= nil then
				counts[t.category] += 1
			end
		end
	end
	return counts
end

-- Progress-only badge: a real accepted change arrived after the reader's
-- checkpoint. Local revision, unread counts or a replayed entry never count, and
-- a topic without a checkpoint treats its existing trail as already seen.
function views.has_new_progress(t: Topic): boolean
	local seen = t.read_progress
	if seen == nil then return false end
	return topic_lib.latest_progress_seq(t) > (seen :: number)
end

-- Recent accepted progress, oldest first, so the last entry is the current
-- understanding. Never synthesized: a topic without history has none.
function views.progress(t: Topic, limit: number?): { ProgressEntry }
	local all = t.progress
	if not all or #all == 0 then return {} end
	local from = if limit and limit > 0 and #all > limit then #all - limit + 1 else 1
	local out = {}
	for i = from, #all do table.insert(out, all[i]) end
	return out
end

function views.current_progress(t: Topic): ProgressEntry?
	local all = t.progress
	return if all and #all > 0 then all[#all] else nil
end

export type ProgressSource = { chat_id: string, chat_name: string, message_id: string, link: string? }

-- Where one progress entry came from: chat names and the exact message links the
-- topic already holds. A missing message yields no invented link.
function views.progress_sources(t: Topic, entry: ProgressEntry): { ProgressSource }
	local out = {}
	for _, ref in entry.evidence or {} do
		local bucket = t.buckets[ref.chat_id]
		local link = nil
		if bucket then
			for _, message in bucket.messages do
				if message.id == ref.message_id then
					link = message.link
					break
				end
			end
		end
		table.insert(out, {
			chat_id = ref.chat_id,
			chat_name = if bucket and bucket.chat_name ~= "" then bucket.chat_name else ref.chat_id,
			message_id = ref.message_id,
			link = link,
		})
	end
	return out
end

-- How many topics each view holds, ignoring the filter and person selection.
function views.counts(topics: { Topic }, bot_profile: string?): { [string]: number }
	local counts: { [string]: number } = { observed = 0, bot = 0 }
	for _, t in topics do
		local protected = t.bot_profile ~= nil and t.bot_profile ~= ""
		if protected then
			if bot_profile and bot_profile ~= "" and t.bot_profile == bot_profile then counts.bot += 1 end
		elseif not t.hidden then
			counts.observed += 1
		end
	end
	return counts
end
-- The workbench tab's name: the fixed prefix `飞书｜`, then the observed count
-- and the bot slice when it has any, to fit Tern's 220px tab name.
function views.tab_name(topics: { Topic }, loading: boolean, problem: string?): string
	if #topics == 0 and problem then
		return "飞书｜加载失败"
	elseif #topics == 0 and loading then
		return "飞书｜加载中…"
	end
	local active = 0
	for _, t in topics do
		local protected = t.bot_profile ~= nil and t.bot_profile ~= ""
		if not protected and not t.hidden and t.shelved == nil and views.is_main_active(t) then
			active += 1
		end
	end
	return "飞书｜" .. (if active > 0 then tostring(active) .. " 个动态" else "暂无动态")
end

export type SourceHealth = {
	chat_id: string,
	chat_name: string,
	start: string?,
	watermark: string?,
	error: string?,
	pending_count: number,
	stopped: boolean,
}

export type PipelineHealth = {
	scope: string,
	needs_onboarding: boolean,
	pending_count: number,
	last_cluster_at: number?,
	fail_streak: number,
	undecided_count: number,
	auth_paused: string?,
	backoff_until: number?,
	partial_failure: boolean,
	sources: { SourceHealth },
}

export type TopicCoverage = {
	covered_until: string?,
	start: string?,
	all_stopped: boolean,
	has_gaps: boolean,
	gaps: { { chat_id: string, chat_name: string, watermark: string?, error: string? } },
	pending_by_source: { { chat_id: string, chat_name: string, count: number } },
	stopped_sources: { { chat_id: string, chat_name: string } },
	undecided_count: number,
	sources: { { chat_id: string, chat_name: string, watermark: string?, start: string?, error: string? } },
}

-- Display names for the observation scope. `strong_signals` is the legacy
-- upgraded scope (@/DM/star per source switches); `mentions_only` is the strict
-- personal-mention scope. An empty whitelist means no group was selected yet.
local SCOPE_LABELS = {
	mentions_only = "仅检查提及你的消息",
	strong_signals = "仅强信号",
	recent_active = "最近活跃",
	all_unmuted = "非免打扰会话",
	whitelist = "指定会话",
}

function views.scope_choice_label(scope: any): string
	return SCOPE_LABELS[tostring(scope or "mentions_only")] or tostring(scope)
end

function views.scope_label(scope: any, whitelist: any): string
	local key = tostring(scope or "mentions_only")
	if key == "whitelist" and not string.find(tostring(whitelist or ""), "%S") then
		return "尚未选择群聊"
	end
	return views.scope_choice_label(key)
end

-- Whether this scope paginates chat history and therefore has per-source
-- watermarks. Identity-only scopes are search hits, not covered history.
function views.history_scope(scope: any): boolean
	return scope ~= "mentions_only" and scope ~= "strong_signals"
end

-- One coverage timestamp in local display; nil when the boundary is unknown.
function views.coverage_time(iso: string?): string?
	if not iso or iso == "" then return nil end
	local at = time.parse_iso(iso)
	if not at then return iso end
	return os.date("%m-%d %H:%M", at) :: string
end

local function pending_counts_by_chat(model: Model): ({ [string]: number }, number)
	local by_chat: { [string]: number } = {}
	local total = 0
	for _, pending in model.pending_clusters or {} do
		local n = #(pending.messages or {})
		if n > 0 then
			by_chat[pending.chat_id] = (by_chat[pending.chat_id] or 0) + n
			total += n
		end
	end
	return by_chat, total
end

-- Consent gate: only the explicit marker decides. Never inferred from scope,
-- whitelist or topic count, so editing settings or receiving a bot topic before
-- consent cannot authorize a background read. Cheap: no coverage derivation.
function views.needs_onboarding(model: Model): boolean
	return model.onboarding_done ~= true
end

-- Pure top-bar health derivation: never hides backlog or partial source failures
-- behind another source's success timestamp.
function views.pipeline_health(model: Model): PipelineHealth
	local settings: { [string]: any } = model.cfg.settings or {}
	local scope = tostring(settings.chat_scope or "mentions_only")
	local by_chat, total_pending = pending_counts_by_chat(model)
	local undecided = 0
	for _ in model.quarantined or {} do undecided += 1 end

	local sources: { SourceHealth } = {}
	local seen_chats: { [string]: boolean } = {}
	local has_ok, has_err = false, false

	for chat_id, cov in model.source_coverage or {} do
		seen_chats[chat_id] = true
		local stopped = cov.stopped == true or not topic_lib.monitored_chat(model, chat_id, cov.chat_name)
		local wm = cov.watermark or (model.chat_watermarks and model.chat_watermarks[chat_id])
		if not stopped then
			if cov.error and cov.error ~= "" then has_err = true
			elseif wm and wm ~= "" then has_ok = true end
		end
		table.insert(sources, {
			chat_id = chat_id,
			chat_name = cov.chat_name or chat_id,
			start = cov.start,
			watermark = wm,
			error = cov.error,
			pending_count = by_chat[chat_id] or 0,
			stopped = stopped,
		})
	end
	for chat_id, wm in model.chat_watermarks or {} do
		if not seen_chats[chat_id] then
			seen_chats[chat_id] = true
			local stopped = not topic_lib.monitored_chat(model, chat_id, nil)
			if not stopped and wm ~= "" then has_ok = true end
			table.insert(sources, {
				chat_id = chat_id,
				chat_name = chat_id,
				start = nil,
				watermark = wm,
				error = nil,
				pending_count = by_chat[chat_id] or 0,
				stopped = stopped,
			})
		end
	end
	table.sort(sources, function(a: SourceHealth, b: SourceHealth): boolean
		return a.chat_name < b.chat_name
	end)

	local needs_onboarding = views.needs_onboarding(model)

	return {
		scope = scope,
		needs_onboarding = needs_onboarding,
		pending_count = total_pending,
		last_cluster_at = model.last_cluster_at,
		fail_streak = model.cluster_fail_streak or 0,
		undecided_count = undecided,
		auth_paused = model.cluster_auth_paused,
		backoff_until = model.cluster_backoff_until,
		partial_failure = has_ok and has_err,
		sources = sources,
	}
end

-- Per-topic coverage boundary: minimum continuous watermark across currently
-- monitored sources, plus explicit gaps, pending backlog, and stopped sources.
-- Never backfills coverage from message timestamps.
function views.topic_coverage(model: Model, t: Topic): TopicCoverage
	local by_chat = pending_counts_by_chat(model)
	local gaps: { { chat_id: string, chat_name: string, watermark: string?, error: string? } } = {}
	local pending_list: { { chat_id: string, chat_name: string, count: number } } = {}
	local stopped_list: { { chat_id: string, chat_name: string } } = {}
	local source_list: { { chat_id: string, chat_name: string, watermark: string?, start: string?, error: string? } } = {}
	local min_epoch: number? = nil
	local min_wm: string? = nil
	local max_start: number? = nil
	local max_start_wm: string? = nil
	local monitored_count = 0
	local has_unknown_wm = false

	local topic_chats: { [string]: boolean } = {}
	local history_scope = views.history_scope(model.cfg.settings.chat_scope)
	for chat_id, bucket in t.buckets do
		topic_chats[chat_id] = true
		local name = if bucket.chat_name ~= "" then bucket.chat_name else chat_id
		if not topic_lib.monitored_chat(model, chat_id, name) then
			table.insert(stopped_list, { chat_id = chat_id, chat_name = name })
			continue
		end
		monitored_count += 1
		local pcount = by_chat[chat_id] or 0
		if pcount > 0 then
			table.insert(pending_list, { chat_id = chat_id, chat_name = name, count = pcount })
		end
		if not history_scope then continue end
		local cov = model.source_coverage and model.source_coverage[chat_id]
		local wm = (cov and cov.watermark) or (model.chat_watermarks and model.chat_watermarks[chat_id])
		local err = cov and cov.error
		table.insert(source_list, {
			chat_id = chat_id, chat_name = name, watermark = wm,
			start = cov and cov.start, error = if err and err ~= "" then err else nil,
		})
		if cov and cov.start then
			local at = time.parse_iso(cov.start)
			if at and (max_start == nil or at > (max_start :: number)) then
				max_start = at
				max_start_wm = cov.start
			end
		end
		if err and err ~= "" then
			table.insert(gaps, { chat_id = chat_id, chat_name = name, watermark = wm, error = err })
		end
		if wm and wm ~= "" then
			local at = time.parse_iso(wm) or time.parse(wm)
			if at and (min_epoch == nil or at < (min_epoch :: number)) then
				min_epoch = at
				min_wm = wm
			end
		else
			has_unknown_wm = true
			if not (err and err ~= "") then
				table.insert(gaps, { chat_id = chat_id, chat_name = name, watermark = nil, error = nil })
			end
		end
	end

	local undecided = 0
	for _, q in model.quarantined or {} do
		if q.topic_id == t.id or (q.unit and topic_chats[q.unit.chat_id]) then
			undecided += 1
		end
	end

	table.sort(source_list, function(a: any, b: any): boolean return a.chat_id < b.chat_id end)
	local disjoint = max_start ~= nil and min_epoch ~= nil and max_start > min_epoch
	return {
		covered_until = if has_unknown_wm or disjoint or monitored_count == 0 then nil else min_wm,
		start = if disjoint or monitored_count == 0 then nil else max_start_wm,
		all_stopped = monitored_count == 0 and #stopped_list > 0,
		has_gaps = #gaps > 0 or has_unknown_wm or disjoint,
		gaps = gaps,
		pending_by_source = pending_list,
		stopped_sources = stopped_list,
		undecided_count = undecided,
		sources = source_list,
	}
end

return views
