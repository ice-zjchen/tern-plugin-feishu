#!/bin/sh
# Render the installed workbench code against synthetic legacy data. Never use the
# user's Tern daemon, business workspace, CLI identity, model, or task pages.
set -eu
root=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/topic-ui.XXXXXX")
trap 'rm -rf "$work"' EXIT HUP INT TERM
out=${1:-"$work/shots"}
mkdir -p "$out"; out=$(cd "$out" && pwd)
export TERN_CONFIG_DIR="$work/config" TERN_DAEMON_SOCKET="$work/daemon.sock" STENCIL_LOG_DIR="$work/logs"
export STENCIL_FIXTURE_ROOT="$work/root"
plugin="$work/crates/plugins/fixtures/tern-plugin-feishu"
mkdir -p "$plugin" "$STENCIL_FIXTURE_ROOT/goldens" "$work/plugins" "$work/workspace" "$STENCIL_LOG_DIR"
ln -s "$work/crates/plugins/fixtures" "$work/plugins/fixtures"
cp -R "$root/src" "$root/prompts" "$root/styles" "$root/plugin.toml" "$root/window.luau" "$plugin/"
cat > "$plugin/host.luau" <<'LUA'
local tern = require('tern')
tern.kv.set('cli', '/usr/bin/false'); tern.kv.set('agent', '/usr/bin/false')
tern.kv.set('settings', {agent_enabled=false, background=false, poll_minutes=0, show_images=false, workspace=tern.plugin.data, chat_scope='whitelist', chat_whitelist='发布群,测试群,客户端群,数据平台群'})
local function message(id, chat, title, time, body)
 return {id=id, chat_id=chat, chat=chat, chat_type='group', name='林夏', sender_id='fixture_user', sender_type='user', time='2026-11-25 '..time, content=body, deleted=false, link='', mention=true, via='@我', folded={}, agent='done', analysis={state='reply', pri='P1', summary=title, why='', draft='', risk='', task={title='', prompt=''}}}
end
local snapshot = require('./src/core/snapshot')
local topics = require('./src/core/topic')
local chunker = require('./src/core/chunker')
local settings = require('./src/shared/settings')
local cfg = {settings=settings.all(), rules={}, stars={}, now=os.time()}
local model = snapshot.decode({version=1,items={
 message('om_fixture_a','发布群','支付服务灰度发布','09:30','由于超时告警，本轮灰度已暂停。'),
 message('om_fixture_b','客户端群','iOS 登录回归：新版本切换账号后的授权与会话恢复','09:20','登录回归测试通过，等待提审。'),
 message('om_fixture_c','数据平台群','订单导出延迟','09:10','积压订单已处理完，耗时恢复正常。'),
}}, cfg)
local first, second, third = model.topics[1], model.topics[2], model.topics[3]
topics.commit_progress(first, {{summary='超时告警触发，灰度暂停。', evidence={{chat_id='发布群',message_id='om_fixture_a'}}}})
topics.mark_read(first)
for i = 1, 8 do
 topics.add_message(first, {message_id='om_sample_'..i, chat_id='发布群', chat_name='发布群', chat_type='group', create_time=string.format('2026-11-25 10:%02d',i), content='第 '..i..' 轮灰度采样：支付确认链路正在核对，请以发布群的最终通知为准。', sender={id='fixture_ops',name='值班同学',sender_type='user'}})
end
topics.add_message(first, {message_id='om_restart', chat_id='测试群', chat_name='测试群', chat_type='group', create_time='2026-11-25 11:45', content='灰度已经重启，目前仍在观察错误率。', sender={id='fixture_qa',name='周敏',sender_type='user'}})
topics.commit_progress(first, {{summary='灰度重启，错误率仍在观察中。', evidence={{chat_id='测试群',message_id='om_restart'}}}})
topics.commit_progress(second, {{summary='回归测试通过，等待提审。', evidence={{chat_id='客户端群',message_id='om_fixture_b'}}}})
second.followed = true
third.shelved = 'always'
-- Pipeline health: one source succeeded, one failed after its last watermark,
-- one pending unit and one quarantined unit, plus an ignored message receipt.
model.onboarding_done = true
model.me = 'ou_fixture_me'
model.last_cluster_at = os.time() - 600
model.cluster_fail_streak = 0
model.source_coverage = {
 ['发布群']={chat_id='发布群',chat_name='发布群',start='2026-11-20T00:00:00Z',watermark='2026-11-25T09:50:00Z',error='分页请求超时（HTTP 500），未推进历史边界。'},
 ['测试群']={chat_id='测试群',chat_name='测试群',start='2026-11-20T00:00:00Z',watermark='2026-11-25T16:00:00Z'},
}
model.chat_watermarks = {['发布群']='2026-11-25T09:50:00Z',['测试群']='2026-11-25T16:00:00Z'}
first.checked = {
 {id='om_checked_1', chat_id='测试群', chat_name='测试群', time='2026-11-25 11:10', link='', sender_name='周敏', judged_at=os.time()},
}
local function cli_message(id, chat, time, body, sender_id)
 return {message_id=id, chat_id=chat, chat_name=chat, chat_type='group', create_time='2026-11-25 '..time,
  content=body, sender={id=sender_id or 'fixture_ops', name='值班同学', sender_type='user'}, message_app_link=''}
