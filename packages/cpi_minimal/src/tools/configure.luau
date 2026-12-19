ctx.product = 'cpi-minimal'
ctx.workspace = input.workspace
ctx.operations = {}
for _, name in ipairs(input.operations) do ctx.operations[name] = true end
return true
