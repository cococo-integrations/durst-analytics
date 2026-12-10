local t = require("test")
local subject = require("cococo.subject")

local function empty_counts()
  return { rows = 0, written = 0, skipped = 0, conflicts = 0, failed = 0, events = 0, work_centers_created = 0 }
end

-- Fake libraries that record how the handlers called them.
local function with_libraries(fleet_result, overrides)
  local calls = { ranges = {}, fleets = 0, created = {} }
  overrides = overrides or {}
  local libraries = {
    sync = {
      range = function(config, from_date, to_date, options)
        table.insert(calls.ranges, { from_date = from_date, to_date = to_date, write = options.write, printer = options.printer, after = options.after })
        return { counts = empty_counts(), problems = {} }
      end,
      status_range = function(config, from_date, to_date, options)
        calls.status = { from_date = from_date, to_date = to_date, printer = options.printer, after = options.after }
        return { counts = empty_counts(), problems = {} }
      end,
      fleet = function()
        calls.fleets = calls.fleets + 1
        return fleet_result or { counts = empty_counts(), problems = {} }
      end,
    },
    durst = {
      client = function()
        return { printers = function()
          if overrides.refused then return nil, overrides.refused end
          return { { id = "p1", systemNumber = "9001" } }
        end,
        raw = function(_, path, query)
          calls.raw = { path = path, query = query }
          if overrides.refused then return nil, overrides.refused end
          return { status = 200, body = '{"items":[]}', rate = { ["ratelimit-remaining"] = "4" } }
        end }
      end,
    },
    printers = {
      work_center = function(printer, _, create)
        table.insert(calls.created, create)
        if create then return "wcr_new", true end
        return nil, false
      end,
      describe = function(printer, work_center_id) return { id = printer.id, workCenterId = work_center_id } end,
    },
    customer_mapping = { new = function() return {} end },
  }
  t.mock.host("ctx.script.load"):using(function(name) return libraries[name] end)
  t.mock.host("ctx.log.info"):returns(nil)
  t.mock.host("ctx.log.warn"):using(function(message) calls.warned = message end)
  return calls
end

t.it("previews without writing and syncs with writing", function()
  local calls = with_libraries()
  local handlers = subject.load()
  local input = { from_date = "2026-01-01", to_date = "2026-01-03", printer = "9001" }

  handlers.preview_jobs({}, input)
  handlers.sync_jobs({}, input)

  t.expect(calls.ranges[1].write):eq(false)
  t.expect(calls.ranges[2].write):eq(true)
  t.expect(calls.ranges[2].from_date):eq("2026-01-01")
  t.expect(calls.ranges[2].to_date):eq("2026-01-03")
  t.expect(calls.ranges[2].printer):eq("9001")
end)

t.it("passes a jobs cursor through", function()
  local calls = with_libraries()
  subject.load().sync_jobs({}, { from_date = "2026-12-01", to_date = "2026-12-01", printer = "9001", after = "j2" })
  t.expect(calls.ranges[1].after):eq("j2")
end)

t.it("backfills one printer's status from a cursor", function()
  local calls = with_libraries()
  subject.load().sync_status({}, { from_date = "2026-12-01", to_date = "2026-12-02", printer = "9001", after = "c2" })
  t.expect(calls.status.from_date):eq("2026-12-01")
  t.expect(calls.status.to_date):eq("2026-12-02")
  t.expect(calls.status.printer):eq("9001")
  t.expect(calls.status.after):eq("c2")
end)

t.it("skips the scheduled sync unless it is enabled", function()
  local calls = with_libraries()
  t.expect(subject.load().sync_fleet({}) == nil):eq(true)
  t.expect(calls.fleets):eq(0)
end)

t.it("syncs the fleet on schedule when enabled", function()
  local calls = with_libraries()
  subject.load().sync_fleet({ schedule_sync = true })
  t.expect(calls.fleets):eq(1)
  t.expect(calls.warned == nil):eq(true)
end)

t.it("warns when a scheduled sync stops early", function()
  local calls = with_libraries({ counts = empty_counts(), problems = {}, stopped = "rate_limited" })
  subject.load().sync_fleet({ schedule_sync = true })
  t.expect(string.find(calls.warned, "stopped=rate_limited", 1, true) ~= nil):eq(true)
end)

t.it("logs a run that used its request budget as information, not a warning", function()
  local calls = with_libraries({ counts = empty_counts(), problems = {}, stopped = "request_budget" })
  subject.load().sync_fleet({ schedule_sync = true })
  t.expect(calls.warned == nil):eq(true)
end)

t.it("still warns when a run that used its budget had failures", function()
  local counts = empty_counts()
  counts.failed = 1
  local calls = with_libraries({ counts = counts, problems = {}, stopped = "request_budget" })
  subject.load().sync_fleet({ schedule_sync = true })
  t.expect(string.find(calls.warned, "failed=1", 1, true) ~= nil):eq(true)
end)

t.it("discovers printers, creating work centres only when asked", function()
  local calls = with_libraries()
  local handlers = subject.load()

  local listed = handlers.discover_printers({ api_key = "k" }, {})
  t.expect(listed.printers[1].id):eq("p1")
  t.expect(listed.printers[1].workCenterId == nil):eq(true)
  t.expect(listed.work_centers_created):eq(0)
  t.expect(calls.created[1]):eq(false)

  local created = handlers.discover_printers({ api_key = "k" }, { create = true })
  t.expect(created.printers[1].workCenterId):eq("wcr_new")
  t.expect(created.work_centers_created):eq(1)
end)

