-- External refresh work only. Every input table is copied before requests start;
-- callbacks return events and never mutate the live workbench model. Chat
-- history advances in per-page transactions; search supplements never advance a
-- watermark and never touch bot authorization receipts.

local lark = require("../services/lark")
local chunker = require("../core/chunker")
local cluster = require("../core/cluster")
local markup = require("../shared/markup")
local time = require("../shared/time")

local fetch = {}

local SEARCH_PAGE_SIZE = 50

local function append_error(before: string?, err: string?): string?
	if not err or err == "" then return before end
	if not before or before == "" then return err end
	for line in string.gmatch(before, "[^\n]+") do
		if line == err then return before end
	end
	return before .. "\n" .. err
end

-- Feishu Restricted Mode (保密群) permanently forbids reading messages via OpenAPI.
-- Treat it as a per-source stopped restriction instead of a global fetch failure.
local function is_restricted_chat_error(err: string?): boolean
	if type(err) ~= "string" then return false end
	local lower = string.lower(err)
	return string.find(lower, "restricted mode", 1, true) ~= nil
		or string.find(lower, "chat type is not supported", 1, true) ~= nil
end

local function sender_of(message: any): any
	return if type(message) == "table" and type(message.sender) == "table" then message.sender else {}
end

local function sender_type_of(message: any): string
	local sender = sender_of(message)
	if sender.sender_type == "bot" or sender.sender_type == "app" or sender.id_type == "app_id" then
		return "bot"
	elseif sender.sender_type == "user" then
		return "user"
	end
	return "unknown"
end

local function mentions_me(message: any, me: string?): boolean
	if not me or type(message) ~= "table" or type(message.mentions) ~= "table" then
		return false
	end
	for _, mention in message.mentions do
		if type(mention) == "table" and mention.id == me then
			return true
		end
	end
	return false
end

-- The CLI returns thread roots only and expands replies inline. Replies are real
-- evidence: flatten them with the root's message id, and remember every thread
-- whose expansion was truncated or failed so it can be completed before the
-- history interval counts as covered.
local function flatten(messages: { any }, incomplete: { any }): { any }
	local out: { any } = {}
	for _, host in messages do
		if type(host) == "table" and type(host.message_id) == "string" then
			table.insert(out, host)
			local root_id = if type(host.root_id) == "string" and host.root_id ~= "" then host.root_id else host.message_id
			if type(host.thread_replies) == "table" then
				for _, reply in host.thread_replies do
					if type(reply) == "table" and type(reply.message_id) == "string" then
						local copy = table.clone(reply)
						copy.root_id = root_id
						if copy.chat_id == nil then copy.chat_id = host.chat_id end
						table.insert(out, copy)
					end
				end
			end
			if host.thread_has_more == true or host.thread_replies_error == true then
				table.insert(incomplete, {
					thread_id = if type(host.thread_id) == "string" and host.thread_id ~= "" then host.thread_id else nil,
					root_id = root_id,
					chat_id = host.chat_id,
				})
			end
		end
	end
	return out
end

-- Reads every remaining reply of the flagged threads before the page is
-- committed. Any failure keeps the chat at its old boundary.
local function complete_threads(list: { any }, callback: ({ any }?, string?) -> ())
	local extra: { any } = {}
	local index = 1
	local function next_thread()
		if index > #list then
			callback(extra, nil)
			return
		end
		local item = list[index]
		index += 1
		if type(item.thread_id) ~= "string" then
			callback(extra, "话题回复无法补全（缺少 thread_id），未推进历史边界。")
			return
		end
		local token: string? = nil
		local used: { [string]: boolean } = {}
		local function page()
			lark.thread_messages({ thread_id = item.thread_id, token = token, page_size = 50 }, function(data, err)
				if err then
					callback(extra, err)
					return
				end
				for _, reply in data.messages do
					if type(reply) == "table" and type(reply.message_id) == "string" then
						local copy = table.clone(reply)
						copy.root_id = item.root_id
						if copy.chat_id == nil then copy.chat_id = item.chat_id end
						table.insert(extra, copy)
					end
				end
				if data.has_more then
					token = data.page_token
					if not token then
						callback(extra, "话题回复分页游标缺失，未推进历史边界。")
						return
					end
					if used[token] then
						callback(extra, "话题回复分页游标重复，未推进历史边界。")
						return
					end
					used[token] = true
					page()
				else
					next_thread()
				end
			end)
		end
		page()
	end
	next_thread()
