-- Color discovery, navigation, grade snapshots, and accepted gap markers.
local root = assert(os.getenv('FACE_REFINEMENT_ROOT'))
local worklist = assert(loadfile(root .. '/Face Refinement Worklist.lua'))('worklist-test')
local r = assert(bmd.scriptapp('Resolve'), 'Open DaVinci Resolve Studio first')
local project = assert(r:GetProjectManager():GetCurrentProject(), 'Open a project in Resolve')
local timeline = assert(project:GetCurrentTimeline(), 'Open a timeline in Resolve')
local action = assert(os.getenv('FACE_REFINEMENT_ACTION'))

-- Hex text keeps clip names and IDs independent of fuscript's console formatting.
local function hex(value)
    return (tostring(value or ''):gsub('.', function(c) return string.format('%02x', c:byte()) end))
end

local function emit(kind, ...)
    local values = {...}
    for i, value in ipairs(values) do values[i] = hex(value) end
    print('BATCH|' .. kind .. '|' .. table.concat(values, '|'))
end

local trackCount = timeline:GetTrackCount('video')
local track = tonumber(os.getenv('FACE_REFINEMENT_TRACK'))
if action == 'scan' then
    emit('context', project:GetUniqueId(), timeline:GetUniqueId(), project:GetName(), timeline:GetName())
    for index = 1, trackCount do
        emit('track', index, timeline:GetTrackName('video', index) or '')
    end
    if not track then
        emit('ok')
        return
    end
else
    assert(project:GetUniqueId() == os.getenv('FACE_REFINEMENT_PROJECT_ID'), 'Resolve switched projects')
    assert(timeline:GetUniqueId() == os.getenv('FACE_REFINEMENT_TIMELINE_ID'), 'Resolve switched timelines')
end
assert(track and track % 1 == 0 and track >= 1 and track <= trackCount, 'Select an existing video track')
local layers = assert(tonumber(project:GetSetting('nodeStackLayers')), 'Cannot read Color stack layers')
local function eligibility(item, row)
    if item:GetClipEnabled() == false then return 'Skipped - video clip disabled' end
    if row.node.layer ~= 1 or layers ~= 1 then return 'Skipped - multiple Color stack layers' end
    local speed = item:GetSpeed()
    if not speed or speed.Percentage ~= 100 then return 'Skipped - clip speed is not verified at 100%' end
    local first, last = item:GetSourceStartFrame(), item:GetSourceEndFrame()
    local source = item:GetMediaPoolItem()
    local sourceRate = source and tonumber(source:GetClipProperty('FPS'))
    local timelineRate = tonumber(tostring(timeline:GetSetting('timelineFrameRate')):match('^%d+%.?%d*'))
    if not first or not last or last - first ~= row.last - row.first or sourceRate ~= timelineRate then
        return 'Skipped - source range or frame rate could not be verified'
    end
    return nil, first, last - 1
end

local function find(id)
    local item = assert(timeline:GetItemsByUniqueIds({id})[1], 'Clip no longer exists')
    local position = item:GetTrackTypeAndIndex()
    assert(position and position[1] == 'video' and position[2] == track, 'Clip moved off the selected track')
    return item
end

if action == 'scan' then
    for _, row in ipairs(worklist.inventory(timeline, track, layers)) do
        local status, first, last = row.result
        if not timeline:GetIsTrackEnabled('video', track) then status = 'Skipped - video track disabled' end
        if not status then status, first, last = eligibility(find(row.id), row) end
        local tc = ''
        local ok, timecode = pcall(worklist.timecode, timeline, row.first)
        if ok then tc = timecode end
        emit('clip', row.id, row.name, tc, status or '', row.first, row.last,
            row.node and row.node.index or '', row.node and row.node.label or '', first or '', last or '')
    end
    emit('ok')
    return
end

