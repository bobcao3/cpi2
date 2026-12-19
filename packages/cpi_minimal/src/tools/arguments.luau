-- Normalize at the application boundary, before hooks and the VM's strict
-- schema check. Never rewrite the assistant's recorded function call.
local pathAliases = {'file_path', 'filePath', 'filename', 'file', 'absolute_path'}
local parameters = {
    bash={{'command', 'string', {'cmd','script'}}, {'timeout','seconds',{'timeout_seconds','timeoutSeconds','timeout_sec'}}},
    read={{'path','string',pathAliases}, {'offset','first line, 1-based',{'start_line','line'}}, {'limit','number of lines',{'lines','max_lines'}}},
    write={{'path','string',pathAliases}, {'content','string',{'contents','text','data'}}},
    edit={{'path','string',pathAliases}, {'edits','list of {oldText, newText}'}},
}
local jsonNull = agent.decode('null')
local function arrayArgument(value)
    return type(value) == 'table' and value ~= jsonNull and
        (#value > 0 or (next(value) == nil and agent.encode(value) == '[]'))
end
local function isObject(value)
    return type(value) == 'table' and value ~= jsonNull and not arrayArgument(value)
end
local function alias(args, key, names)
    local changed = false
    for _, name in ipairs(names) do
        if args[name] ~= nil then
            if args[key] == nil then args[key] = args[name] end
            args[name] = nil
            changed = true
        end
    end
    return changed
end
local function editAliases(item)
    local oldChanged = alias(item, 'oldText', {'old_string','old_str','old'})
    local newChanged = alias(item, 'newText', {'new_string','new_str','new'})
    return oldChanged or newChanged
end
local function editPair(value)
    return type(value) == 'table' and type(value.oldText) == 'string' and type(value.newText) == 'string'
end
local function editArguments(args)
    local changed = editAliases(args)
    local edits = args.edits
    -- Oppi aliases array elements before Pi parses legacy single objects
    -- and JSON-encoded edit lists.
    if arrayArgument(edits) then
        local list, listChanged = agent.decode('[]'), false
        for _, item in ipairs(edits) do
            if isObject(item) then
                local copy = table.clone(item)
                if editAliases(copy) then
                    item = copy
                    listChanged = true
                end
            end
            table.insert(list, item)
        end
        if listChanged then
            args.edits = list
            changed = true
        end
    elseif type(edits) == 'string' then
        local ok, parsed = pcall(agent.decode, edits)
        if ok then
            if arrayArgument(parsed) then
                for _, item in ipairs(parsed) do
                    if isObject(item) then editAliases(item) end
                end
                args.edits = parsed
                changed = true
            elseif isObject(parsed) then
                editAliases(parsed)
                if editPair(parsed) then
                    args.edits = {parsed}
                    changed = true
                end
            end
        end
    elseif isObject(edits) then
        local copy = table.clone(edits)
        editAliases(copy)
        if editPair(copy) then
            args.edits = {copy}
            changed = true
        end
    end
    if editPair(args) then
        local list = agent.decode('[]')
        if arrayArgument(args.edits) then
            for _, item in ipairs(args.edits) do table.insert(list, item) end
        end
        table.insert(list, {oldText=args.oldText, newText=args.newText})
        args.edits = list
        args.oldText, args.newText = nil, nil
        changed = true
    end
    return changed
end

local function scalar(value, expected)
    if expected == 'number' and type(value) == 'string' and string.match(value, '^%d+(%.%d+)?$') then
        local n = tonumber(value)
        if n and n == n and math.abs(n) < math.huge then return n end
    end
    return value
end

-- Table iteration order is not the order in the model's JSON. Consult the
-- recorded call lazily, only when rendering an argument diagnostic.
local function argumentOrder(source)
    local positions = {}
    local text = if source then source() else ''
    local function position(key)
        if not positions[key] then positions[key] = string.find(text, agent.encode(key), 1, true) or math.huge end
        return positions[key]
    end
    return function(a, b)
        local x, y = position(a), position(b)
        if x == y then return a < b end
        return x < y
    end
end

local function pretty(value, indent, order)
    if type(value) ~= 'table' or value == jsonNull or next(value) == nil then return agent.encode(value) end
    local rows, pad = {}, indent .. '  '
    local array = arrayArgument(value)
    if array then
        for _, child in ipairs(value) do table.insert(rows, pad .. pretty(child, pad, order)) end
    else
        local keys = {}
        for key in pairs(value) do table.insert(keys, key) end
        table.sort(keys, order)
        for _, key in ipairs(keys) do table.insert(rows, pad .. agent.encode(key) .. ': ' .. pretty(value[key], pad, order)) end
    end
    return (if array then '[' else '{') .. '\n' .. table.concat(rows, ',\n') .. '\n' .. indent .. (if array then ']' else '}')
end

local function prepareArguments(name, raw, schema, source)
    local spec = parameters[name]
    if not spec then return raw end
    local function invalid(reason, args)
        error('Validation failed for tool "' .. name .. '":\n  - ' .. reason .. '\n\nReceived arguments:\n' .. pretty(args, '', argumentOrder(source)), 0)
    end
    if type(raw) ~= 'table' or raw == jsonNull or arrayArgument(raw) then invalid('root: must be object', raw) end
    local args, changed = table.clone(raw), false
    for _, field in ipairs(spec) do
        if field[3] and alias(args, field[1], field[3]) then changed = true end
    end
    if name == 'edit' and editArguments(args) then changed = true end
    local missing = {}
    for _, key in ipairs(schema.required) do
        if args[key] == nil then table.insert(missing, '"' .. key .. '"') end
    end
    if #missing > 0 then
        local unknown, expected = {}, {}
        for key in pairs(args) do
            if not schema.properties[key] then table.insert(unknown, key) end
        end
        table.sort(unknown, argumentOrder(source))
        for i, key in ipairs(unknown) do unknown[i] = '"' .. key .. '"' end
        for _, field in ipairs(spec) do
            local required = if table.find(schema.required, field[1]) then 'required' else 'optional'
            table.insert(expected, field[1] .. ' (' .. field[2] .. ', ' .. required .. ')')
        end
        error(name .. ': missing required argument ' .. table.concat(missing, ', ') .. '.' ..
            (if #unknown > 0 then ' Unknown argument ' .. table.concat(unknown, ', ') .. '.' else '') ..
            ' ' .. name .. ' takes: ' .. table.concat(expected, ', ') .. '.', 0)
    end
    for _, field in ipairs(spec) do
        local key = field[1]
        local value, expected = args[key], schema.properties[key].type
        if value == jsonNull and not table.find(schema.required, key) then
            args[key] = nil
            changed = true
        elseif expected == 'array' then
            if not arrayArgument(value) then invalid(key .. ': must be array', args) end
            for i, edit in ipairs(value) do
                local location = 'edits.' .. (i-1)
                if not isObject(edit) then invalid(location .. ': must be object', args) end
                local absent = {}
                for _, part in ipairs(schema.properties.edits.items.required) do
                    if edit[part] == nil then table.insert(absent, part) end
                end
                if #absent > 0 then invalid(location .. '.' .. absent[1] .. ': must have required properties ' .. table.concat(absent, ', '), args) end
                for _, part in ipairs(schema.properties.edits.items.required) do
                    if type(edit[part]) ~= 'string' then invalid(location .. '.' .. part .. ': must be string', args) end
                end
            end
        elseif value ~= nil then
            local converted = scalar(value, expected)
            if type(converted) ~= expected then invalid(key .. ': must be ' .. expected, args) end
            if converted ~= value then
                args[key] = converted
                changed = true
            end
        end
    end
    return if changed then args else raw
end
