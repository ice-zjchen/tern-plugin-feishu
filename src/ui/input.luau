-- UI event decoding only: stable control paths become domain intents. Editing
-- and state transitions belong to core/update, never to DOM callbacks.
local schema = require("../shared/schema")
local views = require("../core/views")
local keymap = require("../shared/keymap")

local input = {}

-- Actions the observation surface may emit. Everything else (reply, task,
-- archive, mute, split, merge, triage, command) has neither rendering nor a key.
local VISIBLE_ACTIONS: { [string]: boolean } = {
	refresh = true, ["load-more"] = true, settings = true, filter = true, category = true, shelf = true,
	["toggle-sources"] = true,
	["toggle-health"] = true, ["reopen-review"] = true,
	["review-reread"] = true, ["review-pick"] = true, ["review-correct"] = true, ["review-cancel"] = true,
	["review-more"] = true, ["review-open"] = true,
	["retry-quarantined"] = true,
	["queue-page"] = true,
	["thread-view"] = true, ["open-chat"] = true, ["open-evidence"] = true,
	related = true, ["open-thread"] = true, ["close-thread"] = true, ["close-more"] = true, back = true,
	-- Settings page controls (choice chips, manual recluster and legacy rule removal).
	set = true, ["rule-del"] = true, ["recluster-recent"] = true,
}

-- Bookmark actions carry the topic id verbatim, either as a row cell's `item`
-- or as a normal button's action `value`. They never need a selection: starring
-- another row leaves the current topic and its read checkpoint alone.
local ROW_ACTIONS: { [string]: boolean } = {
	follow = true, more = true, ["shelve-until"] = true, ["shelve-always"] = true, restore = true,
}

-- Shelf ids in display order, for the keyboard cycle. Storage stays in core.
local SHELVES = { "all", "following", "shelved", "history" }

local function cycle_filter(model: any): string?
	local list = views.FILTERS
	local at = 1
	for i, def in list do
		if def.id == (model.filter or "all") then at = i end
	end
	return list[at % #list + 1].id
end

local function cycle_shelf(model: any): string?
	local at = 1
	for i, id in SHELVES do
		if id == (model.shelf or "all") then at = i end
	end
	return SHELVES[at % #SHELVES + 1]
end

-- A row cell names its topic in `item`; a normal button encodes it in the
-- action's `value`. Both are topic ids verbatim: migrated ids are not required
-- to be bridge-safe, and the reducer validates the topic before changing it.
local function row_id(ev: any): string?
	if type(ev.item) == "string" and ev.item ~= "" then return ev.item end
	if type(ev.value) == "string" and ev.value ~= "" then return ev.value end
	return nil
end

-- The overlay is modal, but evidence links and the evidence view switch stay
-- usable inside it. Everything that could change a topic is blocked.
local DIALOG_ACTIONS: { [string]: boolean } = {
	["close-thread"] = true, ["open-chat"] = true, ["open-evidence"] = true,
	["thread-view"] = true, related = true,
}

function input.event(model: any, ev: any): any
	if model.dialog then
		if ev.ev == "action" and DIALOG_ACTIONS[ev.act] then
			return { type = "action", name = ev.act, value = ev.value }
		end
		return nil
	end
	if ev.ev == "action" and type(ev.act) == "string" then
		if ev.act == "move" then return { type = "move", direction = if ev.value == "-1" then -1 else 1 } end
		-- A row's label button selects in place; the star is its own control.
		if ev.act == "select" then
			if type(ev.value) ~= "string" or ev.value == "" then return nil end
			return { type = "select", id = ev.value, open = false }
		end
		if ROW_ACTIONS[ev.act] then
			local id = row_id(ev)
			if not id then return nil end
			return { type = "action", name = ev.act, value = id }
		end
		-- Onboarding confirmation is a plain domain event, not an action: it must
		-- apply scope, whitelist and lookback atomically before the first read.
		if ev.act == "complete-onboarding" then
			local settings = model.cfg.settings or {}
			return { type = "complete-onboarding", chat_scope = settings.chat_scope,
				chat_whitelist = settings.chat_whitelist, lookback_days = settings.lookback_days }
		end
		if ev.act == "skip-onboarding" then return { type = "skip-onboarding" } end
		if ev.act == "clear-auth-pause" and model.cluster_auth_paused then return { type = "clear-auth-pause" } end
		if VISIBLE_ACTIONS[ev.act] then return { type = "action", name = ev.act, value = ev.value } end
		return nil
	elseif ev.ev == "select" or ev.ev == "activate" then
		if type(ev.item) ~= "string" or ev.item == "" then return nil end
		-- Activating reads the topic in place; it never jumps out to Feishu. Row
		-- labels are the surface's only selection source.
		return { type = "select", id = ev.item, open = false }
	elseif ev.ev == "change" and type(ev.id) == "string" then
		local id = string.match(ev.id, "%.f_([%w_]+)%.c$")
		if id and schema.known(id) then return { type = "setting", setting = id, value = ev.value == true } end
	elseif ev.ev == "focus" and type(ev.id) == "string" then
		local setting = string.match(ev.id, "%.f_([%w_]+)%.wrap%.c$")
		if setting and schema.known(setting) then return { type = "focus", mode = "setting", setting = setting } end
	end
	return nil
end

function input.key(model: any, key: any, inspector: boolean?): any
	if model.dialog then
		if key.name == "escape" then return { type = "action", name = "close-thread" } end
		if (key.text or key.name) ~= "t" then return nil end
	end
	if model.mode then return { type = "field-key", key = key } end
	if model.review_pick and key.name == "escape" then
		return { type = "action", name = "review-cancel" }
	end
	if key.ctrl or key.meta or key.alt then return nil end
	local k = key.text or key.name
	if model.page == "settings" then
		if key.name == "escape" or k == "," then return { type = "settings-close" }
		elseif key.name == "down" or k == "j" then return { type = "settings-move", direction = 1 }
		elseif key.name == "up" or k == "k" then return { type = "settings-move", direction = -1 }
		elseif key.name == "enter" or key.name == "space" then return { type = "settings-activate" }
		elseif key.name == "right" or k == "l" then return { type = "settings-activate", direction = 1 }
		elseif key.name == "left" or k == "h" then return { type = "settings-activate", direction = -1 } end
		return nil
	end
	if key.name == "escape" then
		if model.sources_open then return { type = "action", name = "toggle-sources" } end
		if model.more_for then return { type = "action", name = "close-more" } end
		if model.reading then return { type = "action", name = "back" } end
		return nil
	end
	-- Deliberate keyboard moves read the topic on a phone as well as a desktop.
	-- A reader's previous/next buttons leave `read` unset, so they stay in place.
	if key.name == "down" or k == "j" then return { type = "move", direction = 1, read = true }
	elseif key.name == "up" or k == "k" then return { type = "move", direction = -1, read = true }
	elseif k == "q" then
		local filter = cycle_filter(model)
		if filter then return { type = "action", name = "filter", value = filter } end
	elseif k == "s" then
		local shelf = cycle_shelf(model)
		if shelf then return { type = "action", name = "shelf", value = shelf } end
	elseif k == "t" then
		if not model.dialog and inspector == false then return { type = "action", name = "open-thread" } end
		return { type = "action", name = "thread-view", value = if model.thread_view == "timeline" then "chat" else "timeline" }
	end
	local action: string?, value: string? = nil, nil
	if k then action, value = keymap.action(k) end
	if not action and key.name then action, value = keymap.action(key.name) end
	return if action then { type = "action", name = action, value = value } else nil
end

return input
