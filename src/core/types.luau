--!strict
-- The workbench's data model. A Topic is one semantic issue gathered across
-- chats: its messages live in per-chat buckets, its outward replies live in
-- per-target reply states, and its lifecycle lives in `analysis`, `disposition`
-- and `task`. Nothing here is Tern-specific.
local chunker = require("./chunker")

export type Pri = "P0" | "P1" | "P2" | "P3"
export type Kind = "fyi" | "reply" | "deep"

-- Where an analysis thinks an outward reply belongs. The draft itself is never
-- generated from cross-chat context; it is filled by the per-target draft call.
export type ReplyTargetHint = { chat_id: string, reply_to_id: string, why: string }

-- What AI (or you, `manual`) decided about a topic.
export type Judgment = {
	kind: Kind,
	pri: Pri,
	summary: string,
	why: string,
	-- Legacy/migrated single-target display only. Live drafts live on targets.
	draft: string,
	risk: string,
	task: { title: string, prompt: string, workspace: string },
	manual: boolean,
	targets: { ReplyTargetHint }?,
}

export type Phase = "queued" | "running" | "failed" | "done"

export type Analysis = {
	phase: Phase,
	-- Bumped on every start; a result carrying an older one is dropped.
	gen: number,
	stage: string?,
	resumed: boolean?,
	judgment: Judgment?,
	error: string?,
	session: string?,
	-- Not before this time: a chat still moving gets a moment to finish.
	settle_at: number?,
	-- Found by loading older pages: analyzed only once selected.
	backlog: boolean,
	-- Analyze even though a rule keeps this chat from AI.
	force: boolean,
	-- New messages arrived during a running turn.
	reanalyze: boolean,
	-- You asked to stop this running turn; its result is reported as stopped. Not persisted.
	stopping: boolean?,
	run: any,
}

-- nil: open. Persisted per topic, so these strings are a storage format.
-- `muted` silences a topic without settling it: no exposure, notification or
-- Workspace analysis, but it stays in 可忽略 until unmuted or archived.
export type Disposition = "handoff" | "snoozed" | "doing" | "archived" | "replied" | "muted"

export type TaskPhase = "starting" | "working" | "waiting" | "done" | "closed"

export type Task = {
	phase: TaskPhase,
	-- What the tab last said, with any <reply> block removed.
	result: string?,
	-- The raw text, to tell a new result from the same one.
	raw: string?,
	-- Messages that arrived after the task started.
	new_messages: number,
	request_id: number?,
	revision: number?,
	workspace: string?,
	default_workspace: string?,
	task_text: string?,
	title: string?,
	-- Started on its own after a bot command; the window opens it without a workbench.
	auto: boolean?,
}

export type ThreadMessage = {
	id: string,
	sender: string,
	time: string,
	content: string,
	deleted: boolean,
	mine: boolean,
	-- Provenance for routing and selectors; never required by the core.
	chat_id: string?,
	sender_id: string?,
	sender_type: "user" | "bot" | "unknown"?,
	mention: boolean?,
	trigger: boolean?,
	at_all: boolean?,
	starred: boolean?,
	-- The message's own link; a reply target copies this exact value.
	link: string?,
	images: { string }?,
	root_id: string?,
	parent_id: string?,
}

export type Talk = { me: boolean?, text: string }

export type TaskContext = {
	gen: number, revision: number, task: string,
	phase: "thread" | "model" | "ready" | "failed",
	prompt: string?, needs: any, error: string?,
}

-- One chat's slice of a topic. `watermark` is the last message id whose content
-- was successfully fed to the Workspace analysis, never a collection pointer.
export type ChatBucket = {
	chat_id: string,
	chat_name: string,
	chat_type: string,
	message_ids: { string },
	trigger_ids: { string },
	latest_time: string,
	latest_link: string?,
	unread_count: number,
	watermark: string?,
	messages: { ThreadMessage },
}

export type TopicSignals = {
	mentions_me: boolean,
	has_dm: boolean,
	has_bot_cmd: boolean,
	at_all: boolean,
	starred_count: number,
	participants: { string },
	participant_ids: { string },
	entities: { string },
}

export type RelatedTopic = { id: string, title: string, settled_at: string, reason: string }

