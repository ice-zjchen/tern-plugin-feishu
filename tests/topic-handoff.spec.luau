--!strict
-- Topic migration must not relax confirmation or change durable v2 task identity.
local t = require('./t')
local update = require('../src/core/update')
local snapshot = require('../src/core/snapshot')
local schema = require('../src/shared/schema')
local status = require('../src/core/status')
local types = require('../src/core/types')

local function fixture(): (types.Model, types.Topic)
 local settings: {[string]: any} = {}
 for _, field in schema.FIELDS do settings[field.id] = field.default end
 settings.background, settings.agent_enabled, settings.workspace = false, false, '/workflow'
 local model = assert(snapshot.decode({version=1, selected='om_source', items={{id='om_source', chat_id='oc_group', chat='发布群', chat_type='group', name='用户', sender_id='ou_source', sender_type='user', time='2026-11-25 12:30', content='发版前核对', deleted=false, mention=true, via='@我', folded={}, agent='done', analysis={state='deep',pri='P1',summary='核对',why='风险操作',risk='需要审批',draft='',task={title='核对',prompt='检查发布单'}}}}}, {settings=settings, rules={},stars={},now=1794000000}))
 local m = model.topics[1]
 model.selected = m.id
 return model, m
end

local function effects(out: {update.Effect}, kind: string): {any}
 local list = {}; for _, e in out do if e.type == kind then table.insert(list,e) end end; return list
end
local function action(model: types.Model, name: string): {update.Effect}
 return (update.apply(model,{type='action',name=name}))
end

t.test('migrated risk requires explicit approval of its current task and target directory', function()
 local model,m = fixture()
 m.context={gen=0,revision=m.revision,task=status.task_text(m),phase='ready',prompt='fixture prompt',needs={plan='none'}}
 t.eq(#effects(action(model,'primary'),'write-task'),0)
 t.eq(m.disposition,nil)
 local writes=effects(action(model,'confirm-task'),'write-task'); t.eq(#writes,1)
 t.eq(writes[1].id,'om_source'); t.eq(writes[1].default_workspace_setting,'/workflow'); t.eq(writes[1].prompt,'fixture prompt')
end)

t.test('changing default workspace after manual task preparation refuses publication', function()
 local model,m=fixture(); local requests=effects(action(model,'open-task'),'prepare'); t.eq(#requests,1)
 model.cfg.settings.workspace='/changed'
 local out=update.apply(model,{type='prepared',id=m.id,gen=requests[1].gen,revision=m.revision,prompt='stale context'})
 t.eq(#effects(out,'write-task'),0); t.eq(m.disposition,nil)
end)

t.test('only the matching task attempt records a result, once, against the original id', function()
 local model,m=fixture()
 m.disposition='doing'; m.task={phase='working',new_messages=0,request_id=7,revision=2,task_text='已确认的任务',workspace='/target',default_workspace='/workflow'}
 local state={version=2,matter_id='om_source',revision=2,request_id=6,state='done',result='上次结果'}
 local function poll(): {any} return effects((update.apply(model,{type='tasks',tasks={om_source=state}})),'workbench-event') end
 t.eq(#poll(),0); t.eq((m.task :: types.Task).phase,'working')
 state.request_id,state.result=7,'本次结果'; local accepted=poll(); t.eq(#accepted,1)
 local ev=accepted[1].event; t.eq(ev.matter_id,'om_source'); t.eq(ev.workspace,'/workflow'); t.eq(ev.data.execution_workspace,'/target'); t.eq(ev.data.final,'本次结果'); t.eq(#poll(),0)
end)

t.done()
