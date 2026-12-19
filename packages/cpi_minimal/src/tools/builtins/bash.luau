local function positive(text, fallback)
    local value = tonumber(text)
    return if value and value > 0 and value < math.huge then value else fallback
end
local defaultTimeout = positive(timeoutSetting, 300)
local maxTimeout = 24 * 3600
local maxOutput = math.max(1, math.floor(positive(outputSetting, 12000)))

local function execute(args)
    local timeout = args.timeout or defaultTimeout
    if timeout <= 0 or timeout ~= timeout or timeout == math.huge then
        return result('Invalid timeout ' .. tostring(timeout) .. ': give a positive number of seconds (default ' ..
            defaultTimeout .. ', max ' .. maxTimeout .. ').', nil, true)
    end
    if string.find(args.command, '\000', 1, true) then
        return result('Invalid command: contains null byte.', nil, true)
    end
    timeout = math.min(timeout, maxTimeout)
    local run = host.call('process.exec', {
        argv={'/bin/bash', '-c', args.command}, cwd=WORKSPACE,
        timeout_ms=math.max(1, math.floor(timeout*1000)), foreground_timeout=true, terminal_limit=maxOutput,
    })
    local note
    if run.timed_out then
        note = '[timed out after ' .. duration(timeout) ..
            ': the command was stopped; background jobs it started are still running. If it needs longer, run it again with a larger timeout (seconds), or in the background (nohup CMD > /tmp/NAME.log 2>&1 &) and check the log.]'
    elseif type(run.signal) == 'string' then note = '[killed by ' .. run.signal .. ']'
    elseif run.exit_code ~= 0 then note = '[exit code ' .. run.exit_code .. ']' end
    local text, details = shellOutput(run.output.content, run.output_path, maxOutput, run.elapsed_ms, note, run.timed_out)
    details.exitCode = run.exit_code
    return result(text, details, run.timed_out or run.exit_code ~= 0)
end

return define('bash',
    'Run a bash command in a fresh shell in the working directory and return its combined stdout and stderr. Stopped after ' ..
    defaultTimeout .. 's unless timeout is set; background jobs (cmd > log 2>&1 &) keep running. Output over ' ..
    maxOutput .. ' chars keeps the start and end, and the full output is saved to a file.',
    {type='object', required={'command'}, properties={
        command={type='string', description='Bash command to run'},
        timeout={type='number', description='Seconds before the command is stopped (default ' .. defaultTimeout .. ')'},
    }}, {'process.exec'}, execute)
