-- Decides which Durst jobs are reported, and against what.
--
-- An installation may bind a Script as `customer_mapper` that returns a table
-- of hooks. Each is called with its arguments and the default last:
--
--   include_job(job, printer, default)                report this job? (boolean)
--   job_number(job, printer, default)                 Cococo job number (string)
--   run_kind(job, printer, default)                   PRODUCTION, SETUP, PROOF, CALIBRATION or TEST
--   select_operation(job, operations, default)       operation ID, or false for none
--   capability_code(job, printer, default)           report capability code (string)
--   work_center_name(printer, default)                name of a created work centre
--   map_report(job, printer, default)                 replace the report input
--   map_status(event, printer, default)               replace the status input, or false to skip
--
-- A missing hook, or one that returns nil, keeps the default. A hook that
-- returns the wrong type, or a bound script that fails to load, is an error.

local M = {}

local RUN_KINDS = { PRODUCTION = true, SETUP = true, PROOF = true, CALIBRATION = true, TEST = true }

-- Durst job categories, lower-cased.
local CATEGORY_RUN_KINDS = {
  order = "PRODUCTION",
  test = "TEST",
  profiling = "CALIBRATION",
  proofing = "PROOF",
  setup = "SETUP",
}

local DEFAULT_CAPABILITY = "PRINT_WIDE_FORMAT"

-- A trimmed nonblank string, or nil for a missing, null or blank value.
local function text(value)
  if value == nil or json.isnull(value) then return nil end
  local trimmed = string.trim(tostring(value))
  if trimmed == "" then return nil end
  return trimmed
end

local function load_hooks()
  local ok, bindings = ctx.integration.getBindings()
  if not ok then error("durst: cannot read resource bindings") end
  if bindings.customer_mapper == nil then return {} end

  local hooks = ctx.script.load("customer_mapper")
  if type(hooks) ~= "table" then
    error("durst: customer_mapper must return a table")
  end
  return hooks
end

function M.new()
  local hooks = load_hooks()
  local mapper = {}

  local function apply(name, default, ...)
    local hook = hooks[name]
    if hook == nil then return default end
    if type(hook) ~= "function" then
      error("durst: customer_mapper." .. name .. " must be a function")
    end

    local arguments = { ... }
    table.insert(arguments, default)
    local value = hook(table.unpack(arguments))
    if value == nil then return default end
    return value
  end

  -- A job still printing has no end time and is not reported yet.
  function mapper.include_job(job, printer)
    local include = apply("include_job", text(job.endTime) ~= nil, job, printer)
    if type(include) ~= "boolean" then
      error("durst: include_job must return boolean or nil")
    end
    return include
  end

  function mapper.job_number(job, printer)
    local number = apply("job_number", text(job.externalId), job, printer)
    if number ~= nil and text(number) == nil then
      error("durst: job_number must return a nonblank string or nil")
    end
    return number
  end

  function mapper.run_kind(job, printer)
    local category = text(job.category)
    local default = category and CATEGORY_RUN_KINDS[string.lower(category)] or "PRODUCTION"
    local run_kind = apply("run_kind", default, job, printer)
    if not RUN_KINDS[run_kind] then
      error("durst: run_kind must return PRODUCTION, SETUP, PROOF, CALIBRATION, TEST or nil")
    end
    return run_kind
  end

  -- Default: the job's only operation on the printer's work centre; with
  -- none or several, the report is bound to the job only.
  function mapper.select_operation(job, operations)
    local default = nil
    if #operations == 1 then default = operations[1].id end

    local chosen = apply("select_operation", default, job, operations)
    if chosen == false then return nil end
    if chosen ~= nil and type(chosen) ~= "string" then
      error("durst: select_operation must return an operation ID, false or nil")
    end
    return chosen
  end

  function mapper.capability_code(job, printer)
    local code = apply("capability_code", DEFAULT_CAPABILITY, job, printer)
    if text(code) == nil then
      error("durst: capability_code must return a nonblank string or nil")
    end
    return code
  end

  function mapper.work_center_name(printer)
    local default = text(printer.systemName) or text(printer.systemNumber) or text(printer.id)
    local name = apply("work_center_name", default, printer)
    if text(name) == nil then
      error("durst: work_center_name must return a nonblank string or nil")
    end
    return name
  end

  function mapper.map_report(job, printer, default)
    local report = apply("map_report", default, job, printer)
    if type(report) ~= "table" then
      error("durst: map_report must return a table or nil")
    end
    return report
  end

  function mapper.map_status(event, printer, default)
    local status = apply("map_status", default, event, printer)
    if status ~= false and type(status) ~= "table" then
      error("durst: map_status must return a table, false or nil")
    end
    return status
  end

  return mapper
end

return M
