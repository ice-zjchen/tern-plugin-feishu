--!strict
-- Stable control paths shared with the runtime's focus and input handling.
local schema = require("../shared/schema")

local ids = {
	DRAFT_ID = "main.body.right.reply.draft",
	COMMAND_ID = "main.body.right.reply.correction.input.field",
	QUEUE_PREFIX = "main.body.middle.queue.items.",
	-- One editor per reply target, so focus and the caret stay on that target.
	TARGET_PREFIX = "main.body.right.reply.targets.",
}

function ids.target_draft_id(target_id: string): string
	return ids.TARGET_PREFIX .. target_id .. ".draft"
end

-- The target a focus id belongs to, or nil for the topic-level editor.
function ids.target_of(control_id: string): string?
	if string.sub(control_id, 1, #ids.TARGET_PREFIX) ~= ids.TARGET_PREFIX then
		return nil
	end
	local rest = string.sub(control_id, #ids.TARGET_PREFIX + 1)
	local target = string.match(rest, "^(.*)%.draft$")
	return if target and target ~= "" then target else nil
end

function ids.field_control_id(id: string): string
	local field = schema.field(id)
	local column = "left"
	for _, group in schema.GROUPS do
		if group.id == field.group then
			column = group.column
		end
	end
	return "main.settings." .. column .. "." .. field.group .. ".body.f_" .. id .. ".wrap.c"
end

return ids
