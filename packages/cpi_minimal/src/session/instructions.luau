-- The active list is the same ordered list used for the provider declarations.
local function systemInstructions(names, resources, scriptName)
    local parts = {
        'You are cpi, an autonomous coding agent working in a terminal.',
        'Tools: ' .. (if #names == 0 then '(none)' else table.concat(names, ', ')) .. '.',
    }
    local scripted = table.find(names, scriptName) ~= nil
    if scripted then parts[2] ..= '\nAdditional tools may be available through ' .. scriptName .. '.' end

    table.insert(parts, [=[Rules:
- Prefer read/write/edit tools over shell
- In shell use `fd` instead of `find` and `rg` instead of `grep -r`
- Use the facts the task and its files give you (dates, versions, paths, data) over your own assumptions.]=])

    local reader = if table.find(names, 'read') then 'read' elseif table.find(names, 'bash') then 'bash' else nil
    if reader and resources.skills and #resources.skills > 0 then
        local lines = {'Skills:', 'Use ' .. reader .. ' to load the skill when its description matches the task. Resolve relative paths from its directory.'}
        for _, skill in ipairs(resources.skills) do
            table.insert(lines, '- ' .. skill.name .. ' (' .. skill.path .. '): ' .. skill.description)
        end
        table.insert(parts, table.concat(lines, '\n'))
    end
    if scripted and resources.servers and #resources.servers > 0 then
        local servers = 'MCP servers (use searchTools from ' .. scriptName .. '):'
        for i, server in ipairs(resources.servers) do
            local line = '\n- mcp__' .. server.name
            local remaining = #resources.servers - i + 1
            local available = 4096 - #servers - #line - (if remaining > 1 then 96 else 0)
            if available < 0 then
                servers ..= '\n- … ' .. remaining .. ' more. Use searchTools() to discover them.'
                break
            end
            local description = server.description
            local limit = math.min(250, available - 2)
            if limit > 3 and #description > 0 then
                if #description > limit then
                    local stop = limit - 3
                    while string.byte(description, stop + 1) >= 128 and string.byte(description, stop + 1) < 192 do stop -= 1 end
                    description = string.sub(description, 1, stop) .. '…'
                end
                line ..= ': ' .. description
            end
            servers ..= line
        end
        table.insert(parts, servers)
    end
    table.insert(parts, 'Working directory: ' .. resources.cwd)
    return table.concat(parts, '\n\n')
end
