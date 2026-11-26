--!strict
-- What the workbench observes, in what order, and the one filter set over it.
-- There are no stage tabs: an ordinary topic stays in the observed feed for its
-- whole lifecycle (new, archived, muted, migrated). The @机器人 view is a
-- profile-scoped slice of explicit command topics, not a stage.
local types = require("./types")
local topic_lib = require("./topic")

type Topic = types.Topic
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
views.SHELVES = { "all", "following", "shelved" } :: { string }

function views.shelf_known(id: any): boolean
	return type(id) == "string" and (id == "all" or id == "following" or id == "shelved")
end

-- `following` always excludes a collapsed topic; the collapsed shelf shows the
-- followed mark independently because following is not changed by collapsing.
local function shelf_holds(shelf: types.Shelf?, t: Topic): boolean
	if shelf == "shelved" then
		return t.shelved ~= nil
	elseif shelf == "following" then
		return t.shelved == nil and t.followed == true
	end
	return t.shelved == nil
end

-- The observed feed holds every non-hidden topic, whatever its lifecycle. The
-- bot view is the explicit-command slice of the same feed.
views.LIST = {
	{ id = "observed", label = "观测", holds = function(t: Topic): boolean return not t.hidden end },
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

export type Selection = { view: string, filter: string?, person: string?, bot_profile: string?, shelf: types.Shelf? }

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
	return filter_holds(sel, t)
end

-- A shelf is a view over that same observation. A hidden chat never returns
-- through a saved bookmark, and a protected bot topic stays out of the ordinary
-- feed on every shelf.
function views.shows(sel: Selection, t: Topic): boolean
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
function views.shelf_counts(topics: { Topic }, sel: Selection): { all: number, following: number, shelved: number }
	local counts: { all: number, following: number, shelved: number } = { all = 0, following = 0, shelved = 0 }
	for _, t in topics do
		if base_shows(sel, t) then
			if t.shelved ~= nil then
				counts.shelved += 1
			else
				counts.all += 1
				if t.followed == true then counts.following += 1 end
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
	local counts = views.counts(topics)
	return "飞书｜" .. (if counts.observed > 0 then "观测" .. tostring(counts.observed) else "暂无议题")
end

return views
