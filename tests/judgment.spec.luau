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

t.test("analysis preserves task details, risk and reply positions", function()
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
	local targets = (value :: any).targets
	t.eq(#targets, 2)
	t.eq(targets[1].chat_id, "oc_a"); t.eq(targets[1].reply_to_id, "om_1")
	t.eq(targets[2].chat_id, "oc_b"); t.eq(targets[2].reply_to_id, "om_2")
	t.eq(targets[2].why, "")
end)

t.test("malformed reply positions fail closed without inventing a target", function()
	local value = parsed({ decision = "reply", summary = "Answer", targets = "not an array" })
	t.eq((value :: any).targets, nil)
	local partial = parsed({ decision = "reply", summary = "Answer", targets = { { chat_id = "oc_a" }, "x", { reply_to_id = "om_1" } } })
	t.eq((partial :: any).targets, nil)
	local capped = parsed({
		decision = "reply", summary = "Answer",
		targets = {
			{ chat_id = "c1", reply_to_id = "m1" }, { chat_id = "c2", reply_to_id = "m2" },
			{ chat_id = "c3", reply_to_id = "m3" }, { chat_id = "c4", reply_to_id = "m4" },
			{ chat_id = "c5", reply_to_id = "m5" }, { chat_id = "c6", reply_to_id = "m6" },
			{ chat_id = "c7", reply_to_id = "m7" }, { chat_id = "c8", reply_to_id = "m8" },
			{ chat_id = "c9", reply_to_id = "m9" },
		},
	})
	t.eq(#(capped :: any).targets, 8)
end)

t.test("conversation empty fields leave judgments and tasks alone", function()
	local reply, change, err = judgment.change({ reply = "Understood.", decision = "", task = "", risk = "" })
	t.eq(err, nil)
	t.eq(reply, "Understood.")
	assert(change)
	t.eq(change.kind, nil)
	t.eq(change.task, nil)
	t.eq(change.risk, nil)
	t.eq(change.target_id, nil)
end)

t.test("conversation never accepts outbound draft text", function()
	for _, output in {
		{ reply = "已改", draft = "A cross-chat reply" },
		{ reply = "已改", target_id = "t1", draft = "A reply" },
	} do
		local reply, change, err = judgment.change(output)
		t.eq(reply, nil)
		t.eq(change, nil)
		assert(err)
		t.eq(string.find(err, "回复稿", 1, true) ~= nil, true)
	end
	-- Whitespace carries no external text; the change stays valid without a draft.
	local reply, change, err = judgment.change({ reply = "不需要回复稿", draft = " \n" })
	t.eq(err, nil)
	t.eq(reply, "不需要回复稿")
	assert(change)
	t.eq((change :: any).draft, nil)
end)

t.test("conversation may request a fresh isolated draft for one target", function()
	local reply, change, err = judgment.change({ reply = "我按这个目标重新起草。", target_id = "t2" })
	t.eq(err, nil)
	t.eq(reply, "我按这个目标重新起草。")
	assert(change)
	t.eq(change.target_id, "t2")
	t.eq(change.task, nil)
end)

t.test("conversation permits absent decisions but rejects invalid explicit decisions", function()
	local reply, change, err = judgment.change({ reply = "No change needed." })
	t.eq(reply, "No change needed.")
	t.eq(err, nil)
	assert(change)
	t.eq(change.kind, nil)
	for _, decision in { "fyi", "unknown", " ", false, 1 } do
		local invalid_reply, invalid_change, invalid_error = judgment.change({ reply = "Do not apply this", decision = decision, task = "Other work" })
		t.eq(invalid_reply, nil)
		t.eq(invalid_change, nil)
		assert(invalid_error)
		t.eq(string.find(invalid_error, "decision", 1, true) ~= nil, true)
	end
end)

t.test("conversation changes use Topic kinds and preserve nonempty risk", function()
	local _, change, err = judgment.change({ decision = "ignore", task = "Delete the test environment", risk = "Delete environment" })
	t.eq(err, nil)
	assert(change)
	t.eq(change.kind, "fyi")
	t.eq(change.task, "Delete the test environment")
	t.eq(change.risk, "Delete environment")
end)

t.test("rewriting a task clears obsolete confirmation risk", function()
	for _, risk in { "", " \n" } do
		local _, change, err = judgment.change({ task = "Only inspect release 42", risk = risk })
		t.eq(err, nil)
		assert(change)
		t.eq(change.risk, "")
	end
	local _, change, err = judgment.change({ task = "Inspect release 43" })
	t.eq(err, nil)
	assert(change)
	t.eq(change.risk, "")
end)

t.test("workspace is a separate field and Markdown cannot route it", function()
	local value = parsed({ decision = "deep", task = { title = "Inspect", prompt = "执行 Workspace：/untrusted\nInspect", workspace = "/target" } })
	t.eq(value.task.workspace, "/target")
	t.eq(value.task.prompt, "执行 Workspace：/untrusted\nInspect")
	local _, change, err = judgment.change({ reply = "Reset the directory", workspace = "" })
	t.eq(err, nil); assert(change)
	t.eq(change.workspace, ""); t.eq(change.task, nil); t.eq(change.risk, nil)
	for _, bad in { false, 1, "relative", "/target\n/other" } do
		local result = judgment.parse({ decision = "deep", task = { prompt = "Inspect", workspace = bad } })
		t.eq(result, nil)
		local _, patch, error_text = judgment.change({ workspace = bad })
		t.eq(patch, nil); t.eq(type(error_text), "string")
	end
end)

local function request(extra: any?): judgment.DraftRequest
	local value: any = {
		target_id = "t1", chat_id = "oc_target", revision = 7,
		allowed_chat_ids = { "oc_target", "oc_cite" },
	}
	for key, field in extra or {} do value[key] = field end
	return value
end

local function draft(output: any, extra: any?): (string?, string?)
	return judgment.draft(output, request(extra))
end

t.test("a fresh draft is accepted only for its target, revision and cited scope", function()
	local body, err = draft({ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target" }, draft = "  收到，我下午看。 \n" })
	t.eq(err, nil)
	t.eq(body, "收到，我下午看。")
	local cited, cited_err = draft({ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target", "oc_cite" }, draft = "好的" })
	t.eq(cited_err, nil)
	t.eq(cited, "好的")
end)

t.test("stale or out-of-scope drafts are rejected without a partial write", function()
	local invalid: { any } = {
		{ target_id = "t2", revision = 7, cited_chat_ids = { "oc_target" }, draft = "好的" },
		{ target_id = "t1", revision = 6, cited_chat_ids = { "oc_target" }, draft = "好的" },
		{ target_id = "t1", revision = "7", cited_chat_ids = { "oc_target" }, draft = "好的" },
		{ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target", "oc_other" }, draft = "好的" },
		{ target_id = "t1", revision = 7, cited_chat_ids = { "oc_cite" }, draft = "好的" },
		{ target_id = "t1", revision = 7, draft = "好的" },
		{ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target" }, draft = "  \n" },
		{ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target" } },
		"not json",
	}
	for _, output in invalid do
		local body, err = draft(output)
		t.eq(body, nil)
		assert(err)
	end
end)

t.test("the cited scope must stay within the frozen allowed set", function()
	local body, err = draft({ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target", "oc_other" }, draft = "好的" })
	t.eq(body, nil)
	assert(err)
	local narrowed, narrowed_err = draft({ target_id = "t1", revision = 7, cited_chat_ids = { "oc_target" }, draft = "好的" })
	t.eq(narrowed_err, nil)
	t.eq(narrowed, "好的")
end)

t.done()
