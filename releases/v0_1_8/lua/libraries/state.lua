-- Where each printer's sync has reached, kept between runs in the
-- printer_state and run_state data containers.

local M = {}

local RUN_RECORD = "fleet"

local function get(name, schema)
  local ok, record = ctx.store.get(name, schema)
  if not ok then error("durst: cannot read state " .. schema .. "/" .. name) end
  if record == nil or json.isnull(record) or type(record.data) ~= "table" then return {} end
  return record.data
end

local function put(name, data, schema)
  local ok = ctx.store.put(name, data, schema)
  if not ok then error("durst: cannot write state " .. schema .. "/" .. name) end
end

-- { jobs_watermark?, status_watermark?, last_phase? }
function M.printer(printer_id)
  return get(printer_id, "printer_state")
end

function M.save_printer(printer_id, record)
  put(printer_id, record, "printer_state")
end

function M.next_index()
  return get(RUN_RECORD, "run_state").next_index or 0
end

function M.save_next_index(index)
  put(RUN_RECORD, { next_index = index }, "run_state")
end

return M
