-- Builds a createProductionReport input from one Durst job.
--
-- This only shapes the payload; nothing here calls the platform.
--
-- One Durst job statistic is one report. Its uuid is the report's source
-- series and its modified time the revision, so sending a job again is
-- recognised by the platform instead of creating a second report. Durst's
-- times are already UTC.

local M = {}

-- A trimmed nonblank string, or nil for a missing, null or blank value.
local function text(value)
  if value == nil or json.isnull(value) then return nil end
  local trimmed = string.trim(tostring(value))
  if trimmed == "" then return nil end
  return trimmed
end

-- nil for a missing value; an error for anything that is not a finite,
-- nonnegative number.
local function amount(value, name)
  local raw = text(value)
  if raw == nil then return nil end

  local number = tonumber(raw)
  if number == nil then
    error("durst: " .. name .. " must be a number")
  end
  -- NaN is the only value that differs from itself.
  if number ~= number or number == math.huge or number < 0 then
    error("durst: " .. name .. " must be a finite nonnegative number")
  end
  return number
end

local function positive(value, name)
  local number = amount(value, name)
  if number ~= nil and number > 0 then return number end
  return nil
end

local function ink_names(printer)
  local names = {}
  for _, ink in ipairs(printer.inkConfiguration or {}) do
    local name = text(ink.name)
    if ink.id ~= nil and name ~= nil then names[tostring(ink.id)] = name end
  end
  return names
end

-- Durst gives a roll of unknown length as 10^7 mm.
local UNKNOWN_ROLL_LENGTH = 1.0E+7

-- Media used, in m²: the printed area widened to the roll's full width.
-- Not substrateSqm, which is the roll's nominal area (width × length of the
-- roll), whatever the job. A job that printed nothing (area 0, as Durst
-- reports failed and stopped jobs) used an unknown amount, so none is
-- reported.
local function substrate_used(job)
  local printed = positive(job.area, "area")
  local width = positive(job.width, "width")
  local roll = positive(job.substrateWidth, "substrate width")
  if printed == nil or width == nil or roll == nil then return nil end
  return printed * roll / width
end

local function consumption(job, printer)
  local lines = {}

  local area = substrate_used(job)
  if area ~= nil then
    table.insert(lines, {
      stockableType = "SUBSTRATE",
      label = text(job.substrate) or "substrate",
      quantity = area,
      unit = "SQUARE_METERS",
    })
  end

  local names = ink_names(printer)
  for _, ink in ipairs(job.inkConsumption or {}) do
    local channel = text(ink.inkConfigurationId)
    local litres = positive(ink.consumption, "ink consumption")
    if channel ~= nil and litres ~= nil then
      table.insert(lines, {
        stockableType = "INK",
        stockableExternalId = channel,
        label = names[channel] or ("ink " .. channel),
        quantity = litres,
        unit = "LITERS",
      })
    end
  end

  return lines
end

-- A setting's text, or nil for Durst's "-" (none).
local function setting(value)
  local present = text(value)
  if present == "-" then return nil end
  return present
end

local function whole(value, name)
  local number = amount(value, name)
  if number == nil then return nil end
  if number ~= math.floor(number) then error("durst: " .. name .. " must be a whole number") end
  return math.floor(number)
end

-- Printer settings. Those the platform reads into the report's typed fields
-- use its keys (/dpi/…, /mode, /passes, /direction, /colorPolicy,
-- /saveInkMethod, /speedMode); the rest stays under /custom/durst/.
local function operation_data(job)
  local entries = {}
  local function add(key, value)
    if value ~= nil then table.insert(entries, { key = key, value = value }) end
  end

  add("/dpi/horizontal", amount(job.horizontalResolution, "horizontal resolution"))
  add("/dpi/vertical", amount(job.verticalResolution, "vertical resolution"))
  add("/mode", setting(job.printMode))
  add("/passes", whole(job.printPasses, "print passes"))
  add("/direction", setting(job.printDirection))
  add("/colorPolicy", setting(job.colorPolicy))
  add("/saveInkMethod", setting(job.saveInkMethod))
  add("/speedMode", setting(job.speedMode))
  add("/custom/durst/state", text(job.state))
  add("/custom/durst/category", text(job.category))
  add("/custom/durst/speed", amount(job.speed, "speed"))
  add("/custom/durst/curingType", text(job.curingType))
  add("/custom/durst/curingMode", text(job.curingMode))
  add("/custom/durst/curingLevel", amount(job.curingLevel, "curing level"))
  add("/custom/durst/headMediaDistance", amount(job.headMediaDistance, "head-media distance"))
  return entries
