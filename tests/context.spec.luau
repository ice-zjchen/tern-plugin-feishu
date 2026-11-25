--!strict
local t = require("./t")
local context = require("../src/core/context")
local trace = require("../src/core/context_trace")

local function choice(value: string, probabilities: any?): any
	local weights = { required = 0, not_required = 0, unknown = 0 }
	weights[value] = 1
	return { type = "choice", choice = value, probabilities = probabilities or weights }
end

local function answer(materials: string, discussion: string): any
	return { materials = choice(materials), discussion = choice(discussion) }
end

local function parsed(materials: string, discussion: string): context.Answer
	local value, err = context.parse(answer(materials, discussion))
	assert(value, err)
	return value
end

t.test("independent requirements derive all deterministic plan combinations", function()
	for _, materials in { "required", "not_required", "unknown" } do
		for _, discussion in { "required", "not_required", "unknown" } do
			local expected = if materials == "unknown" or discussion == "unknown" then "unknown"
				elseif discussion == "required" then "conversation"
				elseif materials == "required" then "message" else "none"
			local value = parsed(materials, discussion)
			t.eq(value.plan, expected)
			t.eq(value.materials.choice, materials)
			t.eq(value.discussion.choice, discussion)
		end
	end
end)

t.test("partial unknown never resolves to none or grants broad retrieval", function()
	for _, pair in { { "unknown", "not_required" }, { "not_required", "unknown" }, { "required", "unknown" }, { "unknown", "required" } } do
		local value = parsed(pair[1], pair[2])
		t.eq(value.plan, "unknown")
		t.eq(type(context.blocker(value, {})), "string")
	end
end)

t.test("missing independent tool answers and legacy plans fail closed", function()
	for _, value in {
		false, {}, { relation = "strong" }, { context = choice("not_required") },
		{ materials = choice("not_required") }, { discussion = choice("not_required") },
		{ materials = choice("not_required"), discussion = { choice = "required" } },
	} do
		local result, err = context.parse(value)
		t.eq(result, nil); t.eq(type(err), "string")
	end
end)

t.test("each typed answer rejects invalid choices and probabilities", function()
	for _, field in { "materials", "discussion" } do
		for _, probabilities in {
			{ required = 1, not_required = 1, unknown = 1 },
			{ required = -1, not_required = 1, unknown = 1 },
			{ required = 0 / 0, not_required = 0, unknown = 0 },
			{ required = math.huge, not_required = 0, unknown = 0 },
			{ required = 1.01, not_required = 0, unknown = 0 },
			{ required = "1", not_required = 0, unknown = 0 },
			{ required = 1 },
		} do
			local value = answer("not_required", "not_required")
			value[field] = choice("required", probabilities)
			t.eq((context.parse(value)), nil)
		end
		local value = answer("not_required", "not_required")
		value[field] = choice("all-chats")
		t.eq((context.parse(value)), nil)
	end
end)

t.test("uncertain probabilities stay evidence rather than invented accuracy gates", function()
	local value = answer("required", "not_required")
	value.materials = choice("required", { required = 0.4, not_required = 0.3, unknown = 0.3 })
	local result = context.parse(value)
	assert(result)
	local probabilities = result.materials.probabilities
	assert(probabilities)
	t.eq(result.plan, "message"); t.eq(probabilities.required, 0.4)
	value.materials.probabilities.required = 0
	t.eq(probabilities.required, 0.4)
end)

t.test("only the exact current message locator suppresses duplicated context", function()
	for _, task in {
		"分析 message_id: om_current 的截图", "核实 https://example.test/?message_id=om_current&x=1",
		"om_current", "按 `om_current` 总结相关讨论",
	} do
		t.eq(context.has_locator(task, "om_current"), true)
	end
	for _, task in { "分析 om_old 的截图", "om_current_extra", "prefix_om_current", "无需聊天的代码审查" } do
		t.eq(context.has_locator(task, "om_current"), false)
	end
	t.eq(context.has_locator("任务", ""), false)
end)

t.test("a task locator does not stand in for required image contents", function()
	local task = "按 message_id: om_current 分析截图"
	t.eq(context.has_locator(task, "om_current"), true)
	local value = parsed("required", "not_required")
	t.eq(value.plan, "message")
	for _, status in { "uninspected", "failed" } do
		t.eq(type(context.blocker(value, { { selected = true, status = status } })), "string")
	end
	t.eq(context.blocker(value, { { selected = true, status = "inspected", facts = { "实际观察到的事实" } } }), nil)
end)