assert(timeline:GetIsTrackEnabled('video', track), 'Selected video track is disabled')
local id = assert(os.getenv('FACE_REFINEMENT_CLIP_ID'))
local item = find(id)
assert(item:GetClipEnabled() ~= false, 'Selected video clip is disabled')
local row = {
    id = id, first = item:GetStart(true), last = item:GetEnd(true)
}
local nodes = worklist.findNodes(item, layers)
assert(#nodes == 1 and nodes[1].enabled, 'Expected one enabled Face Refinement node')
row.node = nodes[1]
local status, first, last = eligibility(item, row)
assert(not status, status)
assert(row.first == tonumber(os.getenv('FACE_REFINEMENT_START')) and row.last == tonumber(os.getenv('FACE_REFINEMENT_END'))
    and row.node.index == tonumber(os.getenv('FACE_REFINEMENT_NODE'))
    and (row.node.label or '') == os.getenv('FACE_REFINEMENT_LABEL')
    and first == tonumber(os.getenv('FACE_REFINEMENT_SOURCE_FIRST'))
    and last == tonumber(os.getenv('FACE_REFINEMENT_SOURCE_LAST')),
    'Clip range, source range, or Color node changed since scan')

if action == 'open' then
    local tc, _, reference = worklist.openClip(r, timeline, track, layers, row)
    emit('open', tc, first + reference - row.first)
    return
end
assert(r:GetCurrentPage() == 'color', 'Resolve left Color')
if action == 'seek' or action == 'step' then
    local amount = tonumber(os.getenv('FACE_REFINEMENT_AMOUNT'))
    assert(amount and amount % 1 == 0, 'Expected a whole source frame or step')
    local target = row.first + amount - first
    if action == 'step' then
        assert(amount == -1 or amount == 1, 'Expected a one-frame step')
        local active = timeline:GetCurrentVideoItem()
        assert(active and active:GetUniqueId() == id, 'Use Open Clip or Go to Gap before stepping')
        local tc = timeline:GetCurrentTimecode()
        local left, right = row.first, row.last - 1
        local current
        while left <= right do
            local mid = math.floor((left + right) / 2)
            local candidate = worklist.timecode(timeline, mid)
            if candidate == tc then current = mid; break end
            if candidate < tc then left = mid + 1 else right = mid - 1 end
        end
        target = assert(current, 'Playhead is outside the repair clip') + amount
    end
    assert(target >= row.first and target < row.last, 'Frame is outside the repair clip')
    if action == 'step' then
        local low, high = target, row.last
        if amount == -1 then low, high = row.first, target + 1 end
        target = assert(worklist.referenceFrame(timeline, track, low, high, target),
            'No visible frame remains in this direction on the repair clip')
    else
        assert(worklist.referenceFrame(timeline, track, target, target + 1),
            'An enabled higher video track covers the requested frame')
    end
    local tc = worklist.timecode(timeline, target)
    worklist.seekClipFrame(r, timeline, id, tc)
    emit(action, first + target - row.first, tc)
    return
end
local active = assert(timeline:GetCurrentVideoItem(), 'No active clip')
assert(active:GetUniqueId() == id, 'Resolve switched to a different clip')
if action == 'accept-gap' or action == 'accepted-gaps' then
    local prefix = assert(os.getenv('FACE_REFINEMENT_PREFIX'))
    assert(prefix:match('^face%-refinement%-gap%-v1:%x+:$'), 'Invalid gap marker scope')
    local origin = row.first - timeline:GetStartFrame()
    local markers = assert(timeline:GetMarkers(), 'Cannot read timeline markers')
    if action == 'accept-gap' then
        local low = tonumber(os.getenv('FACE_REFINEMENT_GAP_FIRST'))
        local high = tonumber(os.getenv('FACE_REFINEMENT_GAP_LAST'))
        local token = os.getenv('FACE_REFINEMENT_TOKEN')
        assert(low and high and low % 1 == 0 and high % 1 == 0 and low >= first and high <= last and low <= high
            and token == prefix .. low .. ':' .. high, 'Invalid missing source range')
        local offset, duration = origin + low - first, high - low + 1
        local existing = markers[offset]
        if existing then
            assert(existing.customData == token and existing.duration == duration,
                'A timeline marker starts at this frame. Move it in Resolve before accepting the gap.')
        else
            assert(timeline:AddMarker(offset, 'Yellow', 'Face Refinement · Intentionally untracked',
                ('Source frames %d–%d inclusive'):format(low, high), duration, token),
                'Resolve could not add the accepted gap marker')
        end
    else
        for offset, marker in pairs(markers) do
            if type(marker.customData) == 'string' and marker.customData:sub(1, #prefix) == prefix then
                local low = first + offset - origin
                local high = low + marker.duration - 1
                if low % 1 == 0 and high % 1 == 0 then
                    emit('gap', ('%.0f'):format(low), ('%.0f'):format(high), marker.customData)
                end
            end
        end
    end
elseif action == 'guard' then
    local expected, actual = os.getenv('FACE_REFINEMENT_TIMECODE'), timeline:GetCurrentTimecode()
    assert(expected and actual == expected,
        ('Resolve left the reference frame (expected %s, got %s)'):format(tostring(expected), tostring(actual)))
elseif action == 'export' then
    local album = assert(project:GetGallery():GetCurrentStillAlbum(), 'Select a regular Gallery still album in Color')
    local still = assert(timeline:GrabStill(), 'Unable to grab a verification still')
    local directory = assert(os.getenv('FACE_REFINEMENT_SCRATCH'))
    local prefix = assert(os.getenv('FACE_REFINEMENT_PREFIX'))
    local ok, exported = pcall(function()
        assert(prefix:match('^batch_%d+$'), 'Invalid export name')
        return album:ExportStills({still}, directory, prefix, 'png')
    end)
    assert(album:DeleteStills({still}), 'Could not remove the temporary Gallery still. Check the selected album.')
    assert(ok and exported, 'Could not export verification still')
else
    error('Unsupported batch action')
end
emit('ok')