-- One accepted change to a topic's understanding, pointing at the exact source
-- message it was derived from. `at` is the source message time, never local now.
-- Both evidence ids are checked against the topic's own buckets, so the UI can
-- always show the real conversation behind the claim. `seq` is the durable
-- acceptance identity, assigned once and never reused, so a reader checkpoint
-- survives equal source times and the bounded history cap.
export type ProgressEvidence = { chat_id: string, message_id: string }
export type ProgressEntry = { summary: string, at: string, evidence: { ProgressEvidence }, seq: number? }

-- The reader's bookmarks over the observed feed. Shelf ids are storage format.
export type Shelf = "all" | "following" | "shelved" | "history"

-- Nature-based topic categories aligned with daily leadership/product/tech workflow.
export type TopicCategory = "decision" | "customer" | "oncall" | "delivery" | "issue" | "intel"
-- `until_progress` is cleared by the next accepted change; `always` waits for an
-- explicit restore. Persisted strings.
export type Shelved = "until_progress" | "always"

export type ReplyStatus = "handoff" | "replied" | "dismissed"

-- One outward reply. A copy/jump only moves it to `handoff`; detecting your own
-- message records `spoken` as a clue and never changes `status`.
export type ReplyTarget = {
	target_id: string,
	chat_id: string,
	chat_name: string,
	reply_to_id: string,
	link: string?,
	draft: string,
	edit: string?,
	cited_chat_ids: { string },
	status: ReplyStatus?,
	handoff_at: number?,
	spoken: string?,
	based_on_revision: number?,
}

export type Topic = {
	id: string,
	-- Changes when a confirmed task's inputs change.
	revision: number,
	-- Bumped by split, merge, mute and unmute: stale analysis callbacks are dropped.
	context_epoch: number,
	title: string,
	created_at: string,
	updated_at: string,
	buckets: { [string]: ChatBucket },
	signals: TopicSignals,
	-- Whether something in it asks for you (`direct`) or the group merely discussed it.
	involvement: "direct" | "ambient",
	-- Settled topics this one continues; settled topics are never reopened.
	related_topics: { RelatedTopic },
	-- Ordered accepted changes, oldest first; the last one is the current
	-- understanding. Absent on topics whose history predates it: migration and
	-- ordinary observation never invent entries.
	progress: { ProgressEntry }?,
	-- The durable high-water acceptance identity. Never lowered, so trimmed
	-- entries keep their identity meaningful for the reader checkpoint.
	progress_seq: number?,
	-- The highest progress `seq` the reader has seen. nil means no checkpoint:
	-- the existing trail is the baseline and newly accepted changes are new.
	read_progress: number?,
	-- Reader bookmarks over the feed; never used for scope or authorization.
	followed: boolean?,
	shelved: Shelved?,
	-- Optional nature category assigned at topic creation (or updated on clear pivot).
	category: TopicCategory?,
	-- Recall pool lifecycle: moved to historical pool after continuous coverage
	-- without new messages (`dormant_at`), or when all sources exited monitoring
	-- (`observation_stopped`). Never implies business completion.
	dormant_at: string?,
	observation_stopped: boolean?,
	-- Active manual corrections awaiting locked-target progress re-evaluation.
	pending_reeval: { [string]: string }?,
	-- Explicitly admitted `unchanged` evidence. Absent means unknown (legacy or
	-- never adjudicated); it must never be inferred from unreferenced messages.
	checked: { CheckedMessage }?,
	resolution_hint: string?,
	reply_targets: { ReplyTarget },

	analysis: Analysis,
	disposition: Disposition?,
	task: Task?,
	-- Set once when muted; evidence never extends it. Cleared on unmute/archive.
	muted_until: number?,
	-- Reply edits live on reply_targets; only task inputs live here.
	edits: { task: string?, workspace: string? },
	task_workspace_unconfirmed: boolean?,
	talk: { Talk },
	-- Last derived read state across buckets; nil means partially unknown.
	is_read: boolean?,
	-- Why a settled topic came back in the old model; retained as provenance.
	reopened: string?,

	-- Dedicated app profile that authenticated the command; independent of source.
	bot_profile: string?,
	-- What you asked for when you @-ed the bot; analysis takes it as your own words.
	instruction: string?,
	-- Started by a bot command, without a workbench confirmation.
	auto_task: boolean?,
	-- Not saved: jumps the queue past settling, backlog, concurrency and pauses.
	urgent: boolean?,

	-- Derived on every rule pass, never stored.
	hidden: boolean,
	no_agent: boolean,
	-- A relevance check is running for a task start (its generation).
	preparing: number?,
	-- A thread fetch is in flight.
	loading_thread: boolean?,
	thread_gen: number?,
	thread_error: string?,
	preparation: any,
	-- Context assessment belongs to the deep-task card, before confirmation. Transient.
	context: TaskContext?,
}