t.test("scope excludes unrelated thread images and permits non-image attachments", function()
	local materials = parsed("required", "not_required")
	t.eq(context.blocker(materials, {}), nil)
	t.eq(context.blocker(materials, { { selected = false, status = "failed" } }), nil)
	local standalone = parsed("not_required", "not_required")
	t.eq(standalone.plan, "none")
	t.eq(context.blocker(standalone, { { selected = true, status = "uninspected" } }), nil)
	local discussion = parsed("not_required", "required")
	t.eq(discussion.plan, "conversation")
	t.eq(context.blocker(discussion, { { selected = false, status = "uninspected" } }), nil)
end)

t.test("assistant or unrelated tool output cannot supply a context judgment", function()
	local state = trace.new()
	local value = answer("not_required", "not_required")
	trace.call(state, { id = "read", name = "read", arguments = {} })
	trace.result(state, "read", false, value)
	t.eq(state.answer, nil)
	trace.call(state, { id = "eval", name = "eval", arguments = { code = "print('not a judgment')" } })
	trace.result(state, "eval", false, value)
	t.eq(state.answer, nil)
end)

t.test("failed or malformed judge attempts invalidate preceding evidence", function()
	local state = trace.new()
	local value = answer("not_required", "not_required")
	trace.call(state, { id = "first", name = "eval", arguments = { code = "await judge(state, questions)" } })
	trace.result(state, "first", false, value)
	assert(state.answer)
	trace.call(state, { id = "second", name = "eval", arguments = { code = "await judge(state, questions)" } })
	t.eq(state.answer, nil)
	trace.result(state, "first", false, value)
	t.eq(state.answer, nil)
	trace.result(state, "second", true, value)
	t.eq(state.answer, nil)
	trace.result(state, "second", false, { materials = choice("not_required") })
	t.eq(state.answer, nil)
end)

t.test("visual assessment shares decisions without fabricated probabilities", function()
	local result, err = context.from_vision({ materials = "required", discussion = "not_required" })
	assert(result); t.eq(err, nil); t.eq(result.plan, "message")
	t.eq(result.materials.probabilities, nil)
	local unknown = context.from_vision({ materials = "unknown", discussion = "required" })
	assert(unknown); t.eq(unknown.plan, "unknown")
	t.eq((context.from_vision({ materials = "required" })), nil)
	t.eq((context.from_vision({ materials = true, discussion = "not_required" })), nil)
end)

t.test("task-selected images use vision directly while unrelated thread images do not", function()
	t.eq(context.use_vision({}), false)
	t.eq(context.use_vision({ { selected = false, status = "uninspected" } }), false)
	t.eq(context.use_vision({ { selected = true, status = "uninspected" } }), true)
	t.eq(context.use_vision({ { selected = true, status = "failed" } }), true)
	t.eq(context.use_vision({ { selected = true, status = "inspected", cached = true } }), true)
end)

