local p = require("./primitives")
local schema = require("../shared/schema")
local views = require("../core/views")
local ui, t, line = p.ui, p.t, p.line

local settings = {}

local choice_labels = {
	thinking = { default = "默认", off = "关闭", low = "低", medium = "中", high = "高" },
	poll_minutes = { [0] = "关闭" },
}

-- The observation scope names come from one place; the chip shows the mode, not
-- the "no group selected yet" empty state that the home health line shows.
local function choice_label(field_id: string, choice: any): string
	if field_id == "chat_scope" then return views.scope_choice_label(choice) end
	local labels = choice_labels[field_id]
	return if labels and labels[choice] then labels[choice] else tostring(choice)
end

local function field_row(model: any, field: any): any
	local value = model.cfg.settings[field.id]
	local current = model.settings_cursor == field.id
	local control
	if field.kind == "switch" then
		control = ui.node("switch", { key = "c", label = field.label, hint = field.hint, on = value })
	elseif field.kind == "choice" then
		local buttons = {}
		for i, choice in field.choices do
			local label = choice_label(field.id, choice)
			table.insert(buttons, ui.button(label, { key = tostring(i), size = "sm", on = choice == value, actions = { click = "set=" .. field.id .. ":" .. tostring(i) } }))
		end
		control = ui.node("row", { key = "c", justify = "between", gap = "md", wrap = true }, {
			line(field.label, { title = field.hint }),
			ui.node("row", { key = "values", gap = "xs", wrap = true }, buttons),
		})
	else
		local editing = model.mode == "setting" and current
		control = ui.node("col", { key = "wrap", gap = "xs" }, {
			line(field.label),
			ui.node("input", {
				key = "c", text = value, cursor = if editing then model.field_cursor else nil,
				placeholder = "点击或回车编辑",
			}),
			line({ t(field.hint or "", "muted") }),
		})
	end
	return ui.node("col", { key = "f_" .. field.id, role = if current then "fl.field.current" else "fl.field" }, { control })
end

local function group(key: string, number: string, title: string, meta: string?, rows: { any }): any
	local frame: { any } = {
		ui.node("text", { key = "title", role = "fl.title", spans = { t(number, "accent strong"), " " .. title } }),
	}
	if meta then
		table.insert(frame, ui.node("text", { key = "meta", role = "fl.meta", spans = { t(meta, "muted") } }))
	end
	table.insert(frame, ui.node("col", { key = "body", role = "fl.group.body", gap = "none" }, rows))
	return ui.node("col", { key = key, role = "fl.group", gap = "none" }, frame)
end

local function rules_block(model: any): any
	local rules = model.cfg.rules or {}
	local names = {}
	for id in rules do table.insert(names, id) end
	table.sort(names, function(a, b) return tostring(rules[a].name) < tostring(rules[b].name) end)
	local rows = {}
	for _, id in names do
		local rule = rules[id]
		table.insert(rows, ui.node("row", { key = id, justify = "between", gap = "md", role = "fl.field" }, {
			line({ tostring(rule.name), t(if rule.mode == "hide" then "  不显示" else "  不参与观测", "muted") }),
			ui.button("移除", { key = "del", size = "sm", actions = { click = "rule-del=" .. id } }),
		}))
	end
	if #rows == 0 then
		table.insert(rows, line({ t("还没有会话规则。", "muted") }))
	end
	local days = tonumber(model.cfg.settings.lookback_days) or 7
	local label = if model.confirm_recluster
		then "确认：按当前规则重新聚合最近 " .. tostring(days) .. " 天"
		else "按当前规则重新聚合最近 " .. tostring(days) .. " 天议题"
	table.insert(rows, ui.node("row", { key = "recluster", justify = "between", gap = "md", role = "fl.field", wrap = true }, {
		line({ t("修改屏蔽词、免打扰或来源范围后，可重新拉取并聚合最近 " .. tostring(days) .. " 天消息（保留机器人指令与更早历史）。", "muted") }),
		ui.button(label, {
			key = "recluster-btn", size = "sm", on = model.confirm_recluster == true,
			actions = { click = "recluster-recent" },
		}),
	}))
	return group("rules", "6", "会话规则", tostring(#names) .. " 条", rows)
end

function settings.render(model: any): any
	local columns: { [string]: { any } } = { left = {}, right = {} }
	for _, def in schema.GROUPS do
		local rows = {}
		for _, field in schema.FIELDS do
			if field.group == def.id then
				table.insert(rows, field_row(model, field))
			end
		end
		table.insert(columns[def.column], group(def.id, def.number, def.title, nil, rows))
	end
	table.insert(columns.right, rules_block(model))
	return ui.node("row", { key = "settings", role = "fl.settings", wrap = true, align = "start" }, {
		ui.node("col", { key = "left", role = "fl.settings.column", gap = "none" }, columns.left),
		ui.node("col", { key = "right", role = "fl.settings.column", gap = "none" }, columns.right),
	})
end

return settings