end

local function grouping_keys(job, printer)
  local keys = {}
  local function add(key, value)
    local present = text(value)
    if present ~= nil then table.insert(keys, { key = key, value = present }) end
  end

  add("jobId", job.jobId)
  add("printJobId", job.printJobId)
  add("externalId", job.externalId)
  add("durstWorkflowProductionJobId", job.durstWorkflowProductionJobId)
  add("systemNumber", printer.systemNumber)
  return keys
end

-- context:
--   run_kind          PRODUCTION, TEST, …
--   capability_code   the report's capability
--   job_id            Cococo job the job number resolved to, if any
--   operation_id      Cococo operation chosen for the job, if any
--   work_center_id    the printer's work centre, if linked
function M.build(job, printer, context)
  context = context or {}

  local uuid = text(job.uuid)
  if uuid == nil then error("durst: a job uuid is required") end
  local modified = text(job.modified)
  if modified == nil then error("durst: a modified time is required for job " .. uuid) end

  local run_kind = context.run_kind or "PRODUCTION"

  local report = {
    name = text(job.title),
    source = { series = "durst:" .. uuid, revision = modified },
    runKind = run_kind,
    capabilityCode = context.capability_code,

    jobId = context.job_id,
    operationId = context.operation_id,
    workCenterId = context.work_center_id,

    startedAt = text(job.startTime),
    endedAt = text(job.endTime),

    actualPrintingDurationSeconds = amount(job.printDuration, "print duration"),
    totalPlanned = amount(job.expectedCopies, "expected copies"),
    errorCode = text(job.errorNr),

    substrateName = text(job.substrate),
    substrateType = text(job.substrateType),

    metadata = {
      durst = {
        printerId = text(printer.id),
        systemNumber = text(printer.systemNumber),
        jobId = text(job.jobId),
        printJobId = text(job.printJobId),
        uuid = uuid,
        state = text(job.state),
        category = text(job.category),
        modified = modified,
      },
    },
  }

  -- A failed run says so in the report's own fields, so a reader needs no
  -- Durst metadata to find it. Stopped runs show as goodCount below
  -- totalPlanned; an error number alone is not a failure.
  local state = text(job.state)
  if state ~= nil and string.lower(state) == "error" then report.errorSeverity = "ERROR" end

  local good = amount(job.completedCopies, "completed copies")
  if good ~= nil then
    report.goodCount = good
    report.countUnit = "CUSTOM"
    report.customCountUnit = "copies"
  end

  local area = amount(job.area, "area")
  if area ~= nil then report.areaPrinted = { unit = "M2", value = area } end

  local width = positive(job.substrateWidth, "substrate width")
  if width ~= nil then report.substrateWidth = { unit = "MM", value = width } end
  local roll_length = positive(job.substrateLength, "substrate length")
  if roll_length ~= nil and roll_length ~= UNKNOWN_ROLL_LENGTH then
    report.substrateLength = { unit = "MM", value = roll_length }
  end

  -- Durst gives a failed job its planned size with an area of 0; only a job
  -- that printed something has a printed size.
  if area ~= nil and area > 0 then
    local printed_width = positive(job.width, "width")
    if printed_width ~= nil then report.widthPrinted = { unit = "MM", value = printed_width } end
    local printed_length = positive(job.length, "length")
    if printed_length ~= nil then report.lengthPrinted = { unit = "MM", value = printed_length } end
  end

  local thickness = positive(job.substrateThickness, "substrate thickness")
  if thickness ~= nil then report.substrateThickness = { unit = "MM", value = thickness } end

  local lines = consumption(job, printer)
  if #lines > 0 then report.consumption = lines end

  local observations = operation_data(job)
  if #observations > 0 then report.operationData = observations end

  local keys = grouping_keys(job, printer)
  if #keys > 0 then report.groupingKeys = keys end

  -- A final report is immutable, and the platform requires it to measure
  -- something. An order job stays a draft until its Cococo job is known, so
  -- a later sync can bind it; other runs need no job.
  local measured = good ~= nil or report.actualPrintingDurationSeconds ~= nil or #lines > 0
  report.isFinal = measured and (run_kind ~= "PRODUCTION" or context.job_id ~= nil)

  return report
end

return M
