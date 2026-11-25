local p = require("./primitives")
local thread = require("./thread")
local status = require("../core/status")
local views = require("../core/views")
local markup = require("../shared/markup")
local text = require("../shared/text")
local time = require("../shared/time")
local ui, t, line, folded, kv_row = p.ui, p.t, p.line, p.folded, p.kv_row

local detail = {}

local function short_path(model: any, path: string): string
	local home = model.cfg.home
	return if home and string.sub(path, 1, #home) == home then "~" .. string.sub(path, #home + 1) else path
end

local function buckets(topic: any): { any }
	local list = {}
	for _, bucket in topic.buckets or {} do table.insert(list, bucket) end
	table.sort(list, function(a, b) return tostring(a.latest_time or "") > tostring(b.latest_time or "") end)
	return list
end

local function chat_name(bucket: any): string
	return tostring(bucket.chat_name or bucket.chat_id or "会话")
end

local function participants(topic: any, limit: number): string
	local names = (topic.signals and topic.signals.participants) or {}
	local shown = {}
	for i = 1, math.min(#names, limit) do table.insert(shown, tostring(names[i])) end
	if #names > limit then table.insert(shown, "等") end
	return table.concat(shown, ", ")
end

local function pending_targets(topic: any): number
	local count = 0
	for _, target in topic.reply_targets or {} do
		if target.status == nil then count += 1 end
	end
	return count
end

local function topic_title(topic: any): string
	local judgment = topic.analysis and topic.analysis.judgment
	if judgment and not judgment.manual and judgment.summary ~= "" then return judgment.summary end
	if type(topic.title) == "string" and topic.title ~= "" then return topic.title end
	for _, bucket in buckets(topic) do
		local messages = bucket.messages or {}
		if messages[#messages] then return markup.clean(tostring(messages[#messages].content or "")) end
	end
	return "（无标题议题）"
end

local TARGET_TONES: { [string]: string } = { replied = "muted", dismissed = "muted", handoff = "accent", pending = "muted" }

local function target_draft(target: any): string
	return status.target_text(target)
end

local function target_state(target: any): { string }
	local state = status.target_state(target)
	return { status.target_label(target), TARGET_TONES[state] or "muted" }
end

local function updated(topic: any): string
	return tostring(topic.updated_at or topic.created_at or "")
end

-- A yellow prompt when the thread looks resolved by someone else or by you in
-- Feishu. Confirming archives; it never rewrites a settled historical topic.
local function resolution_banner(topic: any): any?
	if not topic.resolution_hint or status.settled(topic) then return nil end
	return ui.node("col", { key = "resolution", role = "fl.banner", gap = "xs" }, {
		line({ t("可能已解决：" .. tostring(topic.resolution_hint), "warning strong") }, { role = "fl.banner.text" }),
		line({ t("确认后归档并保留历史结论；不会改写已完结的历史 Topic。", "muted") }),
		ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, {
			ui.button("确认完成并归档", { key = "archive-banner", actions = { click = "archive" } }),
		}),
	})
end

local function analysis_block(model: any, item: any): any
	local judgment = item.analysis.judgment
	local s = status.of(item)
	local parts = {}
	if judgment and not judgment.manual then table.insert(parts, judgment.pri) end
	table.insert(parts, if item.involvement == "ambient" then "仅群发现" else "涉及我")
	table.insert(parts, tostring(#buckets(item)) .. " 个群")
	local pending = pending_targets(item)
	if pending > 0 then table.insert(parts, tostring(pending) .. " 个待回复") end
	local who = participants(item, 3)
	if who ~= "" then table.insert(parts, who) end
	local short, full = time.format(updated(item))
	if short ~= "" then table.insert(parts, short) end
	if item.bot_profile then
		local name = if item.bot_profile == model.cfg.settings.bot_profile then model.cfg.bot_name else nil
		table.insert(parts, "经 " .. views.bot_label(name))
	end
	if item.instruction then
		table.insert(parts, "携指令")
	end
	local tools: { any } = {}
	if not status.settled(item) and s ~= "task_starting" and s ~= "task_working" then
		if item.disposition == "muted" then
			table.insert(tools, ui.button("解除静默", { key = "unmute-top", size = "sm", variant = "quiet", actions = { click = "unmute" } }))
			table.insert(tools, ui.button("归档", { key = "archive-top", size = "sm", variant = "quiet", keys = { "x" }, actions = { click = "archive" } }))
		else
			table.insert(tools, ui.button("静默此 Topic", { key = "mute-top", size = "sm", variant = "quiet", keys = { "M" }, actions = { click = "mute" } }))
			table.insert(tools, ui.button(if item.disposition == "snoozed" then "移回待处理" else "稍后", {
				key = "snooze-top", size = "sm", variant = "quiet", keys = { "s" }, actions = { click = "snooze" },
			}))
			if status.next_action(item).key ~= "archive" and s ~= "task_done" then
				table.insert(tools, ui.button("归档", { key = "archive-top", size = "sm", variant = "quiet", keys = { "x" }, actions = { click = "archive" } }))
			end
		end
	end
	local children: { any } = {
		line({ t(topic_title(item), "strong") }, { key = "title", role = "fl.summary.title" }),
		ui.node("row", { key = "top", justify = "between", gap = "md", wrap = true }, {
			line({ t(table.concat(parts, " · "), "muted") }, { key = "meta", role = "fl.summary.meta", title = full }),
			ui.node("row", { key = "tools", gap = "xs", wrap = true }, tools),
		}),
	}
	local followup = status.followup(item)
	if followup then table.insert(children, line({ t(followup, "warning") }, { key = "followup" })) end
	if item.instruction then
		table.insert(children, line({ t("你的指令：", "muted"), item.instruction }, { key = "instruction" }))
	end
	if judgment and judgment.manual then
		table.insert(children, line({ t("这个议题由你处理，AI 没有判断过。", "muted") }))
	elseif s == "failed" then
		table.insert(children, line({ t("分析失败：" .. tostring(item.analysis.error), "warning") }))
		table.insert(children, ui.node("row", { key = "retry", gap = "xs", wrap = true }, {
			ui.button("重试分析", { actions = { click = "retry" } }),
		}))
	elseif s == "running" then
		local stopping = item.analysis.stopping == true
		table.insert(children, line({ t(if stopping then "正在停止分析…" else "正在研判这个议题…", "info") }))
		table.insert(children, ui.node("row", { key = "stop" }, {
			ui.button(if stopping then "停止中…" else "停止分析", { key = "stop", variant = "quiet", keys = { "p" },
				disabled = stopping, busy = stopping, actions = { click = "stop" } }),
		}))
	elseif s == "queued" and (item.analysis.settle_at or 0) > model.cfg.now then
		table.insert(children, line({ t("讨论还在继续，停一会儿再研判。", "muted") }))
	elseif not judgment and not item.disposition then
		local why = if s == "manual" then "按设置，这个会话不交给 AI 分析。"
			elseif not model.cfg.settings.agent_enabled then "自动分析已关闭。"
			else "这个议题还没有研判，选中后会排队。"
		table.insert(children, line({ t(why, "muted") }))
	end
	return ui.node("col", { key = "analysis", role = "fl.summary", gap = "sm" }, children)
end

-- Covered chats and the historical topics this one links back to.
local function chips(model: any, item: any): any?
	local nodes: { any } = {}
	for _, bucket in buckets(item) do
		table.insert(nodes, line({ t(chat_name(bucket), "strong") }, { key = "chat_" .. tostring(bucket.chat_id), role = "fl.chip", title = if bucket.chat_type == "p2p" then "私聊" else "群聊" }))
	end
	for _, related in item.related_topics or {} do
		table.insert(nodes, ui.button("↩ " .. tostring(related.title or related.id), {
			key = "related_" .. tostring(related.id), size = "sm", variant = "quiet", role = "fl.chip.related",
			title = table.concat({ tostring(related.reason or "关联的历史 Topic"), tostring(related.settled_at or "") }, " · "),
			actions = { click = "related=" .. tostring(related.id) },
		}))
	end
	if #nodes == 0 then return nil end
	return ui.node("row", { key = "chips", role = "fl.chips", gap = "xs", wrap = true }, nodes)
end

local function history_block(item: any): any?
	local list = item.related_topics or {}
	if #list == 0 then return nil end
	local rows: { any } = {}
	for _, related in list do
		table.insert(rows, ui.node("col", { key = tostring(related.id), role = "fl.related.item", gap = "xs" }, {
			line({ t(tostring(related.title or related.id), "strong") }),
			line({ t("已完结 " .. tostring(related.settled_at or "时间未知"), "muted"),
				if related.reason and related.reason ~= "" then t(" · " .. tostring(related.reason), "muted") else "" }),
			ui.node("row", { key = "actions", gap = "xs" }, {
				ui.button("查看历史结论", { key = "related-open_" .. tostring(related.id), size = "sm", variant = "quiet", actions = { click = "related=" .. tostring(related.id) } }),
			}),
		}))
	end
	return folded("history", "关联历史 · " .. tostring(#list) .. " 个已完结 Topic", rows, true)
end

-- One card per reply target. Each has its own draft, status and evidence scope;
-- copying only marks that target waiting, never replied.
local function reply_targets(model: any, item: any, facts: any): any
	local targets = item.reply_targets or {}
	local stale = status.stale(item)
	local selected = (facts.target and facts.target.target_id) or model.target
	local children: { any } = {
		line({ t("回复目标 · " .. tostring(#targets) .. " 个", "strong") }, { key = "head", role = "fl.task.title" }),
	}
	for _, target in targets do
		local current = selected == target.target_id
		local state = target_state(target)
		local editing = model.mode == "draft" and current
		local card: { any } = {
			ui.node("row", { key = "head", role = "fl.target.head", justify = "between", gap = "sm", wrap = true }, {
				ui.button((if current then "● " else "") .. tostring(target.chat_name or target.chat_id), {
					key = "select_" .. tostring(target.target_id), size = "sm", variant = "quiet", on = current,
					title = "选中此目标后 a 复制并去飞书；[ ] 切换目标",
					actions = { click = "select-target=" .. tostring(target.target_id) },
				}),
				line({ t(state[1], state[2]) }, { key = "status", role = "fl.target.status" }),
			}),
			line({ t("针对消息 " .. tostring(target.reply_to_id or ""), "muted") }, { key = "reply-to" }),
		}
		if target.spoken then
			table.insert(card, line({ t("检测到可能的回复，请确认：", "warning"), tostring(target.spoken) }, { key = "spoken", role = "fl.spoken" }))
		end
		if target.status == "replied" then
			table.insert(card, line(target_draft(target), { key = "draft-text", role = "fl.plan" }))
		else
			table.insert(card, ui.node("editor", {
				key = "draft", role = "fl.draft", text = target_draft(target),
				cursor = if editing then model.draft_cursor else nil,
				readonly = stale or target.status == "dismissed", maxLines = 6,
				placeholder = "回复到 " .. tostring(target.chat_name or target.chat_id),
			}))
			local options: { any } = {
				line({ t("引用其他会话证据：", "muted") }),
			}
			for _, bucket in buckets(item) do
				if bucket.chat_id ~= target.chat_id then
					local cited = table.find(target.cited_chat_ids or {}, bucket.chat_id) ~= nil
					table.insert(options, ui.button((if cited then "✓ " else "") .. chat_name(bucket), {
						key = "cite_" .. tostring(bucket.chat_id), size = "sm", variant = "quiet", on = cited,
						title = "显式把这个会话的证据带入该目标草稿；改变选择会重新起草",
						actions = { click = "cite=" .. tostring(bucket.chat_id) },
					}))
				end
			end
			if #options > 1 then
				table.insert(card, ui.node("row", { key = "cites", role = "fl.cite", gap = "xs", wrap = true }, options))
			end
		end
		local actions: { any } = {}
		if target.status ~= "replied" and target.status ~= "dismissed" then
			table.insert(actions, ui.button(if target.status == "handoff" then "再次复制并去飞书" else "复制并去回复", {
				key = "handoff_" .. tostring(target.target_id), size = "sm", variant = "primary", disabled = stale,
				actions = { click = "handoff-target=" .. tostring(target.target_id) },
			}))
		end
		if target.status == "handoff" or target.spoken then
			table.insert(actions, ui.button("确认已回复", { key = "confirm_" .. tostring(target.target_id), size = "sm", actions = { click = "confirm-target=" .. tostring(target.target_id) } }))
		end
		if target.status ~= "replied" and target.status ~= "dismissed" then
			table.insert(actions, ui.button("忽略此目标", { key = "dismiss_" .. tostring(target.target_id), size = "sm", variant = "quiet", actions = { click = "dismiss-target=" .. tostring(target.target_id) } }))
		end
		if #actions > 0 then
			table.insert(card, ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, actions))
		end
		table.insert(children, ui.node("col", {
			key = tostring(target.target_id),
			role = if current then "fl.target.current" else "fl.target", gap = "sm",
		}, card))
	end
	local hint = line({ t("对外草稿只依据该目标所属会话；勾选其他会话才显式引用。复制或跳转只把该目标标为待确认，不会自动算已回复。", "muted") }, { key = "scope" })
	return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, {
		ui.node("col", { key = "targets", role = "fl.targets", gap = "md" }, children),
		hint,
	})
end

local function correction(model: any, kind: string?): any
	local label = if kind == "deep" then "让 AI 改判断、任务说明或执行 Workspace，不会开始任务"
		elseif kind == "reply" then "让 AI 改这些回复或判断"
		else "让 AI 调整判断"
	local placeholder = if kind == "reply" then "例如：语气正式一点；或者这条要深入处理"
		elseif kind == "deep" then "例如：只读排查；改在 /绝对路径 执行；改回默认目录"
		else "例如：不用深入，回一句就行"
	return ui.node("col", { key = "correction", role = "fl.correction", gap = "sm" }, {
		line({ t(label, "muted") }),
		ui.node("row", { key = "input", role = "fl.correction.row", gap = "sm" }, {
			ui.node("input", {
				key = "field", role = "fl.command", text = model.command, cursor = model.command_cursor,
				placeholder = placeholder,
			}),
			ui.button("发送", { key = "run", variant = "quiet", actions = { click = "run-command" }, busy = model.talking ~= nil }),
		}),
	})
end

local function primary_button(item: any, variant: string): any
	local action = status.next_action(item)
	local props: any = {
		key = "primary", role = "fl.primary", variant = variant, actions = { click = "primary" },
		disabled = action.key == "none", busy = item.preparing ~= nil,
	}
	if action.key == "task" and status.needs_confirm(item) then
		-- Deliberately no shortcut: a stray `a` must not start this task.
		props.actions = { click = "confirm-task" }
		return ui.button("确认并开始任务", props)
	end
	props.keys = { "a" }
	return ui.button(action.label, props)
end

local function task_card(model: any, item: any, facts: any): any
	local s = status.of(item)
	local children: { any } = {}
	if item.task and item.task.workspace then
		table.insert(children, line({ t("执行 Workspace：", "muted"), t(short_path(model, item.task.workspace), "path") }, { key = "workspace" }))
	end
	local function head(title: string)
		table.insert(children, line({ t(title, "strong") }, { key = "head", role = "fl.task.title" }))
	end
	local function buttons(...)
		table.insert(children, ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, { ... }))
	end
	if s == "task_done" then
		head("任务本轮结果 · 请核对")
		table.insert(children, line({ t("这是任务里 AI 的原话。本轮结束不代表任务完成。", "muted") }))
		local result = item.task and item.task.result
		if result and string.find(result, "%S") then
			table.insert(children, line(result, { key = "result", role = "fl.result" }))
		else
			table.insert(children, line({ t("这一轮没有文字结果，请到任务页查看。", "muted") }))
		end
		buttons(
			primary_button(item, "primary"),
			ui.button("确认完成并归档", { key = "archive-task", variant = "quiet", keys = { "x" }, actions = { click = "archive" } })
		)
	elseif s == "task_waiting" then
		head("任务在等你回复")
		table.insert(children, line("问题在任务页里，回答也在那里进行。"))
		buttons(primary_button(item, "primary"))
	elseif s == "task_closed" then
		head("任务页已关闭")
		table.insert(children, line("任务可能没做完。可以重新打开，或者确认后归档。"))
		buttons(primary_button(item, "primary"))
	else
		head(if s == "task_starting" then "任务启动中" else "任务执行中")
		table.insert(children, line("不用在这里等。任务需要你回复或本轮结束时，这个议题会回到「待处理」。"))
		table.insert(children, line({ t("要补充要求，到任务页里说。这里的内容到不了正在运行的任务。", "muted") }))
		buttons(primary_button(item, "quiet"))
	end
	if item.task and (item.task.new_messages or 0) > 0 then
		table.insert(children, line({ t("任务开始后又有 " .. tostring(item.task.new_messages) .. " 条新消息，不会自动发到任务里。需要的话到任务页里补充。", "warning") }, { key = "task-new" }))
	end
	if s ~= "task_done" and status.kind(item) == "deep" and string.find(facts.draft, "%S") then
		table.insert(children, folded("scope", "执行中的任务", { line(facts.draft, { role = "fl.plan" }) }))
	end
	return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, children)
end

local function task_context(model: any, item: any): any
	local prepared = status.task_context(item)
	local children: { any } = {}
	local function note(text: string, tone: string?, key: string)
		table.insert(children, line({ t(text, tone) }, { key = key }))
	end
	if not prepared then
		note("任务上下文 · 待更新", "strong", "head")
		if status.stale(item) then
			note("议题有新消息，旧的上下文判断不再使用；新判断完成后会重新评估。", "warning", "stale")
		elseif model.mode == "draft" then
			note("编辑中的任务说明不会沿用旧结果；退出编辑后自动重新评估。", "muted", "editing")
		elseif item.context then
			note("任务或议题已变化，旧结果已失效，正在重新准备。", "warning", "stale")
		else
			note("正在为当前任务准备上下文判断，开始前即可在这里查看结果。", "info", "pending")
		end
	elseif prepared.phase == "thread" or prepared.phase == "model" then
		note("任务上下文 · 正在评估", "strong", "head")
		note(if prepared.phase == "thread" then "正在准备消息与材料，再判断本任务缺少什么。"
			else "正在判断是否需要原始材料和相关讨论，不会开始执行任务。", "info", "assessing")
	else
		local failed = prepared.phase == "failed"
		note(if failed then "任务上下文 · 评估失败" else "任务上下文 · 已就绪", "strong", "head")
		local needs = prepared.needs
		if needs then
			local labels = { required = "需要", not_required = "不需要", unknown = "未确定" }
			table.insert(children, ui.kv({
				kv_row("材料需求", labels[needs.materials.choice]),
				kv_row("讨论需求", labels[needs.discussion.choice]),
			}))
		end
		if failed then
			note(prepared.error or "未取得有效的上下文判断，任务尚未开始。", "warning", "error")
			note("未生成可启动的上下文；不会因需求未确定而自动扩大聊天检索。", "muted", "scope")
			table.insert(children, ui.node("row", { key = "retry" }, {
				ui.button("重新评估上下文", { key = "context", variant = "quiet",
					disabled = model.mode == "draft", actions = { click = "retry-context" } }),
			}))
		elseif needs then
			if needs.plan == "none" then
				note("发送任务说明；不额外附加飞书消息、会话定位或历史讨论。", "muted", "scope")
			else
				note("发送任务说明、会话和消息定位；任务中已有当前消息引用时不重复粘贴，否则附上触发消息。", "muted", "scope")
				note("材料内容和完整聊天记录不会自动附上；定位不代表已读取内容。", "muted", "contents")
				if needs.materials.choice == "required" then
					note("材料：仅按任务或材料来源定位补齐所需截图、附件或引用内容。", "muted", "materials")
				end
				if needs.discussion.choice == "required" then
					note("讨论：仅按当前消息补齐相关回复或相邻讨论中的信息缺口，不做无范围聊天检索。", "muted", "discussion")
				else
					note("不要求读取历史讨论，也不默认读取群内其他消息。", "muted", "discussion")
				end
			end
			note("开始时直接复用此结果；任务说明或议题变化后会重新评估。", "muted", "reuse")
		end
	end
	return ui.node("col", { key = "context", role = "fl.task.context", gap = "sm" }, children)
end

local function deep_block(model: any, item: any, facts: any): any
	local stale = status.stale(item)
	local children: { any } = {
		line({ t(if stale then "等待新研判" else "需要深入处理", "strong") }, { key = "head", role = "fl.task.title" }),
	}
	if stale then
		table.insert(children, line({ t("有新消息。下面是上次的判断，新的判断出来前不能使用。", "warning") }, { key = "stale" }))
	end
	table.insert(children, ui.node("editor", {
		key = "draft", role = "fl.draft", text = facts.draft, cursor = model.draft_cursor,
		readonly = stale, maxLines = 7, placeholder = "任务说明",
	}))
	local workspace = status.task_workspace(item)
	local default = model.cfg.settings.workspace
	local display = if workspace ~= "" then workspace elseif default ~= "" then default else "插件数据目录"
	table.insert(children, line({ t("执行 Workspace：", "muted"), t(short_path(model, display), "path"),
		t(if workspace == "" then "（默认）" else "", "muted") }, { key = "workspace", role = "fl.workspace" }))
	table.insert(children, line({ t("可在下方对话修改执行目录；开始任务即确认此目录和上面的任务说明。", "muted") }))
	table.insert(children, task_context(model, item))
	if not stale and status.needs_confirm(item) then
		table.insert(children, ui.node("col", { key = "risk", role = "fl.risk", gap = "xs" }, {
			line({ t(if item.task_workspace_unconfirmed then "旧任务目录无法安全迁移，请重新确认上面的执行 Workspace。"
				else "对方要的动作：" .. item.analysis.judgment.risk, "warning strong") }),
			line({ t("上面的要求只是任务说明，不是权限限制。任务按项目配置运行，有权限时可能真的执行。", "muted") }),
		}))
	elseif not stale then
		table.insert(children, line({ t("确认后在新的任务页运行，开始前可以先改。", "muted") }))
	end
	local buttons: { any } = { primary_button(item, "primary") }
	if status.kind(item) == "deep" and status.can_edit(item) and not stale then
		table.insert(buttons, ui.button("修改要求", { key = "edit", variant = "quiet", keys = { "e" }, actions = { click = "edit" } }))
	end
	table.insert(children, ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, buttons))
	if status.can_adjust(item) then table.insert(children, correction(model, "deep")) end
	return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, children)
end

local function single_reply(model: any, item: any, facts: any): any
	local stale = status.stale(item)
	local children: { any } = {
		line({ t(if stale then "等待新研判" else "回复稿", "strong") }, { key = "head", role = "fl.task.title" }),
	}
	if stale then
		table.insert(children, line({ t("有新消息。下面是上次的判断，新的判断出来前不能使用。", "warning") }, { key = "stale" }))
	end
	if status.editable(item) then
		table.insert(children, ui.node("editor", {
			key = "draft", role = "fl.draft", text = status.reply_text(item, model.target), cursor = model.draft_cursor,
			readonly = stale, maxLines = 7, placeholder = "回复内容",
		}))
	elseif string.find(status.reply_text(item, model.target), "%S") then
		table.insert(children, line(status.reply_text(item, model.target), { key = "draft-text", role = "fl.plan" }))
	end
	local buttons: { any } = {}
	local action = status.next_action(item)
	if action.key ~= "none" then table.insert(buttons, primary_button(item, "primary")) end
	if status.can_edit(item) and not stale then
		table.insert(buttons, ui.button("修改", { key = "edit", variant = "quiet", keys = { "e" }, actions = { click = "edit" } }))
	end
	if #buttons > 0 then
		table.insert(children, ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, buttons))
	end
	if status.can_adjust(item) then table.insert(children, correction(model, "reply")) end
	return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, children)
end

local function next_block(model: any, item: any, facts: any): any
	if item.disposition == "muted" then
		return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, {
			line({ t("已静默", "strong") }, { key = "head", role = "fl.task.title" }),
			line({ t("静默期间仍吸收同话题的新消息作为证据，但不提醒、不曝光未读、不自动分析；到期自动归档。", "muted") }),
			ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, {
				ui.button("解除静默", { key = "unmute-card", actions = { click = "unmute" } }),
				ui.button("归档", { key = "archive-card", variant = "quiet", actions = { click = "archive" } }),
			}),
		})
	end
	if item.disposition == "doing" then return task_card(model, item, facts) end
	local settled = status.settled(item)
	local kind = status.kind(item)
	if settled then
		local children: { any } = {
			line({ t(status.LABELS[status.of(item)][1], "strong") }, { key = "head", role = "fl.task.title" }),
		}
		local targets = item.reply_targets or {}
		if #targets > 0 then
			for _, target in targets do
				table.insert(children, line({ t(tostring(target.chat_name or target.chat_id) .. " · " .. target_state(target)[1], "muted") }))
				if string.find(target_draft(target), "%S") then
					table.insert(children, line(target_draft(target), { role = "fl.plan" }))
				end
			end
		elseif string.find(status.reply_text(item), "%S") then
			table.insert(children, line(status.reply_text(item), { key = "draft-text", role = "fl.plan" }))
		end
		local why = detail.why(item)
		if why then table.insert(children, line({ t(why, "muted") }, { key = "why", role = "fl.context.text" })) end
		return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, children)
	end
	if kind == "deep" then return deep_block(model, item, facts) end
	if kind == "reply" and #(item.reply_targets or {}) > 0 then return reply_targets(model, item, facts) end
	if kind == "reply" then return single_reply(model, item, facts) end
	if kind == "fyi" then
		return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, {
			line({ t("可忽略", "strong") }, { key = "head", role = "fl.task.title" }),
			line({ t(detail.why(item) or "这个议题不用处理。", "muted") }),
			ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, {
				ui.button("归档", { key = "archive-fyi", variant = "quiet", keys = { "x" }, actions = { click = "archive" } }),
				ui.button("静默此 Topic", { key = "mute-fyi", variant = "quiet", keys = { "M" }, actions = { click = "mute" } }),
			}),
		})
	end
	local action = status.next_action(item)
	return ui.node("col", { key = "reply", role = "fl.task", gap = "md" }, {
		line({ t("下一步", "strong") }, { key = "head", role = "fl.task.title" }),
		line({ t("研判完成后，这里会出现回复目标或任务。", "muted") }),
		ui.node("row", { key = "actions", role = "fl.actions", gap = "sm", wrap = true }, {
			primary_button(item, "primary"),
		}),
	})