end
local function cluster_of(chat, messages)
 return chunker.clusters(messages, {chat_id=chat, chat_name=chat, chat_type='group', me='ou_fixture_me', mention=false, generation=1})
end
local pending = cluster_of('发布群', {
 cli_message('om_pending_1', '发布群', '10:10', '发布群新消息，等待归集。'),
})
for _, unit in pending do model.pending_clusters[unit.cluster_id] = unit end
model.noise_receipts = {
 om_noise={id='om_noise',chat_id='水群',chat_name='水群',chat_type='group',time='2026-11-25 10:00',judged_at=os.time(),reason='与议题无关的闲聊'},
}
local quarantined = cluster_of('测试群', {
 cli_message('om_quarantined_1', '测试群', '11:50', '疑似另一轮回归结论。', 'fixture_qa'),
})
model.quarantined = {
 ['测试群:q1']={id='测试群:q1',reason='归集响应不是 JSON 对象（已连续 3 次）',failures=3,failed_at=os.time(),frozen_key='fixture',unit=quarantined[1] or {}}
}
tern.kv.set('inbox_snapshot', snapshot.encode(model))
return require('./src/app/host')
LUA
cat > "$work/topic.txt" <<'SCENARIO'
size 1700 960
plugins fixtures
plugins run plugin.tern-plugin-feishu.inbox
plugins expect 灰度重启
plugins expect 部分完成
plugins expect 采集至
plugins expect 已忽略
plugins expect 未判定
plugins expect 已检查、无变化
shot workbench
click "[data-role=\"fl.health.scope.toggle\"]"
plugins expect 分页请求超时
shot health-sources
click "[data-role=\"fl.health.scope.toggle\"]"
click "[data-role=\"fl.review.toggle\"]"
wait 300
plugins expect 当前无法核实
plugins expect 重读原文
click "[data-role=\"fl.review.reread\"]"
wait 400
plugins expect 当前无法核实原文
click "[data-role=\"fl.review.correct\"]"
plugins expect 选择要归入的议题
shot review-pick
key Escape
plugins expect "失败 3 次：归集响应不是 JSON 对象"
click "[data-role=\"fl.review.retry\"]"
plugins expect "待判定 2"
plugins expect 没有未判定单元
shot review-quarantine
click "[data-role=\"fl.review.toggle\"]"
click "[data-role=\"fl.more\"]"
plugins expect 收起至下次进展
shot marking-options
key Escape
key s
plugins expect 登录回归
shot following
key s
plugins expect 订单导出延迟
plugins expect 未识别到新进展
shot shelved
key s
key j
plugins expect 登录回归
key k
plugins expect 灰度重启
key t
shot evidence
click "[data-role=\"fl.nav.source.toggle\"]"
plugins expect 仅群发现
shot sources
key q
size 1024 768
wait 600
plugins expect 查看原始消息
shot split
click "[data-role=\"fl.evidence\"] button"
# Wait for the host event to commit, not for simulated animation time.
plugins expect 正在查看原始消息
shot transcript
key Escape
key Escape
size 640 820
wait 600
plugins expect 全部议题
shot compact
size 390 780
wait 600
shot phone-list
click "[data-role=\"fl.queue.title\"]"
plugins expect 查看原始消息
shot phone-reader
key Escape
SCENARIO
cd "$work/workspace"
tern shot "$work/topic.txt" --flat --out "$out"
test -s "$out/workbench.png"
node - "$out" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const snapshot = name => JSON.parse(fs.readFileSync(path.join(process.argv[2], `${name}.layout.json`)));
function geometry(shot) {
  const surface = shot.elements.find(e => e.path.split('>').at(-1).startsWith('div.sf-region.sf-main'));
  assert(surface, 'native workbench surface missing');
  const children = parent => shot.elements.filter(e => e.visible && e.nth.slice(0, e.nth.lastIndexOf('>')) === parent.nth);
  const [header, body] = children(surface);
  return {header: header.rect, panes: children(body).map(e => e.rect)};
}
for (const suffix of ['', '-dark']) {
  const {panes} = geometry(snapshot(`workbench${suffix}`));
  assert.equal(panes.length, 3);
  assert(panes[0][2] >= 270 && panes[1][2] >= 520 && panes[2][2] >= 320, 'desktop pane squeezed below reading width');
  assert.equal(geometry(snapshot(`split${suffix}`)).panes.length, 2);
  for (const name of ['compact', 'phone-list']) {
    const shot = snapshot(name + suffix);
    const g = geometry(shot);
    assert.equal(g.panes.length, 1, 'phone should show only the list');
    assert(g.header[3] <= 120, 'collapsed navigation consumed a third control row');
    assert(g.panes[0][2] >= shot.viewport.width - 40, 'phone list narrower than its pane');
  }
  assert(snapshot(`transcript${suffix}`).elements.some(e => e.visible && e.path.endsWith('div.sf-ov-body')), 'full transcript did not open');
}
JS
