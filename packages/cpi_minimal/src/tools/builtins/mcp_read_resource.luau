local function execute(args)
    return host.call('mcp.resources.read', {server=args.server, uri=args.uri})
end

return define('mcp_read_resource', 'Read one MCP server resource by URI.',
    {type='object',properties={server={type='string',description='MCP server name'},uri={type='string',description='Resource URI'}},required={'server','uri'},additionalProperties=false},
    {'mcp.resources.read'}, execute)
