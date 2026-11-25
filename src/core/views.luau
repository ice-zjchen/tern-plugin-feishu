--!strict
-- Which topics each stage view and each cross-cutting filter holds, in which
-- order, and how many. The view tabs, the queue, the counts and the workbench
-- tab name all come from here.
local types = require("./types")
local status = require("./status")

type Topic = types.Topic

local views = {}

export type View = { id: string, label: string, holds: (Topic) -> boolean }
export type Filter = { id: string, label: string, holds: (Topic) -> boolean }

-- Filters apply on top of the stage view. Ids are storage format.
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

-- In tab order; `1`–`6` select the first six.
views.LIST = {
	{ id = "pending", label = "待处理", holds = status.needs_me },
	{
		id = "doing", label = "处理中",
		holds = function(t: Topic): boolean
			return t.disposition == "handoff" or (t.disposition == "doing" and not status.task_needs_me(t))
		end,
	},
	{ id = "later", label = "稍后", holds = function(t: Topic): boolean return t.disposition == "snoozed" end },
	{ id = "done", label = "已处理", holds = status.settled },
	{
		id = "fyi", label = "可忽略",
		holds = function(t: Topic): boolean
			return t.disposition == "muted" or (t.disposition == nil and status.of(t) == "fyi")
		end,
	},
	{
		id = "bot", label = "@机器人",
		holds = function(t: Topic): boolean return t.bot_profile ~= nil and t.bot_profile ~= "" end,
	},
} :: { View }

local BY_ID: { [string]: View } = {}
for _, view in views.LIST do
	BY_ID[view.id] = view
end

function views.known(id: any): boolean
	return type(id) == "string" and BY_ID[id] ~= nil
end

function views.filter_known(id: any): boolean
	return type(id) == "string" and FILTER_BY_ID[id] ~= nil
end

export type Selection = { view: string, filter: string?, person: string?, bot_profile: string? }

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

-- The bot source is a profile-scoped record of commands, including hidden and
-- settled topics; every view and filter still applies.
function views.shows(sel: Selection, t: Topic): boolean
	if sel.view == "bot" then
		return sel.bot_profile ~= nil and sel.bot_profile ~= "" and t.bot_profile == sel.bot_profile
			and filter_holds(sel, t)
	end
	if t.hidden then return false end
	if sel.person and not mentions_person(t, sel.person) then return false end
	if not filter_holds(sel, t) then return false end
	local view = BY_ID[sel.view] or BY_ID.pending
	return view.holds(t)
end

-- Queue order: tasks waiting on you, then what to work on, what to answer, the
-- rest; within each, by priority, unread first, newest first.
local function group(t: Topic): number
	local state = status.of(t)
	return if status.task_needs_me(t) then 0 elseif state == "deep" then 1 elseif state == "reply" then 2 else 3
end

local function rank(t: Topic): number
	local j = t.analysis.judgment
	return if j then tonumber(string.sub(j.pri, 2)) or 2 else 1.5
end

function views.latest(t: Topic): string
	local latest = t.updated_at or ""
	for _, bucket in t.buckets do
		if bucket.latest_time > latest then latest = bucket.latest_time end
	end
	return latest
end

function views.before(a: Topic, b: Topic): boolean
	local ga, gb = group(a), group(b)
	if ga ~= gb then return ga < gb end
	local ra, rb = rank(a), rank(b)
	if ra ~= rb then return ra < rb end
	local ua, ub = status.unread(a), status.unread(b)
	if ua ~= ub then return ua end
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

-- How many topics each view holds, ignoring the filter and person selection.
function views.counts(topics: { Topic }, bot_profile: string?): { [string]: number }
	local counts: { [string]: number } = {}
	for _, view in views.LIST do
		counts[view.id] = 0
	end
	for _, t in topics do
		if bot_profile and bot_profile ~= "" and t.bot_profile == bot_profile then counts.bot += 1 end
		if not t.hidden then
			for _, view in views.LIST do
				if view.id ~= "bot" and view.holds(t) then
					counts[view.id] += 1
				end
			end
		end
	end
	return counts
end

-- The workbench tab's name: the fixed prefix `飞书｜`, then the views you act
-- from with their counts, empty ones left out to fit Tern's 220px tab name.
local TAB_VIEWS = { "pending", "doing", "later" }

function views.tab_name(topics: { Topic }, loading: boolean, problem: string?): string
	if #topics == 0 and problem then
		return "飞书｜加载失败"
	elseif #topics == 0 and loading then
		return "飞书｜加载中…"
	end
	local counts = views.counts(topics)
	local segments = {}
	for _, id in TAB_VIEWS do
		if counts[id] > 0 then
			table.insert(segments, BY_ID[id].label .. tostring(counts[id]))
		end
	end
	return "飞书｜" .. (if #segments > 0 then table.concat(segments, "·") else "已清空")
end

return views
