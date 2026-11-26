-- One isolated Topicizer turn: bounded candidate cards and pending clusters in,
-- a strict route batch out. It never loads the business workspace, never uses a
-- session, and never receives hidden or manual-only conversations.

local tern = require("tern")
local prompts = require("./prompts")
local omp = require("./omp")
local cluster = require("../core/cluster")
local markup = require("../shared/markup")
local text = require("../shared/text")

local topicizer = {}

local MAX_UNITS = 80
local MAX_INPUT_BYTES = 90000
local MAX_MESSAGE_CHARS = 1500
local MAX_IMAGES = 4

local function message_card(message: any, compact: boolean): any
	local content = text.clip(markup.clean(tostring(message.content or "")), if compact then 96 else MAX_MESSAGE_CHARS)
	if compact then return { id = message.id, content = content, mention = message.mention == true } end
	local images = {}
	for index, key in message.images or {} do
		if index > MAX_IMAGES then
			break
		end
		table.insert(images, tostring(key))
	end
	return {
		id = message.id,
		sender = message.sender_name,
		sender_id = message.sender_id,
		time = message.time,
		content = content,
		mention = message.mention == true,
		mine = message.mine == true,
		deleted = message.deleted == true,
		link = message.link,
		images = images,
	}
end

local function unit_card(unit: any, compact: boolean): any
	local messages = {}
	-- The shared sampler is also the citation whitelist, so progress evidence can
	-- only cite these exact messages. Commit still consumes the complete,
	-- validated reply chain.
	for _, message in cluster.prompt_messages(unit, compact) do
		table.insert(messages, message_card(message, compact))
	end
	return {
		cluster_id = unit.cluster_id,
		chat = { id = unit.chat_id, name = text.clip(unit.chat_name, 64), type = unit.chat_type },
		root_id = unit.root_id,
		entities = if compact then nil else unit.entities,
		message_count = #unit.messages,
		mention = unit.mention == true,
		messages = messages,
	}
end

local function candidates(cards, compact)
	if not compact then return cards end
	local short = {}
	for _, card in cards do
		local latest = nil
		local list = card.progress
		if type(list) == "table" and #list > 0 then
			latest = text.clip(list[#list].summary or "", 80)
		end
		table.insert(short, { id = card.id, title = text.clip(card.title or "", 48), status = card.status, progress = latest })
	end
	return short
end

local function payload(batch, compact)
	local cards = {}
	for _, unit in batch.units do table.insert(cards, unit_card(unit, compact)) end
	return tern.json.encode({
		self = { open_id = batch.me or tern.json.null }, now = os.date("%Y-%m-%d %H:%M"),
		active_topics = candidates(batch.active or {}, compact),
		settled_topics = candidates(batch.settled or {}, compact),
		split_constraints = batch.constraints, clusters = cards,
	})
end

-- `batch` is the object built by cluster.next: units, active/settled cards,
-- constraints and snapshot. `done(routes, cost, error)` reports exactly one
-- parsed route array or an error; apply happens in core/cluster.
function topicizer.run(batch: any, notice: (string?) -> (), done: ({ any }?, number, string?) -> ())
	if type(batch) ~= "table" or type(batch.units) ~= "table" then
		done(nil, 0, "聚类批次格式无效。")
		return
	end
	if #batch.units == 0 then
		done(nil, 0, "聚类批次为空。")
		return
	end
	if #batch.units > MAX_UNITS then
		done(nil, 0, "聚类批次过大，请缩小批次。")
		return
	end
	local context = payload(batch, false)
	local compact = false
	if #context > MAX_INPUT_BYTES then
		compact = true
		context = payload(batch, true)
	end
	if #context > MAX_INPUT_BYTES then
		done(nil, 0, "聚类标识或人工约束超过输入上限，未消费待处理消息。")
		return
	end
	-- Freeze what the model could see: apply validates progress citations against
	-- this exact payload variant.
	batch.presented_mode = if compact then "compact" else "full"
	local prompt = prompts.render("cluster", "new", {
		context = context,
		format = prompts.render("cluster", "format"),
	})
	local system = prompts.render("cluster", "system")
	omp.turn({ prompt = prompt, purpose = "cluster", system_prompt = system, ephemeral = true }, notice, function(text, _session, cost, err)
		if err then
			done(nil, cost, err)
			return
		end
		local output = omp.json_in(text or "")
		local routes, parse_error = cluster.parse_routes(output)
		if not routes then
			done(nil, cost, parse_error)
			return
		end
		done(routes, cost, nil)
	end)
end

return topicizer
