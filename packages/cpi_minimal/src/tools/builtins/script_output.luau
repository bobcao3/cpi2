local function execute(args)
    return host.call('script.output', args)
end

return define('script_output', 'Save a private code-mode output artifact.',
    {type='object',properties={mime_type={type='string'},data={type='string'}},required={'mime_type','data'},additionalProperties=false},
    {'script.output'}, execute)
