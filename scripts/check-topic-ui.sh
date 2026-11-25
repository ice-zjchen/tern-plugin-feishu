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
local function message(id, chat, title)
 return {id=id, chat_id=chat, chat=chat, chat_type='group', name='测试用户', sender_id='fixture_user', sender_type='user', time='2026-11-25 09:30', content=title, deleted=false, link='', mention=true, via='@我', folded={}, agent='done', analysis={state='reply', pri='P1', summary=title, why='仅供验收', draft='请确认测试结果', risk='', task={title='', prompt=''}}}
end
tern.kv.set('inbox_snapshot',{version=1,items={message('om_fixture_a','验收甲群','验收议题：发布核对'),message('om_fixture_b','验收乙群','验收议题：核对排期')}})
return require('./src/app/host')
LUA
cat > "$work/topic.txt" <<'SCENARIO'
size 1700 960
plugins fixtures
plugins run plugin.tern-plugin-feishu.inbox
plugins expect 发布核对
shot workbench
key t
plugins expect "[验收甲群]"
key Shift+m
key 5
plugins expect 解除静默
shot muted
size 640 820
plugins expect 已静默
shot compact
SCENARIO
cd "$work/workspace"
tern shot "$work/topic.txt" --flat --out "$out"
test -s "$out/workbench.png"
