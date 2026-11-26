--!strict
-- One catalogue for the observation surface's shortcuts and dock hints. Only
-- browsing (shelves, source filters, evidence view), refresh and settings
-- survive: there is no key that replies, starts a task, archives, mutes, splits,
-- merges or triages.
local keymap = {}

export type Binding = { key: string, action: string, value: string?, hint: string?, narrow: boolean? }
local bindings: { Binding } = {
	{ key = "q", action = "filter", hint = "筛选", narrow = true },
	{ key = "s", action = "shelf", hint = "切换列表", narrow = true },
	{ key = "t", action = "thread-view", hint = "按群/时间线", narrow = true },
	{ key = "m", action = "load-more", hint = "加载更早" },
	{ key = "R", action = "refresh", hint = "刷新" },
	{ key = "f5", action = "refresh" },
	{ key = ",", action = "settings", hint = "设置" },
}
local actions: { [string]: Binding } = {}
for _, binding in bindings do actions[binding.key] = binding end

function keymap.action(key: string): (string?, string?)
	local binding = actions[key]
	return if binding then binding.action else nil, if binding then binding.value else nil
end

function keymap.hints(page: string?, narrow: boolean): { string }
	if page == "settings" then return { "j/k 上下", "空格 切换", "←/→ 换值", "Esc 返回" } end
	local hints = { "j/k 上下" }
	for _, binding in bindings do
		if binding.hint and (not narrow or binding.narrow == true) then
			table.insert(hints, binding.key .. " " .. binding.hint)
		end
	end
	return hints
end

return keymap
