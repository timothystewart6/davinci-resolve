-- Run from repository root with lua tests/mock-tests.lua (or texlua).
local logs = {}
local originalPrint, originalGetenv = print, os.getenv
print = function(...) local a = {}; for i = 1, select('#', ...) do a[i] = tostring(select(i, ...)) end; logs[#logs+1] = table.concat(a, '\t') end
os.getenv = function() return nil end -- never write a report during mocks
local function logContains(s)
    for _, l in ipairs(logs) do if l:find(s, 1, true) then return true end end
    return false
end
local function input(id, name, control)
    return {GetAttrs = function() return {INPS_ID=id, INPS_Name=name, INPS_DataType='Number', INPID_InputControl=control} end}
end
local calls = 0
local node = {
    GetAttrs = function() return {TOOLS_Name='RenamedNode', TOOLS_RegID='mock.FaceRefinement'} end,
    GetInputList = function() return {a=input('MockAction','Mock action','ButtonControl'), b=input('Strength','Strength','SliderControl')} end,
    SetInput = function(_, id, val, frame) assert(id=='MockAction' and val==1 and frame==12); calls=calls+1; return true end
}
local rendering = false
comp = {
    ActiveTool=node, CurrentTime=12,
    GetAttrs=function() return {COMPB_Rendering=rendering, COMPN_GlobalStart=0, COMPN_GlobalEnd=24} end,
    SetActiveTool=function(_, t) assert(t==node) end,
    CurrentFrame={ViewOn=function(_, t, v) assert(t==node and v==1) end},
    GetToolList=function() return {node} end
}
local function item(name, start, hasComp)
    return {GetName=function() return name end, GetStart=function() return start end, GetEnd=function() return start+10 end,
      GetFusionCompCount=function() return hasComp and 1 or 0 end, GetFusionCompByIndex=function(_, n) assert(n==1); return comp end}
end
local tl = {GetName=function() return 'Mock timeline' end, GetTrackCount=function() return 2 end,
 GetItemListInTrack=function(_, typ, idx) assert(typ=='video' and idx==1); return {item('Later', 20, true),item('Earlier',0,false)} end}
resolve = {GetVersionString=function() return '21.mock' end,
 GetProjectManager=function() return {GetCurrentProject=function() return {GetCurrentTimeline=function() return tl end} end} end}
assert(loadfile('Inspect Face Refinement.lua'))()
assert(logContains('Registry ID: mock.FaceRefinement'))
assert(logContains('MockAction\tMock action\tNumber\tButtonControl'))
assert(calls==0)
logs={}
assert(loadfile('Inventory Face Refinement.lua'))()
assert(logContains('001 | Earlier | 0-10 | No matching node'))
assert(logContains('002 | Later | 20-30 | comp 1: RenamedNode (mock.FaceRefinement)'))
assert(logContains('1 candidate clips, 1 no match, 0 errors'))
assert(calls==0)
local run=assert(loadfile('test-action.lua'))()
assert(not pcall(run, 'wrong', 'MockAction', 'Mock action'))
assert(not pcall(run, 'mock.FaceRefinement', 'Strength', 'Strength'))
assert(not pcall(run, 'mock.FaceRefinement', 'MockAction', 'Wrong label'))
rendering=true
assert(not pcall(run, 'mock.FaceRefinement', 'MockAction', 'Mock action'))
rendering=false
assert(calls==0)
run('mock.FaceRefinement','MockAction','Mock action')
assert(calls==1)
assert(logContains('not evidence of success'))
print, os.getenv=originalPrint, originalGetenv
print('PASS: probe, timeline inventory, single-action dispatch and rejection guards (mock API)')
