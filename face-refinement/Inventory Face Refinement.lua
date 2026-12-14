-- Read-only inventory. Change TRACK_INDEX to the desired video track.
-- Does not select clips, activate compositions, set inputs, or start tracking.
local TRACK_INDEX = 1
local EXACT_REG_ID = nil -- set from Inspect Face Refinement.lua for exact matching
local r = resolve or (bmd and bmd.scriptapp('Resolve'))
assert(r, 'Resolve scripting object unavailable')
local p = assert(r:GetProjectManager():GetCurrentProject(), 'Open a project first')
local tl = assert(p:GetCurrentTimeline(), 'Open a timeline first')
assert(TRACK_INDEX >= 1 and TRACK_INDEX <= tl:GetTrackCount('video'), 'Video track does not exist')
local function norm(v) return tostring(v or ''):lower():gsub('[^%w]', '') end
local function matches(a)
    if EXACT_REG_ID then return a.TOOLS_RegID == EXACT_REG_ID end
    return norm(a.TOOLS_RegID):find('facerefinement', 1, true) ~= nil or
           norm(a.TOOLS_Name):find('facerefinement', 1, true) ~= nil
end
local clips = {}
for _, item in pairs(tl:GetItemListInTrack('video', TRACK_INDEX) or {}) do
    clips[#clips + 1] = {item=item, start=item:GetStart(), finish=item:GetEnd(), name=item:GetName()}
end
table.sort(clips, function(a,b)
    if a.start ~= b.start then return a.start < b.start end
    if a.finish ~= b.finish then return a.finish < b.finish end
    return a.name < b.name
end)
print('Timeline: ' .. tl:GetName() .. ' | V' .. TRACK_INDEX .. ' | ' .. #clips .. ' clips')
local candidates, skipped, errors = 0, 0, 0
for i, clip in ipairs(clips) do
    local ok, result = pcall(function()
        local found = {}
        for j = 1, clip.item:GetFusionCompCount() do
            local c = assert(clip.item:GetFusionCompByIndex(j), 'Cannot read composition ' .. j)
            local tools = assert(c:GetToolList(false), 'Cannot read tool list')
            for _, t in pairs(tools) do
                local a = t:GetAttrs()
                if matches(a) then
                    found[#found + 1] = string.format('comp %d: %s (%s)', j,
                        tostring(a.TOOLS_Name), tostring(a.TOOLS_RegID))
                end
            end
        end
        table.sort(found)
        return found
    end)
    local prefix = string.format('%03d | %s | %s-%s | ', i, clip.name, clip.start, clip.finish)
    if not ok then
        errors = errors + 1; print(prefix .. 'ERROR: ' .. tostring(result))
    elseif #result == 0 then
        skipped = skipped + 1; print(prefix .. 'No matching node')
    else
        candidates = candidates + 1; print(prefix .. table.concat(result, '; '))
    end
end
print(string.format('Inventory: %d candidate clips, %d no match, %d errors. No tracking started.', candidates, skipped, errors))
if not EXACT_REG_ID then print('Name-based matches are provisional. Set EXACT_REG_ID using the probe before relying on them.') end
