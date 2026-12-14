-- Read-only: run on the Fusion page with the Face Refinement node selected.
local c = comp or (fusion and fusion:GetCurrentComp())
assert(c, 'Open a Fusion composition first')
local t = assert(c.ActiveTool, 'Select the Face Refinement node first')
local ta = t:GetAttrs()
local lines = {}
local function report(s) lines[#lines + 1] = s; print(s) end
local function str(v) if v == nil then return '-' end; return tostring(v) end
report('Face Refinement API probe v0.1')
if resolve then
    local ok, version = pcall(function() return resolve:GetVersionString() end)
    if ok then report('Resolve version: ' .. str(version)) end
end
report('Tool name: ' .. str(ta.TOOLS_Name))
report('Registry ID: ' .. str(ta.TOOLS_RegID))
report('Frame: ' .. str(c.CurrentTime))
local ca = c:GetAttrs()
for _, k in ipairs({'COMPN_GlobalStart','COMPN_GlobalEnd','COMPN_RenderStart','COMPN_RenderEnd','COMPB_Rendering'}) do
    report(k .. ': ' .. str(ca[k]))
end
local rows = {}
for key, input in pairs(t:GetInputList() or {}) do
    local a = input:GetAttrs()
    rows[#rows + 1] = {id = str(a.INPS_ID or key), name = str(a.INPS_Name),
        datatype = str(a.INPS_DataType), control = str(a.INPID_InputControl)}
end
table.sort(rows, function(a,b) return a.id < b.id end)
report('ID\tName\tData type\tInput control')
for _, r in ipairs(rows) do
    report(table.concat({r.id, r.name, r.datatype, r.control}, '\t'))
end
report('Total inputs: ' .. #rows)
local path = os.getenv('HOME')
if path then
    path = path .. '/resolve-face-refinement-probe.txt'
    local f, err = io.open(path, 'w')
    if f then f:write(table.concat(lines, '\n'), '\n'); f:close(); print('Report saved to: ' .. path)
    else print('Could not write report: ' .. str(err)) end
end
