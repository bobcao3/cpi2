local function execute(endpoint, args)
    local request = table.clone(args)
    request.path = path(if args.path == nil or args.path == '' then '.' else args.path)
    local response = host.call(endpoint, request)
    return result(response.text, if type(response.details) == 'table' then response.details else nil, response.is_error)
end

local function searchTool(name, description, parameters)
    local endpoint = 'workspace.' .. name
    return define(name, description, parameters, {endpoint}, function(args)
        return execute(endpoint, args)
    end, 'retry_safe')
end
