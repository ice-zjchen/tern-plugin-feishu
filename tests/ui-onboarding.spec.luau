--!strict
-- First-open consent: the panel's buttons decode into the real domain events,
-- confirmation applies scope + whitelist + lookback atomically before the first
-- read, and skipping selects an explicit empty whitelist (never "all groups").
local t = require("./t")
local schema = require("../src/shared/schema")
local snapshot = require("../src/core/snapshot")
local views = require("../src/core/views")
local update = require("../src/core/update")
local input = require("../src/ui/input")

local function cfg(over: { [string]: any }?): any
	local settings: { [string]: any } = {}
	for _, field in schema.FIELDS do
		settings[field.id] = field.default
	end
	settings.agent_enabled = false
	settings.background = false
	for k, v in over or {} do settings[k] = v end
	return { settings = settings, rules = {}, stars = {}, now = 1793527200, visible = true }
end

local function fresh(over: { [string]: any }?): any
	local m: any = snapshot.empty(cfg())
	m.me = "ou_me"
	m.cfg.settings.chat_scope = "mentions_only"
	m.cfg.settings.chat_whitelist = ""
	m.cfg.settings.lookback_days = 2
	for k, v in over or {} do m.cfg.settings[k] = v end
	return m
end

local function fetch_of(effects: { any }): any?
	for _, effect in effects do
		if effect.type == "fetch" then return effect end
	end
	return nil
end

t.test("the onboarding panel's confirm carries the chosen scope, whitelist and lookback", function()
	local m = fresh({ chat_scope = "whitelist", chat_whitelist = "发布群,测试群", lookback_days = 7 })
	local event = input.event(m, { ev = "action", act = "complete-onboarding" })
	t.eq(event.type, "complete-onboarding")
	t.eq(event.chat_scope, "whitelist")
	t.eq(event.chat_whitelist, "发布群,测试群")
	t.eq(event.lookback_days, 7)

	local effects = update.apply(m, event)
	t.eq(m.onboarding_done, true)
	t.eq(m.cfg.settings.chat_scope, "whitelist")
	t.eq(m.cfg.settings.chat_whitelist, "发布群,测试群")
	t.eq(m.cfg.settings.lookback_days, 7)
	t.eq(views.needs_onboarding(m), false)
	local fetch = fetch_of(effects)
	t.eq(fetch ~= nil, true)
	t.eq(fetch.identity_only, false)
	t.eq(fetch.settings.lookback_days, 7)
end)

t.test("skipping selects an explicit empty whitelist, not all groups", function()
	local m = fresh()
	local event = input.event(m, { ev = "action", act = "skip-onboarding" })
	t.eq(event.type, "skip-onboarding")
	local effects = update.apply(m, event)
	t.eq(m.onboarding_done, true)
	t.eq(m.cfg.settings.chat_scope, "whitelist")
	t.eq(m.cfg.settings.chat_whitelist, "")
	t.eq(views.scope_label(m.cfg.settings.chat_scope, m.cfg.settings.chat_whitelist), "尚未选择观测群")
	local fetch = fetch_of(effects)
	t.eq(fetch ~= nil, true)
	t.eq(fetch.identity_only, false)
	t.eq(fetch.settings.chat_whitelist, "")
end)

t.test("the start-of-observation chips step the real lookback setting", function()
	local m = fresh()
	local event = input.event(m, { ev = "action", act = "set", value = "lookback_days:4" })
	t.eq(event.type, "action")
	t.eq(event.name, "set")
	update.apply(m, event)
	t.eq(m.cfg.settings.lookback_days, 7)
	-- The 指定会话 chip uses the schema's choice index, not the panel's own order.
	local scope = input.event(m, { ev = "action", act = "set", value = "chat_scope:4" })
	update.apply(m, scope)
	t.eq(m.cfg.settings.chat_scope, "whitelist")
end)

t.test("without the marker even a whitelist edit and an existing topic stay unobserved", function()
	local m = fresh({ chat_scope = "whitelist", chat_whitelist = "发布群" })
	m.loaded = true
	t.eq(views.needs_onboarding(m), true)
	local effects = update.apply(m, { type = "setting", setting = "chat_whitelist", value = "发布群,测试群" })
	t.eq(views.needs_onboarding(m), true)
	-- A settings edit may already schedule a read elsewhere, but the consent
	-- predicate itself must remain true until the explicit marker is written.
	t.eq(m.onboarding_done, false)
	for _, effect in effects do
		if effect.type == "fetch" then t.eq(effect.identity_only, true) end
	end
end)

t.done()