end

-- Split / merge / mute: durable correction that also invalidates the old
-- session and watermarks in core/update.
local function manual_block(model: any, item: any, facts: any): any?
	if status.settled(item) and item.disposition ~= "muted" then return nil end
	local children: { any } = {}
	local marked = 0
	for _, on in model.marked or {} do if on then marked += 1 end end
	table.insert(children, line({
		t("已标记 " .. tostring(marked) .. " 条消息", if marked > 0 then "accent" else "muted"),
		t(" · 在右侧证据流点「选」标记", "muted"),
	}, { key = "marked" }))
	table.insert(children, ui.node("row", { key = "split", gap = "sm", wrap = true }, {
		ui.button(if marked > 0 then "拆分已标记消息为新 Topic" else "拆分选中消息为新 Topic", {
			key = "split", variant = "quiet", disabled = marked == 0, keys = { "S" },
			title = "拆分后持久记录禁止合回约束，并作废旧研判",
			actions = { click = "split" },
		}),
	}))
	local candidates: { any } = {}
	for _, other in model.topics or {} do
		if other.id ~= item.id and not other.hidden and not status.settled(other) and #candidates < 6 then
			table.insert(candidates, other)
		end
	end
	if #candidates > 0 then
		local buttons: { any } = {}
		for _, other in candidates do
			local caption = topic_title(other)
			table.insert(buttons, ui.button("合并到 " .. text.fit(caption, 16), {
				key = "merge_" .. tostring(other.id), size = "sm", variant = "quiet", title = caption,
				actions = { click = "merge=" .. tostring(other.id) },
			}))
		end
		table.insert(children, line({ t("合并到另一个议题：", "muted") }))
		table.insert(children, ui.node("row", { key = "merge", gap = "xs", wrap = true }, buttons))
	end
	table.insert(children, ui.node("row", { key = "mute", gap = "sm", wrap = true }, {
		ui.button(if item.disposition == "muted" then "解除静默" else "静默此 Topic", {
			key = "mute-manual", variant = "quiet", keys = { "M" },
			actions = { click = if item.disposition == "muted" then "unmute" else "mute" },
		}),
	}))
	return folded("manual", "人工纠偏 · 拆分 / 合并 / 静默", children, true)
