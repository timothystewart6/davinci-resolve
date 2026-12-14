-- Experimental, opt-in single action. Not installed as a menu script.
-- Invoke on a disposable test clip only, using the EXACT registry and input IDs
-- from the probe, and the corresponding exact display name. It can hang Resolve.
-- Never call the next action until the first is visually confirmed complete.
return function(registryID, inputID, displayName)
    assert(type(registryID) == 'string' and #registryID > 0, 'Exact registry ID required')
    assert(type(inputID) == 'string' and #inputID > 0, 'Exact input ID required')
    assert(type(displayName) == 'string' and #displayName > 0, 'Exact display name required')
    local c = comp or (fusion and fusion:GetCurrentComp())
    assert(c, 'Open the Fusion page first')
    local t = assert(c.ActiveTool, 'Select the target node first')
    assert(t:GetAttrs().TOOLS_RegID == registryID, 'Selected node registry ID does not match')
    assert(not c:GetAttrs().COMPB_Rendering, 'Composition is already rendering')
    local matches = {}
    for _, input in pairs(t:GetInputList() or {}) do
        local a = input:GetAttrs()
        if a.INPS_ID == inputID and a.INPS_Name == displayName then matches[#matches + 1] = a end
    end
    assert(#matches == 1, 'Action ID and display name must identify exactly one exposed input')
    -- Reject ordinary sliders/parameters. A push button may have a different
    -- control type on Resolve; investigate rather than bypass this guard blindly.
    local control = tostring(matches[1].INPID_InputControl or ''):lower()
    assert(control:find('button', 1, true), 'Input is not identified as a button control')
    local frame = c.CurrentTime
    assert(type(frame) == 'number', 'No valid current frame')
    c:SetActiveTool(t)
    c.CurrentFrame:ViewOn(t, 1)
    print('Invoking ONE experimental action: ' .. displayName .. ' at frame ' .. frame)
    local result = t:SetInput(inputID, 1, frame)
    print('SetInput returned: ' .. tostring(result) .. ' (not evidence of success)')
    print('Immediate rendering flag: ' .. tostring(c:GetAttrs().COMPB_Rendering))
    print('Inspect viewer and tracking data manually. Do not start another action yet.')
end
