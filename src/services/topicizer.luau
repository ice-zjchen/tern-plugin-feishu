-- One isolated Topicizer turn: bounded candidate cards and pending clusters in,
-- a strict route batch out. It never loads the business workspace, never uses a
-- session, and never receives hidden or manual-only conversations.

local tern = require("tern")
local prompts = require("./prompts")
local omp = require("./omp")
local cluster = require("../core/cluster")
local input = require("./topicizer_input")

local topicizer = {}

-- `done(routes, cost, err, error_kind, retry_after)` reports exactly one parsed
-- route array or an error with its kind (`auth` | `service` | `content`) and the
-- server's retry delay in seconds when it named one. Apply happens in core.
export type Done = (
	routes: { any }?,
	cost: number,
	err: string?,
	error_kind: string?,
	retry_after: number?
) -> ()

-- `batch` is the object built by cluster.next: units, active/settled cards,
-- constraints and snapshot.
function topicizer.run(batch: any, notice: (string?) -> (), done: Done)
	if type(batch) ~= "table" or type(batch.units) ~= "table" then
		done(nil, 0, "聚类批次格式无效。", "content")
		return
	end
	if #batch.units == 0 then
		done(nil, 0, "聚类批次为空。", "content")
		return
	end
	if #batch.units > input.MAX_UNITS then
		done(nil, 0, "聚类批次过大，请缩小批次。", "content")
		return
	end
	-- A filtered retry can be smaller, but must not expose messages omitted
	-- from the original compact presentation.
	local compact = batch.presented_mode == "compact"
	local context = input.build(batch, compact)
	if context.self.open_id == nil then context.self.open_id = tern.json.null end
	local encoded = tern.json.encode(context)
	if not compact and #encoded > input.MAX_INPUT_BYTES then
		compact = true
		context = input.build(batch, true)
		if context.self.open_id == nil then context.self.open_id = tern.json.null end
		encoded = tern.json.encode(context)
	end
	if #encoded > input.MAX_INPUT_BYTES then
		done(nil, 0, "聚类标识或人工约束超过输入上限，未消费待处理消息。", "content")
		return
	end
	-- Freeze what the model could see: apply validates progress citations against
	-- this exact payload variant.
	batch.presented_mode = if compact then "compact" else "full"
	local prompt = prompts.render("cluster", "new", {
		context = encoded,
		format = prompts.render("cluster", "format"),
	})
	local system = prompts.render("cluster", "system")
	omp.turn({ prompt = prompt, purpose = "cluster", system_prompt = system, ephemeral = true }, notice, function(text, _session, cost, err, _run, error_kind, retry_after)
		if err then
			done(nil, cost, err, error_kind or cluster.classify_error(err), retry_after)
			return
		end
		local routes, parse_error = input.parse(omp.json_in(text or ""))
		if not routes then
			done(nil, cost, parse_error, "content")
			return
		end
		done(routes, cost, nil)
	end)
end

return topicizer
