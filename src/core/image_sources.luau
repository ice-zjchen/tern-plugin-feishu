--!strict
-- Choose existing image resources, not inferred image contents. A topic may
-- span several chats; selecting a chat limits evidence to that bucket.
local markup = require("../shared/markup")
local context = require("./context")
local sources = {}

export type Entry = {
	source_message_id: string,
	chat_id: string,
	file_key: string,
	selected: boolean,
	status: string,
}

local function refers_to_image(task: string): boolean
	return string.find(task, "截图", 1, true) ~= nil or string.find(task, "上图", 1, true) ~= nil
		or string.find(string.lower(task), "screenshot", 1, true) ~= nil
end

-- `chat_id` restricts the scan to one target chat (per-target drafting/citation);
-- otherwise the whole topic is considered. Selection follows the task's explicit
-- locators, else the trigger messages, else the newest picture when the user
-- merely says "the screenshot".
function sources.describe(topic: any, chat_id: string?, task: string?): { Entry }
	local wanted = task or ""
	local result: { Entry } = {}
	local seen: { [string]: boolean } = {}
	local latest: Entry? = nil
	local latest_time: string? = nil
	local selected_explicit = false
	for _, bucket in context.buckets(topic) do
		if chat_id == nil or bucket.chat_id == chat_id then
			local triggers: { [string]: boolean } = {}
			local any_trigger = false
			for _, id in bucket.trigger_ids or {} do
				if type(id) == "string" then
					triggers[id], any_trigger = true, true
				end
			end
			local messages = if type(bucket.messages) == "table" then bucket.messages else {}
			local newest = context.latest_id(bucket)
			for _, message in messages do
				if type(message) == "table" and type(message.id) == "string" and message.deleted ~= true then
					local id = message.id :: string
					for _, key in markup.images(tostring(message.content or ""), math.huge) do
						local identity = bucket.chat_id .. "\0" .. id .. "\0" .. key
						if not seen[identity] then
							seen[identity] = true
							local explicit = context.has_locator(wanted, id) or context.has_locator(wanted, key)
							selected_explicit = selected_explicit or explicit
							local trigger = triggers[id] or (not any_trigger and id == newest)
							local entry: Entry = {
								source_message_id = id,
								chat_id = bucket.chat_id,
								file_key = key,
								selected = trigger or explicit,
								status = "uninspected",
							}
							table.insert(result, entry)
							local time = tostring(message.time or "")
							if not latest or time >= (latest_time or "") then
								latest, latest_time = entry, time
							end
						end
					end
				end
			end
		end
	end
	local chosen = latest
	if refers_to_image(wanted) and not selected_explicit and chosen then
		chosen.selected = true
	end
	return result
end

return sources
