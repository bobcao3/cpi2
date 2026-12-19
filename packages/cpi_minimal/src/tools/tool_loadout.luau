local defaults = {'read', 'bash', 'edit', 'write'}
local directTools = table.clone(defaults)
for _, name in ipairs({'grep', 'find', 'ls'}) do table.insert(directTools, name) end

local function matchesAny(patterns, name)
    for _, pattern in ipairs(patterns) do
        local offset, at = 1, 1
        while true do
            local star = string.find(pattern, '*', at, true)
            local part = string.sub(pattern, at, if star then star - 1 else #pattern)
            if not star then
                if at == 1 then
                    if name == part then return true end
                elseif #name - #part + 1 >= offset and string.sub(name, #name - #part + 1) == part then return true end
                break
            end
            local pos = if part == '' then offset else string.find(name, part, offset, true)
            if not pos or (at == 1 and pos ~= 1) then break end
            offset, at = pos + #part, star + 1
        end
    end
    return false
end

local function modifier(entry)
    local sign = string.sub(entry, 1, 1)
    return sign == '+' or sign == '-'
end

local function modify(names, entries, catalog)
    for _, entry in ipairs(entries) do
        if modifier(entry) then
            local name = string.sub(entry, 2)
            local index = table.find(names, name)
            if string.sub(entry, 1, 1) == '+' then
                if not index and (not catalog or table.find(catalog, name)) then table.insert(names, name) end
            elseif index then table.remove(names, index) end
        end
    end
end

local function launchPolicy(input)
    local catalog = table.clone(directTools)
    table.insert(catalog, scriptTool.name)
    local initial, allowed = {}, {}
    local function add(name)
        if table.find(catalog, name) and not table.find(initial, name) then table.insert(initial, name) end
    end
    local configured = input.configured
    if input.disabled == 'none' then
        if configured == jsonNull then initial = table.clone(defaults)
        else
            local modifiersOnly = #configured > 0
            for _, entry in ipairs(configured) do
                if not modifier(entry) then modifiersOnly = false; add(entry) end
            end
            if modifiersOnly then initial = table.clone(defaults) end
            modify(initial, configured, catalog)
        end
    end
    local selection = input.selection
    local allowlist = selection ~= jsonNull and (#selection == 0 or not modifier(selection[1]))
    local modifiers = if not allowlist and selection ~= jsonNull then selection else {}
    if allowlist then
        initial = {}
        for _, name in ipairs(selection) do add(name) end
        for _, name in ipairs(catalog) do if matchesAny(selection, name) then add(name) end end
    else modify(initial, modifiers, catalog) end
    local auto = input.disabled ~= 'all' and not allowlist and #options.mcp_servers > 0
        and not matchesAny(input.excluded, scriptTool.name)
    if auto then add(scriptTool.name) end
    for _, name in ipairs(catalog) do
        if not matchesAny(input.excluded, name) and (if allowlist then matchesAny(selection, name)
            else input.disabled ~= 'all' or table.find(initial, name)) then table.insert(allowed, name) end
    end
    local filtered = {}
    for _, name in ipairs(initial) do
        if table.find(allowed, name) then table.insert(filtered, name) end
    end
    initial = filtered
    return {id=input.id, initial=initial, allowed=allowed, modifiers=modifiers, auto_script=auto,
        restore_at_launch=input.disabled == 'none' and not allowlist}
end

-- Launch constraints come from the current worker. The active names follow
-- the conversation, and recovered calls use the descriptors on their response.
local function toolLoadout(session)
    local policy = launchPolicy(options.tool_policy)
    local catalog = {}
    for _, name in ipairs(directTools) do
        local tool = agent.toolMetadata(name)
        if tool then catalog[name] = {type='function', name=name, description=tool.description, parameters=tool.parameters} end
    end
    catalog[scriptTool.name] = scriptTool
    local descriptors

    local function selectNames(names, wanted)
        local selected = agent.decode('[]')
        for _, list in ipairs({names, wanted}) do
            for _, name in ipairs(list) do
                if catalog[name] and table.find(policy.allowed, name) and table.find(wanted, name)
                    and not table.find(selected, name) then
                    table.insert(selected, name)
                end
            end
        end
        ctx.tool_names = selected
        ctx.tool_launch = policy.id
        descriptors = nil
    end

    local function restoredNames(head)
        local snapshot = session.recordedSystem(head)
        if snapshot == nil or type(snapshot.tools) ~= 'table' then return nil end
        -- Before tool selection existed, Minimal advertised its Luau helper
        -- unconditionally and annotated the four built-in descriptions.
        local legacy = false
        for _, descriptor in ipairs(snapshot.tools) do
            if descriptor.strict == false and type(descriptor.description) == 'string'
                and string.find(descriptor.description, '\n\nCodemode:', 1, true) then legacy = true; break end
        end
        local names = {}
        for _, descriptor in ipairs(snapshot.tools) do
            if not legacy or descriptor.name ~= scriptTool.name then table.insert(names, descriptor.name) end
        end
        return names
    end

    local function restore(launch)
        local current = if launch then policy.initial else (ctx.tool_names or policy.initial)
        local restored = if not launch or policy.restore_at_launch then restoredNames(session.state.head) else nil
        if restored == nil then
            selectNames(current, current)
            return
        end
        if launch then
            modify(restored, policy.modifiers, policy.allowed)
            if policy.auto_script and not table.find(restored, scriptTool.name) then table.insert(restored, scriptTool.name) end
        end
        selectNames(if launch then {} else current, restored)
    end

    local function toolsForRequest()
        if descriptors == nil then
            descriptors = agent.decode('[]')
            for _, name in ipairs(ctx.tool_names or policy.initial) do table.insert(descriptors, catalog[name]) end
        end
        return descriptors
    end

    local function instructions(resources)
        return systemInstructions(ctx.tool_names, resources, scriptTool.name)
    end

    return {restore=restore, tools=toolsForRequest, instructions=instructions}
end
