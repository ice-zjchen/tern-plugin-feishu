-- Host entry points: Tern callbacks only translate into runtime calls.
local tern = require("tern")
local runtime = require("./runtime")

-- Register the block before starting IO; loading must not wait for storage or
-- background services. A broken snapshot is reported when a workbench opens.
tern.timer(1, function() pcall(runtime.start) end)

tern.block.define("inbox", {
	font = "sans",
	init = function(cx, _args, saved)
		return runtime.attach(cx, saved)
	end,
	view = runtime.render,
	title = runtime.title,
	event = runtime.event,
	key = runtime.key,
	save = runtime.save,
})
