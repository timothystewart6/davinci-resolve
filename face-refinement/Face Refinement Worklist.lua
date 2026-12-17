-- Color-page worklist for existing Face Refinement nodes.
local effect = 'OFX: Face Refinement'
local worklist = {}

local function integer(value)
    return type(value) == 'number' and value == math.floor(value)
end

local function nodeDescription(node)
    local location = string.format('Color layer %d, node %02d', node.layer, node.index)
    local label = (node.label or ''):gsub('[%c]', ' ')
    if label:match('%S') then return location .. ' (' .. label .. ')' end
    return location
end

function worklist.findNodes(item, layers)
    local matches = {}
    for layer = 1, layers do
        local graph = assert(item:GetNodeGraph(layer), 'Cannot read Color graph layer ' .. layer)
        for index = 1, graph:GetNumNodes() do
            for _, tool in ipairs(assert(graph:GetToolsInNode(index), 'Cannot read Color node ' .. index)) do
                if tool == effect then
                    matches[#matches + 1] = {
                        layer = layer,
                        index = index,
                        label = graph:GetNodeLabel(index),
                        enabled = graph:GetNodeEnabled(index) == true
                    }
                    break
                end
            end
        end
    end
    return matches
end

function worklist.inventory(timeline, track, layers)
    local rows = {}
    for _, item in ipairs(assert(timeline:GetItemListInTrack('video', track), 'Cannot read video track')) do
        local row = {
            id = item:GetUniqueId(),
            name = item:GetName(),
            first = item:GetStart(true),
            last = item:GetEnd(true)
        }
        local ok, nodes = pcall(worklist.findNodes, item, layers)
        if not ok then
            row.result = 'Failed to read Color graph'
        elseif #nodes == 0 then
            row.result = 'Skipped - no Face Refinement node'
        elseif #nodes > 1 then
            row.result = 'Skipped - multiple Face Refinement nodes'
        elseif not nodes[1].enabled then
            row.result = 'Skipped - node disabled'
        elseif type(row.id) ~= 'string' or row.id == '' or not integer(row.first)
                or not integer(row.last) or row.first >= row.last then
            row.result = 'Skipped - unsupported clip range or missing clip ID'
        else
            row.node = nodes[1]
        end
        rows[#rows + 1] = row
    end
    table.sort(rows, function(a, b)
        if a.first ~= b.first then return a.first < b.first end
        if a.last ~= b.last then return a.last < b.last end
        return a.name < b.name
    end)
    return rows
end

-- Resolve addresses the playhead with timecode. Anchor the conversion at
-- GetStartTimecode so it also works when the timeline has a custom start.
function worklist.timecode(timeline, frame)
    local start = timeline:GetStartTimecode()
    local h, m, s, separator, f = start:match('^(%d%d):(%d%d):(%d%d)([:;])(%d%d)$')
    local rate = tonumber(tostring(timeline:GetSetting('timelineFrameRate')):match('^%d+%.?%d*'))
    assert(rate and h, 'Unsupported timeline frame rate or start timecode')
    local fps = math.floor(rate + 0.5)
    h, m, s, f = tonumber(h), tonumber(m), tonumber(s), tonumber(f)
    assert(fps > 0 and fps <= 99 and h < 24 and m < 60 and s < 60 and f < fps,
        'Unsupported start timecode')
    local drop = 0
    if separator == ';' then
        assert(rate == 29.97 or rate == 59.94, 'Unsupported drop-frame rate')
        drop = fps / 15
        assert(m % 10 == 0 or s ~= 0 or f >= drop, 'Invalid drop-frame start timecode')
    end
    local minutes = h * 60 + m
    local offset = frame - timeline:GetStartFrame()
    assert(offset >= 0, 'Clip midpoint precedes the timeline start')
    local count = ((minutes * 60 + s) * fps + f) - drop * (minutes - math.floor(minutes / 10)) + offset
    if drop > 0 then
        local tenMinutes = fps * 600 - drop * 9
        local remain = count % tenMinutes
        count = count + drop * 9 * math.floor(count / tenMinutes)
            + drop * math.max(0, math.floor((remain - drop) / (fps * 60 - drop)))
    end
    local seconds = math.floor(count / fps)
    assert(seconds < 24 * 60 * 60, 'Clip midpoint falls past the timecode day boundary')
    return string.format('%02d:%02d:%02d%s%02d',
        math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60, separator, count % fps)
end

function worklist.referenceFrame(timeline, track, first, last, preferred)
    preferred = preferred or first + math.floor((last - first - 1) / 2)
    local covered = {}
    for higher = track + 1, timeline:GetTrackCount('video') do
        if timeline:GetIsTrackEnabled('video', higher) then
            local items = assert(timeline:GetItemListInTrack('video', higher), 'Cannot inspect higher track')
            for _, other in ipairs(items) do
                local start = math.max(first, math.floor(other:GetStart(true)))
                local finish = math.min(last, math.ceil(other:GetEnd(true)))
                if start < finish and other:GetClipEnabled() ~= false then
                    covered[#covered + 1] = {start, finish}
                end
            end
        end
    end
    table.sort(covered, function(a, b) return a[1] < b[1] end)
    local cursor, best = first, nil
    local function consider(limit)
        if cursor >= limit then return end
        local candidate = math.max(cursor, math.min(preferred, limit - 1))
        if not best or math.abs(candidate - preferred) < math.abs(best - preferred) then
            best = candidate
        end
    end
    for _, range in ipairs(covered) do
        consider(range[1])
        cursor = math.max(cursor, range[2])
    end
    consider(last)
    return best
end

function worklist.seekClipFrame(resolveApp, timeline, id, timecode)
    assert(timeline:SetCurrentTimecode(timecode), 'Resolve rejected the requested playhead timecode')
    local actual, active
    for attempt = 1, 11 do
        assert(resolveApp:GetCurrentPage() == 'color', 'Resolve left Color')
        actual = timeline:GetCurrentTimecode()
        if actual == timecode then
            active = timeline:GetCurrentVideoItem()
            if active and active:GetUniqueId() == id then return end
        end
        if attempt == 11 or not (bmd and bmd.wait) then break end
        -- Color can report the previous playhead or clip while the seek settles.
        bmd.wait(0.1)
    end
    assert(actual == timecode,
        ('Cannot verify the playhead timecode (expected %s, got %s)'):format(timecode, tostring(actual)))
    error('Resolve activated a different clip or no clip at this frame. Check clip selection or transitions.')
end

function worklist.openClip(resolveApp, timeline, track, layers, row)
    assert(timeline:GetIsTrackEnabled('video', track), 'Selected video track is disabled')
    local items = assert(timeline:GetItemsByUniqueIds({row.id}), 'Cannot look up clip')
    local item = assert(items[1], 'Clip no longer exists')
    local trackInfo = item:GetTrackTypeAndIndex()
    assert(trackInfo and trackInfo[1] == 'video' and trackInfo[2] == track
        and item:GetStart(true) == row.first and item:GetEnd(true) == row.last, 'Clip moved or was trimmed')
    local nodes = worklist.findNodes(item, layers)
    assert(#nodes == 1 and nodes[1].enabled and nodes[1].layer == row.node.layer
        and nodes[1].index == row.node.index, 'Face Refinement node changed')
    local reference = assert(worklist.referenceFrame(timeline, track, row.first, row.last),
        'Higher video tracks cover the entire clip. Open the intended clip manually.')
    local timecode = worklist.timecode(timeline, reference)
    if resolveApp:GetCurrentPage() ~= 'color' then
        assert(resolveApp:OpenPage('color') and resolveApp:GetCurrentPage() == 'color', 'Cannot open Color')
    end
    worklist.seekClipFrame(resolveApp, timeline, row.id, timecode)
    return timecode, nodes[1], reference
end

function worklist.report(track, rows)
    local counts = {completed = 0, skipped = 0, failed = 0, pending = 0}
    local lines = {}
    for i, row in ipairs(rows) do
        local result = row.result or 'Pending'
        local category = result:match('^(%a+)'):lower()
        counts[category] = counts[category] + 1
        local target = row.node and ' | ' .. nodeDescription(row.node) or ''
        lines[#lines + 1] = string.format('%d | %s | [%s, %s) | %s', i,
            row.name:gsub('[%c]', ' '), row.first, row.last, result .. target)
    end
    table.insert(lines, 1, string.format('V%d | %d completed, %d skipped, %d failed, %d pending',
        track, counts.completed, counts.skipped, counts.failed, counts.pending))
    return table.concat(lines, '\n')
end

if ... == 'worklist-test' then return worklist end

local app = assert(resolve or (bmd and bmd.scriptapp('Resolve')), 'Resolve scripting API unavailable')
local project = assert(app:GetProjectManager():GetCurrentProject(), 'Open a project first')
local timeline = assert(project:GetCurrentTimeline(), 'Open a timeline first')
local projectId, timelineId = project:GetUniqueId(), timeline:GetUniqueId()
local layers = tonumber(project:GetSetting('nodeStackLayers'))
assert(integer(layers) and layers > 0, 'Cannot read Color node stack layers')
local trackCount = timeline:GetTrackCount('video')
assert(trackCount > 0, 'The timeline has no video tracks')

local fusionApp = assert(app:Fusion(), 'Fusion UI Manager unavailable')
local ui = fusionApp.UIManager
local dispatcher = bmd.UIDispatcher(ui)
local window = dispatcher:AddWindow({
    ID = 'FaceRefinementWorklist',
    WindowTitle = 'Face Refinement Worklist',
    Geometry = {100, 100, 620, 420},
}, ui:VGroup{
    ui:HGroup{
        ui:Label{Text = 'Video track', Weight = 0},
        ui:ComboBox{ID = 'Track'},
        ui:Button{ID = 'Load', Text = 'Scan track', Weight = 0},
        ui:Button{ID = 'Next', Text = 'Open next clip', Weight = 0}
    },
    ui:HGroup{
        ui:Label{Text = 'Start at report row', Weight = 0},
        ui:SpinBox{ID = 'First', Minimum = 1, Maximum = 1, Value = 1, Weight = 0},
        ui:HGap(0, 1)
    },
    ui:Label{ID = 'Status', Text = 'Choose a video track to scan.', WordWrap = true},
    ui:TextEdit{ID = 'Results', ReadOnly = true, Weight = 1},
    ui:HGroup{
        ui:Button{ID = 'Completed', Text = 'Mark verified'},
        ui:Button{ID = 'Skipped', Text = 'Skip clip'},
        ui:Button{ID = 'Failed', Text = 'Mark failed and pause'},
        ui:Button{ID = 'Done', Text = 'Close'}
    }
})
local widgets = window:GetItems()
for track = 1, trackCount do
    widgets.Track:AddItem(string.format('V%d  %s', track, timeline:GetTrackName('video', track) or ''))
end

local rows, track, current, cursor
local function refresh(message)
    widgets.Status.Text = message
    widgets.Results.PlainText = rows and worklist.report(track, rows) or ''
    widgets.Next.Enabled = rows ~= nil and current == nil and cursor < #rows
    widgets.First.Enabled = rows ~= nil and cursor == 0 and #rows > 0
    widgets.Track.Enabled = rows == nil
    widgets.Load.Enabled = rows == nil
    widgets.Completed.Enabled = current ~= nil
    widgets.Skipped.Enabled = current ~= nil
    widgets.Failed.Enabled = current ~= nil
end

local function verifyContext()
    local activeProject = app:GetProjectManager():GetCurrentProject()
    assert(activeProject and activeProject:GetUniqueId() == projectId, 'The active project changed')
    local activeTimeline = activeProject:GetCurrentTimeline()
    assert(activeTimeline and activeTimeline:GetUniqueId() == timelineId, 'The active timeline changed')
    assert(tonumber(activeProject:GetSetting('nodeStackLayers')) == layers, 'The Color node stack changed')
end

function window.On.Load.Clicked()
    local selected = widgets.Track.CurrentIndex + 1
    local ok, result = pcall(function()
        verifyContext()
        return worklist.inventory(timeline, selected, layers)
    end)
    if not ok then refresh(tostring(result)); return end
    track, rows, cursor = selected, result, 0
    widgets.First.Maximum = math.max(1, #rows)
    refresh('Track scanned. Open the next clip to review its existing Color node.')
end

function window.On.Next.Clicked()
    if current then return end
    if cursor == 0 then cursor = widgets.First.Value - 1 end
    repeat
        cursor = cursor + 1
        current = rows[cursor]
    until not current or not current.result
    if not current then refresh('End of worklist.'); return end
    local ok, result, node = pcall(function()
        verifyContext()
        return worklist.openClip(app, timeline, track, layers, current)
    end)
    if not ok then
        current.result = 'Failed - ' .. tostring(result)
        current = nil
        refresh('Could not verify the clip. Review the report before continuing.')
        return
    end
    current.node = node
    refresh(string.format('%d of %d at %s. Select %s and confirm AI Face Refinement in Effects Settings. Check for existing tracking before using Detect or Track.',
        cursor, #rows, result, nodeDescription(current.node)))
end

local function record(result, message)
    if not current then return end
    current.result = result
    current = nil
    refresh(message)
end

function window.On.Completed.Clicked()
    local ok, result = pcall(function()
        verifyContext()
        local clip = timeline:GetCurrentVideoItem()
        assert(current and clip and clip:GetUniqueId() == current.id, 'Return to the clip before marking it verified')
    end)
    if not ok then refresh(tostring(result)); return end
    local message = cursor < #rows and 'Result recorded. Open the next clip when ready.' or 'End of worklist.'
    record('Completed - operator verified tracking', message)
end

function window.On.Skipped.Clicked()
    local message = cursor < #rows and 'Clip skipped. Open the next clip when ready.' or 'End of worklist.'
    record('Skipped - operator review', message)
end

function window.On.Failed.Clicked()
    record('Failed - operator stopped on this clip', 'Paused. Resolve any uncertain tracking state before continuing.')
end

function window.On.Done.Clicked() dispatcher:ExitLoop() end
function window.On.FaceRefinementWorklist.Close() dispatcher:ExitLoop() end

refresh('Choose a video track to scan.')
window:Show()
dispatcher:RunLoop()
window:Hide()
if rows then print(worklist.report(track, rows)) end