export type Undo = { kind: "triage", id: string, previous: Disposition? }
	| { kind: "rule", id: string, chat_id: string, previous: any }

export type Cursor = { token: string?, since: number?, paged: boolean?, exhausted: boolean? }

export type Image = { path: string?, failed: boolean?, pending: boolean?, blob: any }

-- A unit waiting for Topicizer. The chunker is the single canonical shape.
export type ClusterMessage = chunker.PendingMessage
export type MessageCluster = chunker.MessageCluster

-- Persistent manual corrections: forbidden re-merges and routing overrides.
export type SplitConstraints = {
	pairs: { { a: string, b: string, reason: string? } },
	thread_route_overrides: { [string]: string },
}

-- A message body already committed, with enough provenance to evict it only
-- after both the committed history interval and the search lookback pass it.
export type SeenMessage = { chat_id: string, time: string }

-- Per-source collection coverage boundary and latest error state.
export type SourceCoverage = {
	chat_id: string,
	chat_name: string?,
	start: string?,
	watermark: string?,
	error: string?,
	last_error_at: number?,
	stopped: boolean?,
}

-- Bounded receipt metadata for an ignored (`noise`) message. Original message
-- bodies live in a separate bounded cache (7 days / 1,000 items / 4 MiB), never
-- inside the hot snapshot.
export type NoiseReceipt = {
	id: string,
	chat_id: string,
	chat_name: string?,
	chat_type: string?,
	time: string,
	judged_at: number,
	link: string?,
	sender_name: string?,
	reason: string?,
}

-- A single unit quarantined into 「未判定」 after 3 content/protocol failures
-- on the same frozen input.
export type QuarantinedUnit = {
	id: string,
	unit: MessageCluster,
	reason: string,
	failures: number,
	failed_at: number,
	frozen_key: string,
	topic_id: string?,
}

-- A message explicitly adjudicated `unchanged` for one topic. Only durable
-- markers written at admission appear here; a missing progress citation is never
-- treated as evidence of an unchanged check.
export type CheckedMessage = {
	id: string,
	chat_id: string,
	chat_name: string,
	time: string,
	link: string?,
	sender_name: string?,
	judged_at: number,
}

-- Durable audit record of a manual 「其实相关」 correction on `noise` or `unchanged`.
export type CorrectionReceipt = {
	id: string,
	message_id: string,
	chat_id: string,
	from_state: "noise" | "unchanged",
	original_topic_id: string?,
	target_topic_id: string,
	corrected_at: number,
	reeval_status: "pending" | "done" | "missing_body",
	reeval_error: string?,
}

-- Per frozen input: 0 requests a solo retry; positive counts only solo content failures.
export type UnitFailure = {
	frozen_key: string,
	count: number,
	reason: string?,
}

-- One outstanding manual body reread. `gen` is monotonic per model; a response
-- must echo it so two reads of the same message cannot land out of order.
export type ReviewRequest = {
	gen: number,
	chat_id: string,
	reread: boolean,
}

-- A fetched or attempted body for an ignored/unchanged message. Transient:
-- the bounded body cache itself lives outside the hot snapshot.
export type ReviewBody = {
	chat_id: string?,
	message: any,
	error: string?,
	gen: number?,
	at: number?,
	pending: boolean?,
}

-- Settings, rules and stars as of this dispatch: the core never reads storage.
export type Config = {
	settings: { [string]: any },
	rules: { [string]: { mode: string, name: string } },
	stars: { { id: string, name: string } },
	now: number,
	home: string?,
	-- A workbench pane is open; without one, work runs only if background is allowed.
	visible: boolean?,
	-- Your open_id as the dedicated bot app sees you, once bound; nil disables commands.
	bot_owner: string?,
	bot_id: string?,
	bot_name: string?,
}