end

function fetch.run(request: any, done: (any) -> ())
	local settings = request.settings or {}
	local more = request.more == true
	local now = os.time()
	local lookback = math.max(1, tonumber(settings.lookback_days) or 2) * 86400
	local scope = settings.chat_scope or "mentions_only"
	local cursors: { [string]: any } = {}
	for key, cursor in request.cursors or {} do
		cursors[key] = table.clone(cursor)
	end
	local watermarks: { [string]: any } = {}
	for key, value in request.chat_watermarks or {} do
		watermarks[key] = value
	end
	local first_starts: { [string]: string } = {}
	for chat_id, coverage in request.source_coverage or {} do
		if coverage.start and not watermarks[chat_id] then first_starts[chat_id] = coverage.start end
	end
	local seen: { [string]: any } = {}
	for key in request.seen or {} do
		seen[key] = true
	end
	local members: { [string]: string } = {}
	for id, cluster_id in request.pending_members or {} do
		members[id] = cluster_id
	end
	local collected: { [string]: boolean } = {}
	local rotation: string? = if scope == "all_unmuted" and type(request.chat_rotation) == "string"
		then request.chat_rotation else nil
	local error_text: string? = request.error
	local me = request.me
	local rules = request.rules or {}
	local generation = request.cluster_gen or 0

	local function cfg(): any
		return { rules = rules, settings = settings, stars = request.stars or {}, now = now }
	end

	local function whitelist(): { string }
		local tokens: { string } = {}
		-- Normalize by plain sequence first: a UTF-8 full-width comma inside a
		-- character class would split arbitrary Chinese names at shared bytes.
		local text = string.gsub(tostring(settings.chat_whitelist or ""), "，", ",")
		for token in string.gmatch(text, "[^,%s]+") do
			table.insert(tokens, string.lower(token))
		end
		return tokens
	end
	local allowed_tokens = whitelist()

	local function whitelisted(chat_id: string, name: string): boolean
		if #allowed_tokens == 0 then
			return false
		end
		local lower_name = string.lower(name)
		for _, token in allowed_tokens do
			if token == string.lower(chat_id) or string.find(lower_name, token, 1, true) then
				return true
			end
		end
		return false
	end

	local function allowed_chat(chat_id: string, name: string, chat_type: string): boolean
		if chat_type == "p2p" and not settings.source_dm then
			return false
		end
		if cluster.hidden(cfg(), chat_id, name) then
			return false
		end
		if scope == "whitelist" and not whitelisted(chat_id, name) then
			return false
		end
		return true
	end

	local function keep(message: any): boolean
		if type(message) ~= "table" or type(message.message_id) ~= "string" or message.message_id == "" then
			return false
		end
		if seen[message.message_id] or collected[message.message_id] or members[message.message_id] then
			return false
		end
		if settings.hide_bots and sender_type_of(message) == "bot" then
			return false
		end
		-- `--is-at-me` also matches @all; only an actual mention of this open_id
		-- proves a personal mention.
		local direct = mentions_me(message, me)
		if scope == "mentions_only" and not direct then return false end
		if settings.hide_atall and not direct and markup.mentions_all(tostring(message.content or "")) then
			return false
		end
		return true
	end

	local function remember(deltas: { any })
		for _, delta in deltas do
			for _, message in delta.messages do
				collected[message.id] = true
				members[message.id] = delta.cluster_id
			end
		end
	end

	local function pull_chat(chat: any, next: () -> ())
		local finish = now
		local boundary = watermarks[chat.chat_id]
		local at = if type(boundary) == "string" then time.parse_iso(boundary) else nil
		local first = first_starts[chat.chat_id]
		local start = if at then at - 1 else (first and time.parse_iso(first)) or now - lookback
		local start_iso = time.iso_utc(start)
		local function page_event(pending: { any }, watermark: string?, final: boolean, err: string?, stopped: boolean?, restricted: boolean?): any
			return {
				type = "fetch-page", gen = request.gen, chat_id = chat.chat_id, chat_name = chat.chat_name,
				chat_type = chat.chat_type, start = start_iso, stopped = stopped == true, restricted = restricted == true,
				pending = pending, watermark = watermark, final = final, error = err,
			}
		end
		local token: string? = nil
		local used: { [string]: boolean } = {}
		local function page()
			lark.chat_messages({ chat_id = chat.chat_id, start = start, finish = finish, token = token, page_size = 50 }, function(data, err)
				if err then
					if is_restricted_chat_error(err) then
						done(page_event({}, nil, true, "保密群（飞书禁止接口读取消息）", true, true))
						next()
						return
					end
					error_text = append_error(error_text, err)
					done(page_event({}, nil, true, err))
					next()
					return
				end
				local incomplete: { any } = {}
				local raw = flatten(data.messages, incomplete)
				local function commit(extra: { any }?, extra_err: string?)
					if extra then
						for _, message in extra do
							table.insert(raw, message)
						end
					end
					local fresh = {}
					for _, message in raw do
						if keep(message) then
							table.insert(fresh, message)
						end
					end
					local meta: chunker.IngestMeta = {
						chat_id = chat.chat_id, chat_name = chat.chat_name, chat_type = chat.chat_type,
						me = me, mention = false, generation = generation,
					}
					local deltas = chunker.clusters(fresh, meta, nil, members)
					remember(deltas)
					if extra_err then
						error_text = append_error(error_text, extra_err)
						done(page_event(deltas, nil, true, extra_err))
						next()
						return
					end
					if not data.has_more then
						done(page_event(deltas, time.iso_utc(finish), true, nil))
						next()
						return
					end
					done(page_event(deltas, nil, false, nil))
					if not data.page_token then
						error_text = append_error(error_text, "分页游标缺失，未推进历史边界。")
						done(page_event({}, nil, true, "分页游标缺失，未推进历史边界。"))
						next()
						return
					end
					if used[data.page_token] then
						error_text = append_error(error_text, "分页游标重复，未推进历史边界。")
						done(page_event({}, nil, true, "分页游标重复，未推进历史边界。"))
						next()
						return
					end
					used[data.page_token] = true
					token = data.page_token
					page()
				end
				if #incomplete > 0 then
					complete_threads(incomplete, commit)
				else
					commit(nil, nil)
				end
			end)
		end
		page()
	end

	local function run_search(next: () -> ())
		local sources: { any } = {}
		local function add(filters: { string })
			local key = table.concat(filters, " ") .. "|" .. tostring(settings.lookback_days)
			local cursor = cursors[key]
			if not more or (cursor and cursor.token) then
				table.insert(sources, { filters = filters, key = key })
			end
		end
		if scope == "mentions_only" or settings.source_mention or not settings.hide_atall then
			add({ "--is-at-me" })
		end
		if scope ~= "mentions_only" and settings.source_dm then
			add({ "--chat-type", "p2p" })
		end
		local stars = {}
		for _, star in request.stars or {} do
			table.insert(stars, star.id)
		end
		if scope ~= "mentions_only" and #stars > 0 and settings.source_star then
			add({ "--sender", table.concat(stars, ",") })
		end
		if #sources == 0 then
			next()
			return
		end
		-- all_unmuted and hide_muted require a mute check for search hits too.
		-- Missing preferences fail closed: the chat is ignored for this batch.
		local muted_filter = scope == "all_unmuted" or settings.hide_muted == true
		local waiting = #sources
		local function done_source()
			waiting -= 1
			if waiting == 0 then next() end
		end
		for _, source in sources do
			local previous = cursors[source.key]
			local since = if more then previous.since else now - lookback
			lark.search({ filters = source.filters, since = since, token = if more then previous.token else nil }, function(data, err)
				if err then
					error_text = append_error(error_text, err)
					if more then
						cursors[source.key] = nil
					end
					done({ type = "fetch-search", gen = request.gen, pending = {}, error = err })
					done_source()
					return
				end
				local incomplete: { any } = {}
				local raw = flatten(data.messages, incomplete)
				local function update_cursor(extra_err: string?)
					local next_page = data.has_more and data.page_token ~= (previous and previous.token)
					if more then
						cursors[source.key] = if next_page then { token = data.page_token, since = since, paged = true } else { exhausted = true }
					elseif not (previous and (previous.paged or previous.exhausted)) then
						cursors[source.key] = if next_page then { token = data.page_token, since = since } else nil
					end
					if extra_err then
						error_text = append_error(error_text, extra_err)
					end
					done_source()
				end
				local function build(prefs: any, blocked: { [string]: boolean })
					local groups: { [string]: any } = {}
					local order: { string } = {}
					for _, message in raw do
						local chat_id = tostring(message.chat_id or "")
						if chat_id ~= "" and not blocked[chat_id] then
							local chat_name = tostring(message.chat_name or chat_id)
							local chat_type = if message.chat_type == "p2p" then "p2p" else "group"
							if allowed_chat(chat_id, chat_name, chat_type) and keep(message) then
								local pref = type(prefs) == "table" and prefs[chat_id] or nil
								local direct = mentions_me(message, me)
								local attenuated = muted_filter and pref and pref.is_mute_at_all and not direct
									and markup.mentions_all(tostring(message.content or ""))
								if not attenuated then
									local group = groups[chat_id]
									if not group then
										group = { chat_name = chat_name, chat_type = chat_type, messages = {} }
										groups[chat_id] = group
										table.insert(order, chat_id)
									end
									table.insert(group.messages, message)
								end
							end
						end
					end
					local pending: { any } = {}
					for _, chat_id in order do
						local group = groups[chat_id]
						local meta: chunker.IngestMeta = {
							chat_id = chat_id, chat_name = group.chat_name, chat_type = group.chat_type,
							me = me, mention = false, generation = generation,
						}
						local deltas = chunker.clusters(group.messages, meta, nil, members)
						remember(deltas)
						for _, delta in deltas do
							table.insert(pending, delta)
						end
					end
					if #pending > 0 then
						done({ type = "fetch-search", gen = request.gen, pending = pending, error = nil })
					end
				end
				local function commit()
					-- Chat-level preflight happens before thread completion and before
					-- any pending message is emitted.
					local chats: { [string]: any } = {}
					local order: { string } = {}
					for _, message in raw do
						local chat_id = tostring(message.chat_id or "")
						if chat_id ~= "" then
							local chat_name = tostring(message.chat_name or chat_id)
							local chat_type = if message.chat_type == "p2p" then "p2p" else "group"
							if allowed_chat(chat_id, chat_name, chat_type) and not chats[chat_id] then
								chats[chat_id] = { chat_type = chat_type }
								table.insert(order, chat_id)
							end
						end
					end
					local need: { string } = {}
					if muted_filter then
						for _, chat_id in order do
							if chats[chat_id].chat_type ~= "p2p" then
								table.insert(need, chat_id)
							end
						end
					end
					local missing_reported = false
					local function finalize(found: any, pref_err: string?)
						local blocked: { [string]: boolean } = {}
						if muted_filter then
							for _, chat_id in need do
								local pref = type(found) == "table" and found[chat_id] or nil
								if not pref then
									blocked[chat_id] = true
									if not missing_reported then
										missing_reported = true
										error_text = append_error(error_text, "部分群免打扰设置无法读取，已暂时忽略这些群的新消息。")
									end
								elseif pref.is_muted == true then
									blocked[chat_id] = true
								end
							end
						end
						if pref_err then
							error_text = append_error(error_text, pref_err)
						end
						local again: { any } = {}
						for _, item in incomplete do
							local chat_id = tostring(item.chat_id or "")
							if not blocked[chat_id] and chats[chat_id] then
								table.insert(again, item)
							end
						end
						local function finish_threads(extra: { any }?, thread_err: string?)
							if extra then
								for _, message in extra do
									table.insert(raw, message)
								end
							end
							build(found or {}, blocked)
							update_cursor(thread_err)
						end
						if #again > 0 then
							complete_threads(again, finish_threads)
						else
							finish_threads(nil, nil)
						end
					end
					if #need > 0 then
						lark.chat_settings(need, finalize)
					else
						finalize({}, nil)
					end
				end
				commit()
			end)
		end
	end

	local function finish()
		done({
			type = "fetched", gen = request.gen, cursors = cursors, rotation = { token = rotation },
			me = me, error = error_text, more = more,
		})
	end

	-- Before consent (or after skipping), identity is the only permitted read.
	if request.identity_only or (scope == "whitelist" and #allowed_tokens == 0) then
		lark.whoami(function(id, err)
			me, error_text = id, err
			finish()
		end)
		return
	end
	if more then
		run_search(finish)
		return
	end
	lark.whoami(function(id, err)
		if err then
			done({ type = "fetched", gen = request.gen, error = err })
			return
		end
		me = id
		local function collect()
			if scope == "mentions_only" or scope == "strong_signals" then
				run_search(finish)
				return
			end
			local rotate = scope == "all_unmuted"
			local sort = if rotate then "create_time" else "active_time"
			local limit = math.clamp(tonumber(settings.chat_limit) or 20, 1, 100)
			local types = if settings.source_dm then "p2p,group" else "group"
			local exclude_muted = settings.hide_muted == true or rotate
			local token = if rotate then rotation else nil
			if not rotate then
				rotation = nil
			end
			local chats: { any } = {}
			local seen_chats: { [string]: boolean } = {}
			local used_tokens: { [string]: boolean } = {}
			local function start_chats()
				local index = 1
				local function next_chat()
					if index > #chats then
						run_search(finish)
						return
					end
					local chat = chats[index]
					index += 1
					pull_chat(chat, next_chat)
				end
				next_chat()
			end
			local function page()
				lark.chats({ types = types, sort = sort, limit = limit, token = token, exclude_muted = exclude_muted }, function(data, err2)
					if err2 then
						error_text = append_error(error_text, err2)
						run_search(finish)
						return
					end
					for _, raw in data.chats do
						if #chats >= limit then
							break
						end
						local chat_id = tostring(raw.chat_id)
						local chat_name = tostring(raw.name or chat_id)
						local chat_type = if raw.chat_mode == "p2p" then "p2p" else "group"
						local dissolved = raw.chat_status == "dissolved" or raw.chat_status == "dissolved_save"
						if dissolved and request.source_coverage and request.source_coverage[chat_id] then
							done({ type = "fetch-page", gen = request.gen, chat_id = chat_id, chat_name = chat_name,
								stopped = true, pending = {}, final = true })
						end
						if not dissolved and not seen_chats[chat_id] and allowed_chat(chat_id, chat_name, chat_type) then
							seen_chats[chat_id] = true
							table.insert(chats, { chat_id = chat_id, chat_name = chat_name, chat_type = chat_type })
						end
					end
					if rotate then
						-- Full rotation: one page per refresh, persist the cursor until
						-- the last page, then start over next time.
						rotation = if data.has_more then data.page_token else nil
						start_chats()
						return
					end
					-- recent_active / whitelist: every refresh starts at the first page
					-- and fills the eligible budget.
					if #chats < limit and data.has_more then
						local next_token = data.page_token
						if not next_token then
							error_text = append_error(error_text, "会话列表分页游标缺失，已停止本轮会话扫描。")
							start_chats()
							return
						end
						if used_tokens[next_token] then
							error_text = append_error(error_text, "会话列表分页游标重复，已停止本轮会话扫描。")
							start_chats()
							return
						end
						used_tokens[next_token] = true
						token = next_token
						page()
					else
						start_chats()
					end
				end)
			end
			page()
		end
		collect()
	end)
end

return fetch
