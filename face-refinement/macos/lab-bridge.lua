-- Resolve operations for the explicitly disposable macOS qualification run.
local root = assert(os.getenv('FACE_REFINEMENT_ROOT'))
local worklist = assert(loadfile(root .. '/Face Refinement Worklist.lua'))('worklist-test')
local r = assert(bmd.scriptapp('Resolve'))
assert(r:GetVersionString() == '21.2.1.7', 'Unqualified Resolve build')
local pm = r:GetProjectManager()
local p = assert(pm:GetCurrentProject(), 'Open the disposable project')
assert(p:GetName():match('^Face Refinement API Lab %d+%-%d+$'), 'Disposable project required')
local action = assert(os.getenv('FACE_REFINEMENT_ACTION'))
if action == 'reopen' then
    local name = p:GetName()
    assert(p:GetCurrentTimeline():GetName() == 'Unattended Batch Lab')
    assert(pm:SaveProject() and pm:CloseProject(p), 'Cannot save and close test project')
    p = assert(pm:LoadProject(name), 'Cannot reopen test project')
    print('LAB reopened')
    return
end
local tl = assert(p:GetCurrentTimeline())
assert(tl:GetName() == 'Unattended Batch Lab', 'Disposable batch timeline required')
local rows = worklist.inventory(tl, 1, assert(tonumber(p:GetSetting('nodeStackLayers'))))
assert(#rows == 3, 'Expected exactly three lab clips')
local number = assert(tonumber(os.getenv('FACE_REFINEMENT_CLIP')))
assert(number >= 1 and number <= #rows and number % 1 == 0)
local row = rows[number]
local node = assert(row.node, 'Lab clip has no unique enabled effect')
assert(node.layer == 1 and node.index == 1 and node.label == 'Skin ' .. number,
    'Lab grade is different from the qualification fixture')
local item = assert(tl:GetItemsByUniqueIds({row.id})[1])
local first, last = item:GetSourceStartFrame(), item:GetSourceEndFrame()
assert(last - first == row.last - row.first, 'Lab clip source and timeline durations differ')

if action == 'open' then
    local tc = worklist.openClip(r, tl, 1, 1, row)
    print(string.format('LAB %s %d %d %d', tc, node.index, first, last - 1))
    return
end
assert(r:GetCurrentPage() == 'color', 'Resolve left Color')
local active = assert(tl:GetCurrentVideoItem(), 'No active clip')
assert(active:GetUniqueId() == row.id, 'Resolve switched to a different clip')
if action == 'guard' then
    assert(tl:GetCurrentTimecode() == os.getenv('FACE_REFINEMENT_TIMECODE'), 'Resolve left the reference frame')
elseif action == 'export' then
    local album = assert(p:GetGallery():GetCurrentStillAlbum(), 'No lab still album')
    local still = assert(tl:GrabStill(), 'Unable to grab a verification still')
    local directory = assert(os.getenv('FACE_REFINEMENT_SCRATCH'))
    local prefix = assert(os.getenv('FACE_REFINEMENT_PREFIX'))
    assert(prefix:match('^lab_[a-z]+_%d$'), 'Invalid lab export prefix')
    assert(album:ExportStills({still}, directory, prefix, 'png'), 'Could not export verification still')
else
    error('Unsupported lab action')
end
print('LAB ok')