t.test("topic evidence is per chat, ordered, cleaned and watermark free", function()
	local value = {
		id = "topic-1",
		buckets = {
			oc_b = { chat_id = "oc_b", chat_name = "B 群", chat_type = "group", trigger_ids = {}, watermark = nil,
				messages = { { id = "om_b1", sender = "张三", time = "2026-01-01 10:05", content = "收到 [Image: img_b]", mine = false } } },
			oc_a = { chat_id = "oc_a", chat_name = "A 群", chat_type = "group", trigger_ids = { "om_a1" }, watermark = nil,
				messages = {
					{ id = "om_a1", sender = "李四", time = "2026-01-01 10:00", content = "@我 看一下", mine = false },
					{ id = "om_a2", sender = "我", time = "2026-01-01 10:01", content = "好", mine = true },
				} },
		},
	}
	local list = context.buckets(value)
	t.eq(#list, 2)
	t.eq(list[1].chat_id, "oc_a"); t.eq(list[2].chat_id, "oc_b")
	local evidence, watermarks = context.evidence(value)
	t.eq(#evidence, 2)
	t.eq(evidence[1].chat_name, "A 群")
	t.eq(#evidence[1].messages, 2)
	t.eq(evidence[1].messages[1].message_id, "om_a1")
	t.eq(evidence[1].messages[1].chat_id, "oc_a")
	t.eq(evidence[1].messages[1].mention, true)
	t.eq(evidence[1].messages[1].mine, false)
	t.eq(evidence[1].messages[2].mine, true)
	t.eq(evidence[1].messages[2].mention, false)
	t.eq(evidence[2].messages[1].content, "收到 [图片]")
	t.eq(watermarks.oc_a, "om_a2")
	t.eq(watermarks.oc_b, "om_b1")
end)

t.test("evidence can be restricted to the target and cited chats only", function()
	local value = { id = "t", buckets = {
		oc_a = { chat_id = "oc_a", messages = { { id = "a1", content = "A" } }, trigger_ids = {} },
		oc_b = { chat_id = "oc_b", messages = { { id = "b1", content = "B" } }, trigger_ids = {} },
		oc_c = { chat_id = "oc_c", messages = { { id = "c1", content = "C" } }, trigger_ids = {} },
	} }
	local evidence, watermarks = context.evidence(value, { chat_ids = { oc_a = true, oc_c = true } })
	t.eq(#evidence, 2)
	t.eq(evidence[1].chat_id, "oc_a")
	t.eq(evidence[2].chat_id, "oc_c")
	t.eq(watermarks.oc_b, nil)
	t.eq(watermarks.oc_c, "c1")
end)

t.test("continuation sends only the suffix after every bucket watermark", function()
	local value = { id = "t", buckets = {
		oc_a = { chat_id = "oc_a", watermark = "a1", trigger_ids = {},
			messages = { { id = "a1", content = "old" }, { id = "a2", content = "new" } } },
		oc_b = { chat_id = "oc_b", watermark = "b2", trigger_ids = {},
			messages = { { id = "b1", content = "old" }, { id = "b2", content = "old" } } },
		oc_c = { chat_id = "oc_c", watermark = "c1", trigger_ids = {}, messages = {} },
	} }
	local after = context.continuation(value)
	assert(after)
	local evidence, watermarks = context.evidence(value, { after = after })
	t.eq(#evidence, 1)
	t.eq(evidence[1].chat_id, "oc_a")
	t.eq(evidence[1].messages[1].message_id, "a2")
	t.eq(watermarks.oc_a, "a2")
	-- A chat with nothing new is not listed, so its old watermark stays.
	t.eq(watermarks.oc_b, nil)
end)

t.test("a missing or dropped watermark refuses continuation", function()
	t.eq(context.continuation({ id = "t", buckets = {
		oc_a = { chat_id = "oc_a", trigger_ids = {}, messages = { { id = "a1", content = "new" } } },
	} }), nil)
	t.eq(context.continuation({ id = "t", buckets = {
		oc_a = { chat_id = "oc_a", watermark = "gone", trigger_ids = {},
			messages = { { id = "a1", content = "new" } } },
	} }), nil)
	local after = context.continuation({ id = "t", buckets = {} })
	assert(after)
	t.eq(next(after), nil)
end)

t.test("an unlocatable watermark resends the chat rather than dropping messages", function()
	local value = { id = "t", buckets = {
		oc_a = { chat_id = "oc_a", watermark = "gone", trigger_ids = {},
			messages = { { id = "a1", content = "kept" } } },
	} }
	local evidence = context.evidence(value, { after = { oc_a = "gone" } })
	t.eq(#evidence, 1)
	t.eq(evidence[1].messages[1].message_id, "a1")
end)

t.test("a draft scope carries only the target chat and explicitly cited chats", function()
	local value = { id = "t", buckets = {
		oc_dm = { chat_id = "oc_dm", chat_name = "私聊", messages = { { id = "d1", content = "私聊标记" } }, trigger_ids = {} },
		oc_b = { chat_id = "oc_b", chat_name = "B 群", messages = { { id = "b1", content = "B 标记" } }, trigger_ids = {} },
		oc_a = { chat_id = "oc_a", chat_name = "A 群", messages = { { id = "a1", content = "A 标记" } }, trigger_ids = {} },
	} }
	local scope = context.draft_scope(value, { chat_id = "oc_b", cited_chat_ids = { "oc_a", "oc_missing", 3 } })
	t.eq(#scope.chat_ids, 2)
	t.eq(scope.chat_ids[1], "oc_b")
	t.eq(scope.chat_ids[2], "oc_a")
	t.eq(#scope.cited_chat_ids, 2)
	t.eq(scope.cited_chat_ids[1], "oc_a")
	t.eq(scope.cited_chat_ids[2], "oc_missing")
	t.eq(#scope.evidence, 2)
	t.eq(scope.evidence[1].chat_id, "oc_a")
	t.eq(scope.evidence[2].chat_id, "oc_b")
	local alone = context.draft_scope(value, { chat_id = "oc_b" })
	t.eq(#alone.chat_ids, 1)
	t.eq(#alone.evidence, 1)
	t.eq(alone.evidence[1].chat_id, "oc_b")
	t.eq(alone.cited_chat_ids[1], nil)
	local none = context.draft_scope(value, nil)
	t.eq(#none.chat_ids, 0)
	t.eq(#none.evidence, 0)
end)

t.done()