end

local function conversation(model: any, item: any): any
	local children = {}
	for _, entry in item.talk or {} do
		table.insert(children, line({
			t(if entry.me then "你  " else "AI  ", if entry.me then "accent" else "info"), entry.text,
		}, { role = "fl.talk" }))
	end
	if model.talking == item.id then
		table.insert(children, line({ t("AI 正在回答…", "info") }))
	end
	return ui.node("col", { key = "conversation", role = "fl.conversation", gap = "sm" }, children)
end

function detail.why(item: any): string?
	local judgment = item.analysis and item.analysis.judgment
	return if judgment and not judgment.manual and judgment.why ~= "" then judgment.why else nil
end

function detail.record(model: any, item: any): any?
	local run = item.analysis.run
	if not run then
		local judgment = item.analysis.judgment
		if not judgment or judgment.manual then return nil end
		local configured_model = model.cfg.settings.model_analysis
		local workspace = model.cfg.settings.workspace
		return folded("run", "研判记录 · 未记录", {
			line({ t("这条研判没有留下记录。下面是当前设置，不一定是当时用的。", "muted") }),
			ui.kv({
				kv_row("模型", if configured_model ~= "" then configured_model else "默认"),
				kv_row("Workspace", { t(if workspace ~= "" then workspace else "插件数据目录", "path") }),
			}),
		})
	end
	local steps, failed = #run.steps + (run.more_steps or 0), 0
	for _, step in run.steps do failed += if step.failed then 1 else 0 end
	local folder = run.cwd and string.match(run.cwd, "([^/]+)/*$")
	local summary = (run.model or "模型未知") .. " · " .. (folder or "目录未知") .. " · "
		.. (if steps > 0 then tostring(steps) .. " 次工具" else "未调用工具")
	local children: { any } = {}
	if steps == 0 then
		table.insert(children, line({ t("没有调用工具，直接根据消息判断。", "muted") }, { key = "no-steps" }))
	end
	for i, step in run.steps do
		table.insert(children, line({
			t(step.tool, "strong"),
			if step.target then " " .. step.target else "",
			if step.failed then t(" 失败", "warning") else "",
		}, { key = "step_" .. tostring(i), role = "fl.run.step" }))
	end
	if (run.more_steps or 0) > 0 then
		table.insert(children, line({ t("还有 " .. tostring(run.more_steps) .. " 次未列出", "muted") }, { key = "more" }))
	end
	local rows = {
		kv_row("模型", (if run.provider then run.provider .. " / " else "") .. (run.model or "未知")),
		kv_row("思考强度", if run.thinking and run.thinking ~= "default" then run.thinking else "默认"),
		kv_row("Workspace", { t(if run.cwd then short_path(model, run.cwd) else "未知", "path") }),
		kv_row("Skills", if run.skills then { t(short_path(model, run.skills), "path") } else "沿用默认配置"),
		kv_row("内容", if run.incremental then "沿用会话，只发送新消息" else "新会话，完整上下文"),
		kv_row("时间", tostring(run.at or "未知") .. " · 用时 " .. tostring(run.seconds or 0) .. " 秒"),
	}
	if (run.cost or 0) > 0 then table.insert(rows, kv_row("费用", string.format("$%.4f", run.cost))) end
	table.insert(children, ui.kv(rows))
	return folded("run", "研判记录 · " .. summary .. (if failed > 0 then " · " .. tostring(failed) .. " 次失败" else ""), children)
