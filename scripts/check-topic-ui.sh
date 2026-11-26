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
tern.kv.set('settings', {agent_enabled=false, background=false, poll_minutes=0, show_images=false, workspace=tern.plugin.data})
local function message(id, chat, title, time, body)
 return {id=id, chat_id=chat, chat=chat, chat_type='group', name='林夏', sender_id='fixture_user', sender_type='user', time='2026-11-25 '..time, content=body, deleted=false, link='', mention=true, via='@我', folded={}, agent='done', analysis={state='reply', pri='P1', summary=title, why='', draft='', risk='', task={title='', prompt=''}}}
end
local snapshot = require('./src/core/snapshot')
local topics = require('./src/core/topic')
local settings = require('./src/shared/settings')
local cfg = {settings=settings.all(), rules={}, stars={}, now=os.time()}
local model = snapshot.decode({version=1,items={
 message('om_fixture_a','发布群','支付服务灰度发布','09:30','由于超时告警，本轮灰度已暂停。'),
 message('om_fixture_b','客户端群','iOS 登录回归','09:20','登录回归测试通过，等待提审。'),
 message('om_fixture_c','数据平台群','订单导出延迟','09:10','积压订单已处理完，耗时恢复正常。'),
}}, cfg)
local first, second, third = model.topics[1], model.topics[2], model.topics[3]
topics.commit_progress(first, {{summary='超时告警触发，灰度暂停。', evidence={{chat_id='发布群',message_id='om_fixture_a'}}}})
topics.mark_read(first)
topics.add_message(first, {message_id='om_restart', chat_id='测试群', chat_name='测试群', chat_type='group', create_time='2026-11-25 11:45', content='灰度已经重启，目前仍在观察错误率。', sender={id='fixture_qa',name='周敏',sender_type='user'}})
topics.commit_progress(first, {{summary='灰度重启，错误率仍在观察中。', evidence={{chat_id='测试群',message_id='om_restart'}}}})
topics.commit_progress(second, {{summary='回归测试通过，等待提审。', evidence={{chat_id='客户端群',message_id='om_fixture_b'}}}})
second.followed = true
third.shelved = 'always'
if not tern.kv.get('inbox_snapshot') then tern.kv.set('inbox_snapshot', snapshot.encode(model)) end
return require('./src/app/host')
LUA
cat > "$work/topic.txt" <<'SCENARIO'
size 1700 960
plugins fixtures
plugins run plugin.tern-plugin-feishu.inbox
plugins expect 灰度重启
shot workbench
click "[data-role=\"fl.more\"]"
plugins expect 收起至下次进展
shot marking-options
key Escape
key s
plugins expect 登录回归
shot following
key s
plugins expect 订单导出延迟
shot shelved
key s
key j
plugins expect 登录回归
key k
plugins expect 灰度重启
key t
shot evidence
key Escape
size 640 820
shot compact
plugins expect 全部议题
SCENARIO
cd "$work/workspace"
tern shot "$work/topic.txt" --flat --out "$out"
test -s "$out/workbench.png"
