local function alias(target, key, names)
    for _, name in ipairs(names) do
        if target[key] == nil then target[key] = target[name] end
    end
end
local function editPair(value)
    return type(value) == 'table' and type(value.oldText) == 'string' and type(value.newText) == 'string'
end
local function normalizeEdit(item)
    if type(item) ~= 'table' then return item end
    local copy = table.clone(item)
    alias(copy, 'oldText', {'old_string', 'old_str', 'old'})
    alias(copy, 'newText', {'new_string', 'new_str', 'new'})
    return copy
end
local normalized = input.args
if type(normalized) == 'table' then
    normalized = table.clone(normalized)
    alias(normalized, 'path', {'file_path', 'filePath', 'filename', 'file', 'absolute_path'})
end
local value=guarded('edit', function(args)
    -- A streaming preview can arrive before the application normalizes a call.
    local target = table.clone(args)
    alias(target, 'path', {'file_path', 'filePath', 'filename', 'file', 'absolute_path'})
    alias(target, 'oldText', {'old_string', 'old_str', 'old'})
    alias(target, 'newText', {'new_string', 'new_str', 'new'})
    local raw = target.edits
    if type(raw) == 'string' and type(agent) == 'table' and type(agent.decode) == 'function' then
        local ok, parsed = pcall(agent.decode, raw)
        if ok then raw = parsed end
    end
    local edits = {}
    if type(raw) == 'table' then
        local single = normalizeEdit(raw)
        if #raw == 0 and editPair(single) then
            edits = {single}
        else
            for _, item in ipairs(raw) do table.insert(edits, normalizeEdit(item)) end
        end
    end
    if editPair(target) then
        table.insert(edits, {oldText=target.oldText, newText=target.newText})
    end
    local prepared, failed=prepareEdit({path=target.path, edits=edits})
    return failed or prepared.result
end, normalized)
if value.isError then return {errorText=value.content[1].text} end
return {diff=value.details.diff}
