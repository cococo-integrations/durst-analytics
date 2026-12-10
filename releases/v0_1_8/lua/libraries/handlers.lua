-- Entry points for the manifest's Actions and timer. Their sources read the
-- instance configuration and call one of these; the logic lives here.

local M = {}

-- Lists the printers the API key can see and their linked work centres.
-- With input.create, creates the missing work centres.
function M.discover_printers(config, input)
  local create = input ~= nil and input.create == true
  local printers_lib = ctx.script.load("printers")
  local mapper = ctx.script.load("customer_mapping").new()

  local printers, reason = ctx.script.load("durst").client(config):printers()
  local result = { printers = json.array({}), work_centers_created = 0, stopped = nil }
  if printers == nil then
    result.stopped = reason
    return result
  end

  for _, printer in ipairs(printers) do
    local work_center_id, created = printers_lib.work_center(printer, mapper, create)
    if created then result.work_centers_created = result.work_centers_created + 1 end
    table.insert(result.printers, printers_lib.describe(printer, work_center_id))
  end
  return result
end

-- One page of GET /api/v1/printers exactly as Durst sent it: the status and
-- the undecoded body, cursors included. Not decoding it keeps it cheap for
-- every client to pass on. Reads only.
function M.dump_printers(config, input)
  local query = { limit = 100 }
  if input ~= nil and type(input.after) == "string" and input.after ~= "" then query.after = input.after end
  local page, reason = ctx.script.load("durst").client(config):raw("/api/v1/printers", query)
  if page == nil then return { stopped = reason } end
  return { status = page.status, body = page.body }
end

-- The Durst endpoints dump_endpoint may read: the path after
-- /api/v1/printers/<id>, whether it needs a from/to range, and whether it pages.
local ENDPOINTS = {
  printers      = { list = true, paged = true },
  printer       = { suffix = "" },
  substrates    = { suffix = "/substrates", paged = true },
  status        = { suffix = "/status" },
  messages      = { suffix = "/messages", ranged = true, paged = true },
  kpis          = { suffix = "/kpis", ranged = true, paged = true },
  jobs          = { suffix = "/jobs", ranged = true, paged = true },
  ["ink-batches"] = { suffix = "/ink-batches", ranged = true, paged = true },
  events        = { suffix = "/events", ranged = true, paged = true },
}

local function iso(value, name)
  if type(value) ~= "string" or not string.match(value, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d") then
    error("dump_endpoint: " .. name .. " must be an ISO-8601 time, e.g. 2026-12-01T00:00:00Z")
  end
  return value
end

-- One request to one Durst endpoint, exactly as Durst answers it: status,
-- undecoded body and rate-limit headers. Everything is checked before the
-- request, so a refused input costs none of the API key's budget. Reads only.
function M.dump_endpoint(config, input)
  input = input or {}
  local endpoint = ENDPOINTS[input.endpoint]
  if endpoint == nil then error("dump_endpoint: unknown endpoint " .. tostring(input.endpoint)) end

  local path = "/api/v1/printers"
  if not endpoint.list then
    if type(input.printer) ~= "string" or not string.match(input.printer, "^[%w_%-]+$") then
      error("dump_endpoint: " .. input.endpoint .. " needs a Durst printer ID")
    end
    path = path .. "/" .. input.printer .. endpoint.suffix
  end

  local query = {}
  if endpoint.ranged then
    query.from = iso(input.from, "from")
    query.to = iso(input.to, "to")
    if query.from > query.to then error("dump_endpoint: from must be before to") end
    if input.endpoint == "jobs" and input.rangeMode ~= nil then query.rangeMode = input.rangeMode end
  end
  if endpoint.paged then
    local limit = input.limit or 100
    if type(limit) ~= "number" or limit < 1 or limit > 100 or limit ~= math.floor(limit) then
      error("dump_endpoint: limit must be a whole number from 1 to 100")
    end
    query.limit = limit
    if type(input.after) == "string" and input.after ~= "" then query.after = input.after end
  end
  if input.endpoint == "substrates" and input.isDeleted ~= nil then query.isDeleted = input.isDeleted end

  local page, reason = ctx.script.load("durst").client(config):raw(path, query)
  if page == nil then return { stopped = reason } end
  return { status = page.status, body = page.body, rate = page.rate }
end

-- Shows what a sync of the range would send, without writing.
function M.preview_jobs(config, input)
  return ctx.script.load("sync").range(config, input.from_date, input.to_date,
    { write = false, printer = input.printer, after = input.after })
end

function M.sync_jobs(config, input)
  return ctx.script.load("sync").range(config, input.from_date, input.to_date,
    { write = true, printer = input.printer, after = input.after })
end

-- Backfills one printer's status for a range of UTC days, a page at a time;
-- input.after carries on from an earlier result's next_after.
function M.sync_status(config, input)
  return ctx.script.load("sync").status_range(config, input.from_date, input.to_date,
    { printer = input.printer, after = input.after })
end

-- The scheduled sync. It fires on schedule but only does work when the
-- instance configuration enables it (absent means off).
function M.sync_fleet(config)
  if config.schedule_sync ~= true then
    ctx.log.info("scheduled sync is disabled in the instance configuration; skipping", nil)
    return nil
  end

  local result = ctx.script.load("sync").fleet(config)

  local counts = result.counts
  local summary = string.format(
    "synced fleet rows=%d written=%d skipped=%d conflicts=%d failed=%d events=%d work_centers_created=%d",
    counts.rows, counts.written, counts.skipped, counts.conflicts, counts.failed,
    counts.events, counts.work_centers_created)
  if result.stopped ~= nil then
    summary = summary .. " stopped=" .. tostring(result.stopped)
  end
  -- Using up the request budget is how a run normally ends: the next run
  -- carries on. Any other early stop, a failure or a conflict is a warning.
  local early = result.stopped ~= nil and result.stopped ~= "request_budget"
  if counts.failed > 0 or counts.conflicts > 0 or early then
    ctx.log.warn(summary, { problems = result.problems })
  else
    ctx.log.info(summary, nil)
  end
  return result
end

return M
