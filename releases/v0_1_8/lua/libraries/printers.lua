-- Durst printers as Cococo work centres.
--
-- A printer's work centre is the one whose external ID is
-- durst:<systemNumber>. To link an existing work centre, set that external
-- ID on it; there is no other mapping.

local M = {}

local function text(value)
  if value == nil or json.isnull(value) then return nil end
  local trimmed = string.trim(tostring(value))
  if trimmed == "" then return nil end
  return trimmed
end

function M.external_id(printer)
  local key = text(printer.systemNumber) or text(printer.id)
  if key == nil then
    error("durst: printer has neither a system number nor an id")
  end
  return "durst:" .. key
end

-- The printer's work centre ID, or nil. With `create`, a missing work
-- centre is created. Returns the ID and whether it was created.
function M.work_center(printer, mapper, create)
  local cococo = ctx.script.load("cococo")
  local external_id = M.external_id(printer)

  local found = cococo.find_work_center(external_id)
  if found ~= nil then return found.id, false end
  if not create then return nil, false end

  local id = cococo.create_work_center({
    name = mapper.work_center_name(printer),
    externalId = external_id,
    resourceType = "MACHINE",
  })
  return id, true
end

function M.describe(printer, work_center_id)
  return {
    id = text(printer.id),
    systemNumber = text(printer.systemNumber),
    systemName = text(printer.systemName),
    systemType = text(printer.systemType),
    timeZone = text(printer.timeZone),
    workCenterId = work_center_id,
    workCenterExternalId = M.external_id(printer),
  }
end

return M
