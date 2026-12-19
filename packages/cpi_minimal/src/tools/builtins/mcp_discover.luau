local function execute(args)
    return host.call('mcp.tools', args)
end

return define('mcp_discover', 'Discover one configured MCP source.',
    {type='object',properties={server={type='string'},refresh={type='boolean'}},required={'server'},additionalProperties=false},
    {'mcp.tools'}, execute)