t.it("says when discovery is refused", function()
  with_libraries(nil, { refused = "rate_limited" })
  local listed = subject.load().discover_printers({ api_key = "k" }, {})
  t.expect(listed.stopped):eq("rate_limited")
end)

t.it("dumps the printers page exactly as Durst sent it", function()
  local calls = with_libraries()
  local dumped = subject.load().dump_printers({ api_key = "k" }, { after = "c2" })
  t.expect(dumped.status):eq(200)
  t.expect(dumped.body):eq('{"items":[]}')
  t.expect(calls.raw.path):eq("/api/v1/printers")
  t.expect(calls.raw.query.limit):eq(100)
  t.expect(calls.raw.query.after):eq("c2")
end)

t.it("reports why a printer dump stopped", function()
  with_libraries(nil, { refused = "rate_limited" })
  local dumped = subject.load().dump_printers({ api_key = "k" }, {})
  t.expect(dumped.stopped):eq("rate_limited")
  t.expect(dumped.body == nil):eq(true)
end)

local function dump(input, overrides)
  local calls = with_libraries(nil, overrides)
  local ok, result = pcall(subject.load().dump_endpoint, { api_key = "k" }, input)
  return calls, ok, result
end

t.it("reads one printer endpoint at its path", function()
  local calls, ok, result = dump({ endpoint = "status", printer = "PRAl-iLUw51-" })
  t.expect(ok):eq(true)
  t.expect(calls.raw.path):eq("/api/v1/printers/PRAl-iLUw51-/status")
  t.expect(result.body):eq('{"items":[]}')
  t.expect(result.rate["ratelimit-remaining"]):eq("4")
end)

t.it("reads the printer's own record at its path", function()
  local calls = dump({ endpoint = "printer", printer = "PR_BAMLdlrIf" })
  t.expect(calls.raw.path):eq("/api/v1/printers/PR_BAMLdlrIf")
end)

t.it("reads the printer list without a printer", function()
  local calls = dump({ endpoint = "printers" })
  t.expect(calls.raw.path):eq("/api/v1/printers")
end)

t.it("passes the time range, page size and cursor to ranged endpoints", function()
  local calls = dump({ endpoint = "kpis", printer = "PR1", from = "2026-12-01T00:00:00Z",
    to = "2026-12-02T00:00:00Z", after = "c2", limit = 20 })
  t.expect(calls.raw.query.from):eq("2026-12-01T00:00:00Z")
  t.expect(calls.raw.query.to):eq("2026-12-02T00:00:00Z")
  t.expect(calls.raw.query.after):eq("c2")
  t.expect(calls.raw.query.limit):eq(20)
end)

t.it("asks for 100 a page by default on paged endpoints", function()
  local calls = dump({ endpoint = "substrates", printer = "PR1" })
  t.expect(calls.raw.query.limit):eq(100)
end)

t.it("sends no paging to single-record endpoints", function()
  local calls = dump({ endpoint = "status", printer = "PR1" })
  t.expect(calls.raw.query.limit == nil):eq(true)
end)

t.it("passes rangeMode to jobs", function()
  local calls = dump({ endpoint = "jobs", printer = "PR1", from = "2026-12-01T00:00:00Z",
    to = "2026-12-02T00:00:00Z", rangeMode = "overlap" })
  t.expect(calls.raw.query.rangeMode):eq("overlap")
end)

t.it("passes isDeleted to substrates", function()
  local calls = dump({ endpoint = "substrates", printer = "PR1", isDeleted = true })
  t.expect(calls.raw.query.isDeleted):eq(true)
end)

t.it("refuses a ranged endpoint without a range, before any request", function()
  local calls, ok = dump({ endpoint = "events", printer = "PR1" })
  t.expect(ok):eq(false)
  t.expect(calls.raw == nil):eq(true)
end)

t.it("refuses a reversed range", function()
  local _, ok = dump({ endpoint = "events", printer = "PR1",
    from = "2026-12-02T00:00:00Z", to = "2026-12-01T00:00:00Z" })
  t.expect(ok):eq(false)
end)

t.it("refuses a printer endpoint without a printer", function()
  local calls, ok = dump({ endpoint = "status" })
  t.expect(ok):eq(false)
  t.expect(calls.raw == nil):eq(true)
end)

t.it("refuses a printer ID that would change the path", function()
  local calls, ok = dump({ endpoint = "status", printer = "PR1/../x" })
  t.expect(ok):eq(false)
  t.expect(calls.raw == nil):eq(true)
end)

t.it("refuses an unknown endpoint", function()
  local _, ok = dump({ endpoint = "everything", printer = "PR1" })
  t.expect(ok):eq(false)
end)

t.it("refuses a page size over 100", function()
  local _, ok = dump({ endpoint = "substrates", printer = "PR1", limit = 101 })
  t.expect(ok):eq(false)
end)

t.it("reports why an endpoint read stopped", function()
  local _, _, result = dump({ endpoint = "status", printer = "PR1" }, { refused = "rate_limited" })
  t.expect(result.stopped):eq("rate_limited")
end)
