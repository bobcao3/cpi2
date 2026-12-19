local function execute(args)
    return host.call('mcp.resources.list', {server=args.server, cursor=args.cursor or ''})
end

return define('mcp_list_resources', 'List MCP server resources. Pass the server name and the cursor from the previous page, if any.',
    {type='object',properties={server={type='string',description='MCP server name'},cursor={type='string',description='Pagination cursor'}},required={'server'},additionalProperties=false},
    {'mcp.resources.list'}, execute)
