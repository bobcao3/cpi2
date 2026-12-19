local function execute(args)
    host.call('files.write', {path=path(args.path), content=args.content})
    local count = 0
    for i=1,#args.content do
        if string.byte(args.content, i) == 10 then count += 1 end
    end
    if #args.content > 0 and string.sub(args.content, -1) ~= '\n' then count += 1 end
    return result(string.format('Wrote %s (%d line%s, %d bytes).', args.path, count,
        if count == 1 then '' else 's', #args.content))
end

return define('write',
    "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.",
    {type='object', required={'path','content'}, properties={
        path={type='string', description='Path to the file to write (relative or absolute)'},
        content={type='string', description='Content to write to the file'},
    }}, {'files.write'}, execute)
