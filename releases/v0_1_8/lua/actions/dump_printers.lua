local input = ...

local ok, config = ctx.config.get()
if not ok then error("durst: cannot read instance configuration") end

return ctx.script.load("handlers").dump_printers(config, input or {})
