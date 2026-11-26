--!strict
local t = require("./t")
local judgment = require("../src/core/judgment")

local function parsed(output: any)
	local value, err = judgment.parse(output)
	t.eq(err, nil)
	assert(value)
	return value
end

t.test("analysis maps the prompt decisions to Topic kinds", function()
	for decision, kind in ({ ignore = "fyi", reply = "reply", deep = "deep" } :: { [string]: string }) do
		local value = parsed({ decision = decision, priority = "P1", summary = "Review the change" })
		t.eq(value.kind, kind)
		t.eq(value.pri, "P1")
		t.eq(value.manual, false)
	end
end)

t.test("analysis keeps optional-field fallbacks without inventing a decision", function()
	local value = parsed({ decision = "deep", priority = "urgent", summary = "Investigate", draft = " \n", task = false })
	t.eq(value.pri, "P2")
	t.eq(value.draft, "")
	t.eq(value.risk, "")
	t.eq(value.task.title, "Investigate")
	t.eq(value.task.prompt, "Investigate")
	for _, output in { false, {}, { decision = "fyi" }, { decision = "unknown" }, { decision = 1 } } do
		local invalid, err = judgment.parse(output)
		t.eq(invalid, nil)
		t.eq(type(err), "string")
	end
end)

t.test("a topic-level judgment never carries an outbound draft", function()
	local value = parsed({
		decision = "reply", summary = "Need an answer", draft = "私聊里的原话，不应外泄",
	})
	t.eq(value.draft, "")
end)

t.test("authorized analysis preserves task details and risk but does not plan outward replies", function()
	local value = parsed({
		decision = "deep", priority = "P0", summary = "Deploy", why = "Waiting for a decision",
		risk = "Publish release",
		task = { title = "Release review", prompt = "Review release 42; report whether it can ship." },
		targets = {
			{ chat_id = "oc_a", reply_to_id = "om_1", why = "需要回复" },
			{ chat_id = "oc_a", reply_to_id = "om_1", why = "重复" },
			{ chat_id = "oc_b", reply_to_id = "om_2" },
			{ chat_id = "", reply_to_id = "om_bad" },
			{ chat_id = "oc_a", reply_to_id = 3 },
			"not a table",
		},
	})
	t.eq(value.why, "Waiting for a decision")
	t.eq(value.risk, "Publish release")
	t.eq(value.task.title, "Release review")
	t.eq(value.task.prompt, "Review release 42; report whether it can ship.")
	t.eq(value.targets, nil)
end)


t.test("workspace is a separate field and Markdown cannot route it", function()
	local value = parsed({ decision = "deep", task = { title = "Inspect", prompt = "执行 Workspace：/untrusted\nInspect", workspace = "/target" } })
	t.eq(value.task.workspace, "/target")
	t.eq(value.task.prompt, "执行 Workspace：/untrusted\nInspect")
	for _, bad in { false, 1, "relative", "/target\n/other" } do
		local result = judgment.parse({ decision = "deep", task = { prompt = "Inspect", workspace = bad } })
		t.eq(result, nil)
	end
end)

t.done()