export type Model = {
	topics: { Topic },
	cfg: Config,
	me: string?,
	view: string,
	-- 全部 / 涉及我 / 仅群发现 / 跨群, applied on top of the stage view.
	filter: string,
	-- Optional category filter ("all" | TopicCategory). Persisted.
	category: string?,
	-- Disclosure state for the source picker, never persisted.
	sources_open: boolean?,
	-- Two-step confirmation for manual re-clustering. Transient, never saved.
	confirm_recluster: boolean?,
	-- Reader shelf: 全部议题 / 关注 / 已收起. Persisted; independent of `filter`.
	shelf: Shelf,
	-- Which topic has its progress-expansion open. Transient, never saved.
	more_for: string?,
	-- Right pane: per-chat groups or one timeline.
	thread_view: string,
	-- Selected reply target inside the selected topic. Persisted.
	target: string?,
	person: string?,
	selected: string?,
	-- A phone-width pane shows the selected topic instead of the queue. Not saved.
	reading: boolean?,
	page: string?,
	mode: string?,
	command: string,
	command_cursor: number,
	draft_cursor: number,
	settings_cursor: string,
	field_cursor: number,
	log: { { t: string, who: string, text: string } },
	flash: string?,
	undo: Undo?,
	problem: string?,
	-- Transient, never saved: the omp workspace fallback is reported again on the next turn.
	runtime_warning: string?,
	-- The last workbench event write failure; the next successful write clears it. Not saved.
	event_warning: string?,
	loading: boolean,
	loading_more: boolean,
	last_refresh: number?,
	backlog_marked: boolean,
	agenda: any,
	chat_settings: { [string]: any }?,
	cursors: { [string]: Cursor },
	dialog: string?,
	talking: string?,
	images: { [string]: Image },
	gen: number,
	-- Once a load has succeeded the queue is worth keeping; before that nothing is saved.
	loaded: boolean,
	wake_at: number?,
	fetch_gen: number?,
	queue_enabled: boolean?,
	chat_request: any,
	-- Collection progress, independent of topic state.
	-- A chat's boundary only advances when its history interval was fully committed.
	chat_watermarks: { [string]: string },
	-- Next chat-list page token for the rotation; nil starts from the beginning.
	chat_rotation: string?,
	topic_seq: number,
	pending_clusters: { [string]: MessageCluster },
	split_constraints: SplitConstraints,
	-- Message bodies already persisted, for source dedupe. Never bot authorization.
	seen_message_ids: { [string]: SeenMessage },
	-- Noise decisions kept until they pass history and search retention.
	-- Legacy entries are ISO/local time strings; new entries are NoiseReceipt.
	noise_receipts: { [string]: any },
	-- First-open onboarding completion; existing upgraded snapshots set true.
	onboarding_done: boolean?,
	-- Per-source continuous coverage boundaries and latest fetch errors.
	source_coverage: { [string]: SourceCoverage }?,
	-- Pipeline health metrics (persisted where meaningful across reloads).
	last_cluster_at: number?,
	cluster_fail_streak: number?,
	-- Single-unit content/protocol failure counts and quarantined 「未判定」 units.
	unit_failures: { [string]: UnitFailure }?,
	quarantined: { [string]: QuarantinedUnit }?,
	-- Durable user correction receipts and monotonic ID counter.
	corrections: { CorrectionReceipt }?,
	correction_seq: number?,
	-- Request generation is durable; the in-flight lease is process-local.
	cluster_gen: number,
	cluster_request: any,
	-- A service failure parks its original plan until the shared deadline.
	-- The snapshot references pending message IDs rather than duplicating bodies.
	cluster_retry_batch: any,
	cluster_backoff_until: number?,
	cluster_backoff_step: number?,
	cluster_auth_paused: string?,
	cluster_split_limit: number?,
	drafting: { [string]: any },
	-- The binding code and listener error are transient. Accepted command IDs are
	-- checkpointed to prevent event redelivery from starting a second task.
	bot_code: string?,
	bot_problem: string?,
	bot_seen: { [string]: boolean }?,
	-- Bot events waiting for their ordinary message to be persisted. Transient.
	bot_pending: { [string]: any }?,
	-- Transient multi-select for disambiguation commands. Not saved.
	marked: { [string]: boolean }?,
	-- Review panels and a body reread in flight. All transient, never saved.
	health_open: boolean?,
	review_open: boolean?,
	review_gen: number?,
	review_requests: { [string]: ReviewRequest }?,
	review_bodies: { [string]: ReviewBody }?,
	-- Accumulated page counts for each bounded review list; reset on close.
	review_page_ignored: number?,
	review_page_undecided: number?,
	review_page_unchanged: number?,
	review_page_targets: number?,
	-- The ignored or unchanged message currently choosing a correction target.
	review_pick: {
		message_id: string,
		chat_id: string,
		from_state: "noise" | "unchanged",
		original_topic_id: string?,
		chat_name: string?,
		time: string?,
	}?,
}

return {}
