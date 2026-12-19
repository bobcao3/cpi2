local function execute(args)
    local prepared, failed=prepareEdit(args)
    if failed then return failed end
    host.call('files.write',prepared.write)
    return prepared.result
end

return define('edit',
    'Edit one file by exact text replacement. Each edits[].oldText must match exactly once in the original file (keep it small but unique); edits must not overlap. Put all changes to one file in a single call. The result shows the changed lines.',
    {type='object', required={'path','edits'}, properties={
        path={type='string'},
        edits={type='array', items={type='object', required={'oldText','newText'},
            properties={oldText={type='string'}, newText={type='string'}}}},
    }}, {'files.read','files.write','text.normalize_nfkc'}, execute)