end

-- The overlay's read-only conclusion: related history can be inspected without
-- becoming the editable selection.
function detail.preview(model: any, item: any): any
	local children: { any } = {
		line({ t(topic_title(item), "strong") }, { key = "title", role = "fl.summary.title" }),
		line({ t((if item.involvement == "ambient" then "仅群发现" else "涉及我") .. " · " .. tostring(#buckets(item)) .. " 个群 · " .. updated(item), "muted") }, { role = "fl.summary.meta" }),
	}
	local why = detail.why(item)
	if why then table.insert(children, line(why, { role = "fl.context.text" })) end
	local task = item.task
	if task then
		local meta = { t("任务 · " .. tostring(task.phase), "strong") }
		if task.title and task.title ~= "" then table.insert(meta, t(" · " .. tostring(task.title), "muted")) end
		if task.request_id then table.insert(meta, t(" · 请求号 " .. tostring(task.request_id), "muted")) end
		table.insert(children, line(meta))
		if task.workspace and task.workspace ~= "" then
			table.insert(children, line({ t("Workspace ", "muted"), t(short_path(model, task.workspace), "path") }))
		end
		if task.result and string.find(task.result, "%S") then
			table.insert(children, line(task.result, { role = "fl.result" }))
		end
	end
	for _, target in item.reply_targets or {} do
		table.insert(children, ui.node("col", { key = tostring(target.target_id), role = "fl.target", gap = "xs" }, {
			line({ t(tostring(target.chat_name or target.chat_id), "strong"), t(" · " .. target_state(target)[1], target_state(target)[2]) }),
			if string.find(target_draft(target), "%S") then line(target_draft(target), { role = "fl.plan" }) else nil,
		}))
	end
	if #(item.related_topics or {}) > 0 then
		local rows: { any } = {}
		for _, related in item.related_topics do
			table.insert(rows, line({ t(tostring(related.title or related.id), "strong"), t(" · " .. tostring(related.reason or ""), "muted") }))
		end
		table.insert(children, folded("preview-history", "关联历史", rows, true))
	end
	return ui.node("col", { key = "preview", role = "fl.preview", gap = "sm" }, children)
end

function detail.render(model: any, facts: any, wide: boolean): any
	local item = facts.item
	local children = {}
	if item then
		local banner = resolution_banner(item)
		if banner then table.insert(children, banner) end
		table.insert(children, analysis_block(model, item))
		local chip_row = chips(model, item)
		if chip_row then table.insert(children, chip_row) end
		local history = history_block(item)
		if history then table.insert(children, history) end
		if not wide then
			table.insert(children, thread.quote(model, item))
		end
		table.insert(children, next_block(model, item, facts))
		local manual = manual_block(model, item, facts)
		if manual then table.insert(children, manual) end
		local why = detail.why(item)
		if not wide and why and status.kind(item) ~= "fyi" then
			table.insert(children, folded("why", "判断理由", { line(why, { role = "fl.context.text" }) }))
		end
		if not wide then
			local record = detail.record(model, item)
			if record then table.insert(children, record) end
		end
		local quick = status.reply_text(item)
		if status.kind(item) == "deep" and not item.disposition and string.find(quick, "%S") then
			table.insert(children, folded("quick-reply", "先回一句", {
				line(quick, { role = "fl.quick.reply" }),
				ui.button("复制回复", { key = "copy", size = "sm", variant = "quiet", keys = { "c" }, actions = { click = "copy" } }),
			}))
		end
		table.insert(children, conversation(model, item))
	else
		local empty = if model.view == "bot"
			then "这里汇总你通过 " .. views.bot_label(model.cfg.bot_name) .. " 发起的指令与任务（含已处理）。选择一个议题查看原始证据、指令和任务状态。"
			else "选择队列里的一个议题，查看结论、回复目标与跨群证据。"
		table.insert(children, line({ t(empty, "muted") }, { role = "fl.empty" }))
	end
	return ui.node("col", { key = "right", role = "fl.detail", gap = "lg" }, children)
end

return detail
