local function execute(args)
    return host.call('mcp.call', args)
end

return define('mcp_call', 'Dispatch a discovered MCP tool.',
    {type='object',properties={server={type='string'},tool={type='string'},arguments={type='object',properties={},additionalProperties=true}},required={'server','tool','arguments'},additionalProperties=false},
    {'mcp.call'}, execute)
