local worklist = assert(loadfile('Face Refinement Worklist.lua'))('worklist-test')
local exact = 'OFX: Face Refinement'
local other = 'OFX: Face Reshaper'

local function item(id, name, first, last, tools, enabled, track, labels)
    local graph = {
        GetNumNodes = function() return #tools end,
        GetToolsInNode = function(_, index)
            local entries = tools[index]
            return type(entries) == 'table' and entries or {entries, __flags = 1}
        end,
        GetNodeLabel = function(_, index) return labels and labels[index] or '' end,
        GetNodeEnabled = function(_, index) return enabled[index] ~= false end
    }
    return {
        GetUniqueId = function() return id end,
        GetName = function() return name end,
        GetClipEnabled = function() return true end,
        GetStart = function(_, subframe) assert(subframe); return first end,
        GetEnd = function(_, subframe) assert(subframe); return last end,
        GetNodeGraph = function(_, layer) assert(layer == 1); return graph end,
        GetTrackTypeAndIndex = function() return {'video', track or 2, __flags = 1} end
    }
end

local labels = {'Face Refinement', 'Skin Pass'}
local one = item('a', 'Candidate', 25, 34,
    {{'OFX: Gaussian Blur', 'Primary Balance', __flags = 1}, {'Primary Balance', exact, __flags = 1}},
    {}, 2, labels)
local noEffect = item('b', 'Earlier', 0, 25, {other, 'Fake ' .. exact}, {})
local disabled = item('c', 'Disabled', 34, 43, {exact}, {false})
local multi = item('d', 'Multiple', 43, 52, {exact, exact}, {})
local subframe = item('e', 'Subframe', 52, 60.5, {exact}, {})
local failed = item('f', 'Unreadable', 61, 62, {}, {})
failed.GetNodeGraph = function() return nil end

local active = one
local lastTimecode
local overlapping = {}
local timeline = {
    GetItemListInTrack = function(_, kind, track)
        assert(kind == 'video')
        if track == 3 then return overlapping end
        assert(track == 2)
        return {failed, multi, disabled, one, subframe, noEffect, __flags = 1}
    end,
    GetItemsByUniqueIds = function(_, ids) assert(ids[1] == 'a'); return {one} end,
    GetStartTimecode = function() return '01:00:00:00' end,
    GetSetting = function() return '24' end,
    GetStartFrame = function() return 0 end,
    GetTrackCount = function() return 3 end,
    GetIsTrackEnabled = function(_, kind, index) return kind == 'video' and index >= 2 end,
    SetCurrentTimecode = function(_, tc) lastTimecode = tc; return true end,
    GetCurrentTimecode = function() return lastTimecode end,
    GetCurrentVideoItem = function() return active end
}
local currentPage, pageSwitches = 'edit', 0
local app = {
    OpenPage = function(_, page)
        assert(page == 'color')
        currentPage, pageSwitches = page, pageSwitches + 1
        return true
    end,
    GetCurrentPage = function() return currentPage end
}
local rows = worklist.inventory(timeline, 2, 1)
assert(#rows == 6)
assert(rows[1].result == 'Skipped - no Face Refinement node')
assert(rows[2].id == 'a' and not rows[2].result and rows[2].node.index == 2)
assert(rows[2].node.label == 'Skin Pass')
assert(rows[3].result == 'Skipped - node disabled')
assert(rows[4].result == 'Skipped - multiple Face Refinement nodes')
assert(rows[5].result == 'Skipped - unsupported clip range or missing clip ID')
assert(rows[6].result == 'Failed to read Color graph')
local report = worklist.report(2, rows)
assert(report:find('0 completed, 4 skipped, 1 failed, 1 pending', 1, true))
assert(report:find('Color layer 1, node 02 (Skin Pass)', 1, true))
labels[2] = 'Beauty'
local timecode, node = worklist.openClip(app, timeline, 2, 1, rows[2])
assert(timecode == '01:00:01:05' and node.index == 2 and node.label == 'Beauty')
assert(pageSwitches == 1 and currentPage == 'color')

overlapping = {item('g', 'Above', 26, 40, {}, {}, 3)}
assert(worklist.openClip(app, timeline, 2, 1, rows[2]) == '01:00:01:01')
assert(pageSwitches == 1)
overlapping = {item('h', 'Above', 25, 28, {}, {}, 3), item('i', 'Above', 27.5, 33.2, {}, {}, 3)}
local ok, reason = pcall(worklist.openClip, app, timeline, 2, 1, rows[2])
assert(not ok and reason:find('cover the entire clip', 1, true))
overlapping = {item('j', 'Above', 28, 31, {}, {}, 3)}
assert(worklist.openClip(app, timeline, 2, 1, rows[2]) == '01:00:01:03')
assert(worklist.referenceFrame(timeline, 2, 28, 34, 28) == 31)
assert(worklist.referenceFrame(timeline, 2, 25, 31, 30) == 27)
assert(worklist.referenceFrame(timeline, 2, 28, 31, 29) == nil)
overlapping[1].GetClipEnabled = function() return false end
assert(worklist.openClip(app, timeline, 2, 1, rows[2]) == '01:00:01:05')
overlapping = {}
local seeks, waits, pending = 0, 0, nil
local setTimecode = timeline.SetCurrentTimecode
timeline.SetCurrentTimecode = function(_, tc)
    seeks, pending = seeks + 1, tc
    return true
end
active = nil
bmd = {wait = function()
    waits = waits + 1
    if waits == 1 then lastTimecode = pending end
    if waits == 2 then active = one end
end}
worklist.seekClipFrame(app, timeline, 'a', '01:00:01:06')
assert(seeks == 1 and waits == 2)
bmd = nil
timeline.SetCurrentTimecode = setTimecode
active = noEffect
ok, reason = pcall(worklist.openClip, app, timeline, 2, 1, rows[2])
assert(not ok and reason:find('different clip', 1, true))
one.GetEnd = function() return 32 end
ok, reason = pcall(worklist.openClip, app, timeline, 2, 1, rows[2])
assert(not ok and reason:find('moved or was trimmed', 1, true))

local function offset(timecode, rate, frames)
    return worklist.timecode({
        GetStartTimecode = function() return timecode end,
        GetSetting = function() return rate end,
        GetStartFrame = function() return 100 end
    }, 100 + frames)
end

assert(offset('01:00:59;29', '29.97 DF', 1) == '01:01:00;02')
assert(offset('01:09:59;29', '29.97', 1) == '01:10:00;00')
assert(offset('00:00:59;59', '59.94', 1) == '00:01:00;04')
assert(offset('00:01:00;02', '29.97', 1) == '00:01:00;03')
assert(offset('01:00:59:23', '23.976', 1) == '01:01:00:00')
assert(not pcall(offset, '00:00:00;00', '24', 1))
print('PASS: Color inventory, activation guards, report, and timecode conversion')
