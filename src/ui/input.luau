-- UI event decoding only: stable control paths become domain intents. Editing
-- and state transitions belong to core/update, never to DOM callbacks.
local ids = require("./ids")
local schema = require("../shared/schema")
local views = require("../core/views")
local keymap = require("../shared/keymap")

local input = {}

-- Actions the observation surface may emit. Everything else (reply, task,
-- archive, mute, split, merge, triage, command) has neither rendering nor a key.
local VISIBLE_ACTIONS: { [string]: boolean } = {
	refresh = true, ["load-more"] = true, settings = true, filter = true,
	["thread-view"] = true, ["open-chat"] = true, ["open-evidence"] = true,
	related = true, ["open-thread"] = true, ["close-thread"] = true, back = true,
	-- Settings page controls (choice chips and legacy conversation-rule removal).
	set = true, ["rule-del"] = true,
}

local function cycle_filter(model: any): string?
	local list = views.FILTERS
	local at = 1
	for i, def in list do
		if def.id == (model.filter or "all") then at = i end
	end
	return list[at % #list + 1].id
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
		if VISIBLE_ACTIONS[ev.act] then return { type = "action", name = ev.act, value = ev.value } end
		return nil
	elseif (ev.ev == "select" or ev.ev == "activate") and type(ev.item) == "string" then
		if string.sub(ev.item, 1, #ids.QUEUE_PREFIX) ~= ids.QUEUE_PREFIX then return nil end
		-- Activating reads the topic in place; it never jumps out to Feishu.
		return { type = "select", id = string.sub(ev.item, #ids.QUEUE_PREFIX + 1), open = false }
	elseif ev.ev == "change" and type(ev.id) == "string" then
		local id = string.match(ev.id, "%.f_([%w_]+)%.c$")
		if id and schema.known(id) then return { type = "setting", setting = id, value = ev.value == true } end
	elseif ev.ev == "focus" and type(ev.id) == "string" then
		local setting = string.match(ev.id, "%.f_([%w_]+)%.wrap%.c$")
		if setting and schema.known(setting) then return { type = "focus", mode = "setting", setting = setting } end
	end
	return nil
end

function input.key(model: any, key: any): any
	if model.dialog then return if key.name == "escape" then { type = "action", name = "close-thread" } else nil end
	if model.mode then return { type = "field-key", key = key } end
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
	if key.name == "escape" and model.reading then return { type = "action", name = "back" }
	elseif key.name == "down" or k == "j" then return { type = "move", direction = 1 }
	elseif key.name == "up" or k == "k" then return { type = "move", direction = -1 }
	elseif k == "q" then
		local filter = cycle_filter(model)
		if filter then return { type = "action", name = "filter", value = filter } end
	elseif k == "t" then
		return { type = "action", name = "thread-view", value = if model.thread_view == "timeline" then "chat" else "timeline" }
	end
	local action: string?, value: string? = nil, nil
	if k then action, value = keymap.action(k) end
	if not action and key.name then action, value = keymap.action(key.name) end
	return if action then { type = "action", name = action, value = value } else nil
end

return input
