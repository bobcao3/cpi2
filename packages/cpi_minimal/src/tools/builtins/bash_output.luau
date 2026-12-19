-- Oppi budgets in UTF-16 code units. Keep the byte boundaries of complete
-- code points so that every returned block remains valid UTF-8.
local function truncate(text, path, maxOutput)
    if #text <= maxOutput then return text end
    local head = math.floor(maxOutput / 3)
    local tail = maxOutput - head
    local units, lines = 0, 0
    local headEnd, headUnits, headLines, newline = 0, 0, 0, -1
    for at, cp in utf8.codes(text) do
        if cp == 10 then
            lines += 1
            if units <= head then
                headEnd, headUnits, headLines, newline = at, units + 1, lines, units
            end
        end
        if units <= head and newline < head / 2 then
            headEnd, headUnits, headLines = at - 1, units, lines - (if cp == 10 then 1 else 0)
        end
        units += if cp > 65535 then 2 else 1
    end
    if units <= maxOutput then return text end
    local total = lines + (if string.sub(text, -1) == '\n' then 0 else 1)
    local tailStart, tailUnits, tailLines = #text + 1, 0, 0
    local at = #text
    while at > 0 do
        local byte = string.byte(text, at)
        if byte < 128 or byte >= 192 then
            local width = if byte >= 240 then 2 else 1
            if tailUnits + width > tail then break end
            if byte == 10 then tailLines += 1 end
            tailStart, tailUnits = at, tailUnits + width
        end
        at -= 1
    end
    local nextLine = string.find(text, '\n', tailStart, true)
    if nextLine then
        local distance = 0
        for _, cp in utf8.codes(string.sub(text, tailStart, nextLine - 1)) do
            distance += if cp > 65535 then 2 else 1
        end
        if tail - tailUnits + distance <= tail / 2 then
            tailStart, tailUnits, tailLines = nextLine + 1, tailUnits - distance - 1, tailLines - 1
        end
    end
    local first = headLines + 1
    local last = lines - tailLines
    if string.byte(text, tailStart) ~= 10 and string.byte(text, tailStart - 1) ~= 10 then last += 1 end
    local prefix = string.sub(text, 1, headEnd)
    local separator = if string.sub(prefix, -1) == '\n' then '' else '\n'
    local marker = string.format("[... %d chars omitted (lines %d-%d of %d). Full output (%d lines): %s. Search it with grep -n PATTERN %s, or print a range with sed -n 'START,ENDp' %s. ...]",
        units - headUnits - tailUnits, first, math.max(first, last), total, total, path, path, path)
    return prefix .. separator .. marker .. '\n' .. string.sub(text, tailStart), path
end

local function duration(seconds)
    if seconds < 60 then
        -- ECMAScript toFixed rounds exact ties up. The only binary-exact
        -- halfway fractions at one decimal place are .25 and .75.
        if seconds % 0.5 == 0.25 then
            return string.format('%d.%ds', math.floor(seconds), math.ceil(seconds % 1 * 10))
        end
        return string.format('%.1fs', seconds)
    end
    return string.format('%dm%02ds', math.floor(seconds/60), math.floor(seconds%60 + 0.5))
end
local function bodyText(text)
    local last = #text
    while last > 0 and string.byte(text, last) == 10 do last -= 1 end
    for _, cp in utf8.codes(text) do
        if not ((cp >= 9 and cp <= 13) or cp == 32 or cp == 160 or cp == 0x1680
            or (cp >= 0x2000 and cp <= 0x200a) or cp == 0x2028 or cp == 0x2029
            or cp == 0x202f or cp == 0x205f or cp == 0x3000 or cp == 0xfeff) then
            return string.sub(text, 1, last)
        end
    end
    return '(no output)'
end

local function shellOutput(content, path, limit, elapsed, note, timedOut)
    local output, fullPath = truncate(content, path, limit)
    local seconds = elapsed / 1000
    if not timedOut and seconds >= 30 then
        note = (if note then note .. ' ' else '') .. '[took ' .. duration(seconds) .. ']'
    end
    local body = bodyText(output)
    return if note then body .. '\n' .. note else body, {seconds=seconds, timedOut=timedOut, fullOutputPath=fullPath}
end
