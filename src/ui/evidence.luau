--!strict
-- Pure ordering and windowing for the evidence pane. The pane must always show
-- the newest messages first by their own source time — never by bucket append
-- order — and cap an inline preview without losing anything: the full overlay
-- renders the same entries unwindowed. No Tern dependency, so this is testable.
local evidence = {}

export type Entry = {
	message: any,
	chat: string,
	chat_id: string,
	id: string,
	time: string,
	link: string?,
}

local function chat_name(bucket: any): string
	local name = bucket.chat_name
	if type(name) == "string" and name ~= "" then return name end
	return tostring(bucket.chat_id or "会话")
end

-- Chats newest first, then a stable chat_id order so equal times stay
-- deterministic. v4 migration guarantees every topic has buckets.
function evidence.buckets(topic: any): { any }
	local list = {}
	for _, bucket in topic.buckets or {} do table.insert(list, bucket) end
	table.sort(list, function(a, b)
		local ta, tb = tostring(a.latest_time or ""), tostring(b.latest_time or "")
		if ta ~= tb then return ta > tb end
		return tostring(a.chat_id or "") < tostring(b.chat_id or "")
	end)
	return list
end

-- Chronological order; the last element wins equal times by smallest message id.
local function by_time(a: Entry, b: Entry): boolean
	if a.time ~= b.time then return a.time < b.time end
	if a.id ~= b.id then return a.id > b.id end
	return a.chat_id > b.chat_id
end

function evidence.key(chat_id: string, id: string): string
	return chat_id .. "\0" .. id
end

-- Every cached message of the topic, oldest first across chats. A message that
-- somehow appears twice (same chat and id) is kept once.
function evidence.entries(topic: any): { Entry }
	local out: { Entry } = {}
	local seen: { [string]: boolean } = {}
	for _, bucket in evidence.buckets(topic) do
		local chat_id = tostring(bucket.chat_id or "")
		for _, message in bucket.messages or {} do
			local id = tostring(message.id or "")
			local key = evidence.key(chat_id, id)
			if not seen[key] then
				seen[key] = true
				table.insert(out, {
					message = message,
					chat = chat_name(bucket),
					chat_id = chat_id,
					id = id,
					time = tostring(message.time or ""),
					link = message.link,
				})
			end
		end
	end
	table.sort(out, by_time)
	return out
end

-- The newest `limit` entries, still oldest first. A cap keeps the latest
-- evidence visible and reads chronologically instead of reversing the history.
function evidence.window(entries: { Entry }, limit: number): { Entry }
	if limit <= 0 then return {} end
	if #entries <= limit then return entries end
	return table.move(entries, #entries - limit + 1, #entries, 1, {})
end

-- The single newest message by source time, independent of append order.
function evidence.latest(entries: { Entry }): Entry?
	return entries[#entries]
end

return evidence
