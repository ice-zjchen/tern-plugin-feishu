import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

// Exercise the actual adapter with synthetic CLI envelopes. Compare only the IM
// command; the caller's executable and profile prefix are separate concerns.
test('history and thread requests preserve time/page boundaries; malformed pages do not advance', () => {
  const module = path => readFileSync(new URL(`../src/${path}.luau`, import.meta.url), 'utf8');
  const dir = mkdtempSync(join(tmpdir(), 'feishu-history-'));
  try {
    const file = join(dir, 'adapter.luau');
    writeFileSync(file, `
local time = assert(loadstring([====[${module('shared/time')}]====]))()
local adapter = assert(loadstring([====[${module('services/lark')}]====]))
local args, response, data, failure
local tern = { kv={get=function() return nil end}, json={decode=function() return {ok=true,identity='user',data=response} end}, process={run=function(command,_,done) args=command;done({status=0,stdout='fixture'}) end} }
setfenv(adapter, setmetatable({require=function(path)
 if path=='tern' then return tern elseif path=='../shared/time' then return time elseif path=='../shared/settings' then return {get=function()return ''end} end
 error('unexpected dependency '..path)
end},{__index=getfenv()}))
local lark = adapter(); local function capture(value,err) data,failure=value,err end
local function flag(name) return args[assert(table.find(args,name))+1] end
response={chats={{chat_id='oc_example'}},has_more=true,page_token='next'}
lark.chats({types='p2p,group',sort='active_time',limit=10,exclude_muted=true,token='prior'},capture)
assert(not failure and data.page_token=='next' and data.chats[1].chat_id=='oc_example');assert(flag('--sort')=='active_time' and flag('--page-token')=='prior' and table.find(args,'--exclude-muted'))
response={messages={{message_id='om_page'}},has_more=false}
lark.chat_messages({chat_id='oc_example',start=0,finish=3600,page_size=80,token='page2'},capture)
assert(not failure and data.messages[1].message_id=='om_page');assert(flag('--order')=='asc' and flag('--page-size')=='50' and flag('--start')=='1970-01-01T00:00:00Z' and flag('--end')=='1970-01-01T01:00:00Z' and flag('--page-token')=='page2')
lark.thread_messages({thread_id='omt_example',token='replies'},capture);assert(not failure and flag('--thread')=='omt_example' and flag('--page-token')=='replies')
response={chats={{name='no identity'}},has_more=true};lark.chats({types='group',sort='create_time',limit=10},capture);assert(not data and failure)
`);
    const result = spawnSync('luau', [file], {encoding:'utf8',timeout:10000});
    assert.ifError(result.error); assert.equal(result.status, 0, result.stdout + result.stderr);
  } finally { rmSync(dir, {recursive:true, force:true}); }
});
