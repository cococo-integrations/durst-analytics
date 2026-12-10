local t = require("test")
local subject = require("cococo.subject")

local INTEGRATION_ID = "com.wearecococo.durst-analytics"

local function plugin_fixture(mode)
  local fixture = { calls = 0, mutations = 0, discovery = {}, instanceReads = 0, outputs = {} }
  local function api(document, variables)
    fixture.calls = fixture.calls + 1
    if string.find(document, "query DurstInstances", 1, true) then
      fixture.discovery[#fixture.discovery + 1] = variables.after
      if mode == "broken-pagination" then
        return { listIntegrationInstances = { edges = {}, pageInfo = { hasNextPage = true, endCursor = "same" } } }
      end
      if mode == "missing" then
        return { listIntegrationInstances = { edges = {}, pageInfo = { hasNextPage = false } } }
      end
      if json.isnull(variables.after) then
        return { listIntegrationInstances = {
          edges = {{ node = { id = "igi_other", integrationId = "com.wearecococo.tharstern", status = "ACTIVE" } }},
          pageInfo = { hasNextPage = true, endCursor = "page2" },
        } }
      end
      local edges = {{ node = { id = "igi_found", name = "Durst Analytics",
        integrationId = INTEGRATION_ID, status = mode == "paused" and "PAUSED" or "ACTIVE" } }}
      if mode == "multiple" then
        edges[#edges + 1] = { node = { id = "igi_second", name = "Second", status = "PAUSED",
          integrationId = INTEGRATION_ID } }
      end
      return { listIntegrationInstances = { edges = edges, pageInfo = { hasNextPage = false } } }
    end
    if string.find(document, "query DurstInstance", 1, true) then
      fixture.instanceReads = fixture.instanceReads + 1
      if mode == "unknown" then return { getIntegrationInstance = json.null() } end
      return { getIntegrationInstance = { id = variables.id,
        integrationId = mode == "wrong" and "com.wearecococo.tharstern" or INTEGRATION_ID,
        status = mode == "paused" and "PAUSED" or "ACTIVE" } }
    end
    fixture.mutations = fixture.mutations + 1
    fixture.last = variables.input
    fixture.mutationDocument = document
    if mode == "raw" then
      return { runIntegrationAction = { errors = {}, result = {
        status = 200, body = '{"items":[{"id":"p1"}],  "cursors":{}}',
        rate = { ["ratelimit-remaining"] = "4" } } } }
    end
    if mode == "raw-401" then
      return { runIntegrationAction = { errors = {}, result = { status = 401, body = "denied",
        rate = { ["retry-after"] = "10" } } } }
    end
    if mode == "raw-stopped" then
      return { runIntegrationAction = { errors = {}, result = { stopped = "rate_limited" } } }
    end
    if mode == "rejected" then
      return { runIntegrationAction = { errors = {{ path = "input", message = "failed" }} } }
    end
    if mode == "stopped" then
      return { runIntegrationAction = { errors = {}, result = {
        counts = { rows = 3, written = 1, failed = 0 }, problems = {}, stopped = "rate_limited" } } }
    end
    if mode == "failures" then
      return { runIntegrationAction = { errors = {}, result = {
        counts = { rows = 3, written = 1, failed = 2 }, problems = {{ printer = "p1", outcome = "failed" }} } } }
    end
    return { runIntegrationAction = { errors = {}, result = {
      counts = { rows = 3, written = 3, failed = 0 }, problems = {} } } }
  end
  fixture.commands = subject.load()(api, function(text)
    local parsed, value = pcall(json.decode, text)
    if parsed then fixture.output = value end
    fixture.outputs[#fixture.outputs + 1] = text
  end)
  return fixture
end

local function fails(fixture, command, ...)
  return pcall(fixture.commands[command], ...) == false
end

-- Routing

t.it("routes discover-printers to discover_printers", function()
  local f = plugin_fixture()
  f.commands["discover-printers"]()
  t.expect(f.last.name):eq("discover_printers")
end)

t.it("sends an empty object when discover-printers has no flag", function()
  local f = plugin_fixture()
  f.commands["discover-printers"]()
  t.expect(json.encode(f.last.input)):eq("{}")
end)

t.it("asks discover-printers to create work centres with create", function()
  local f = plugin_fixture()
  f.commands["discover-printers"]("create")
  t.expect(f.last.input.create):eq(true)
end)

t.it("accepts --create for discover-printers", function()
  local f = plugin_fixture()
  f.commands["discover-printers"]("igi_test", "--create")
  t.expect(f.last.input.create):eq(true)
end)

t.it("rejects an unknown discover-printers flag without calling the platform", function()
  local f = plugin_fixture()
  pcall(f.commands["discover-printers"], "yes")
  t.expect(f.calls):eq(0)
end)

t.it("routes preview-jobs to preview_jobs", function()
  local f = plugin_fixture()
  f.commands["preview-jobs"]("2026-12-01", "2026-12-02")
  t.expect(f.last.name):eq("preview_jobs")
end)

t.it("routes sync-jobs to sync_jobs", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("2026-12-01", "2026-12-02")
  t.expect(f.last.name):eq("sync_jobs")
end)

t.it("passes the date range to sync_jobs", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("2026-12-01", "2026-12-02")
  t.expect(f.last.input.from_date .. "/" .. f.last.input.to_date):eq("2026-12-01/2026-12-02")
end)

t.it("passes a sync-jobs cursor with its printer", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("2026-12-01", "2026-12-01", "9001", "after=j2")
  t.expect(f.last.input.after):eq("j2")
  t.expect(pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01", "9001", "later")):eq(false)
end)

t.it("routes sync-status to sync_status with its printer", function()
  local f = plugin_fixture()
  f.commands["sync-status"]("2026-12-01", "2026-12-02", "9001")
  t.expect(f.last.name):eq("sync_status")
  t.expect(f.last.input.from_date .. "/" .. f.last.input.to_date):eq("2026-12-01/2026-12-02")
  t.expect(f.last.input.printer):eq("9001")
  t.expect(f.last.input.after == nil):eq(true)
end)

t.it("passes a sync-status cursor", function()
  local f = plugin_fixture()
  f.commands["sync-status"]("igi_explicit", "2026-12-01", "2026-12-01", "9001", "after=c2")
  t.expect(f.last.input.after):eq("c2")
end)

t.it("requires a printer for sync-status and rejects other options", function()
  local f = plugin_fixture()
  t.expect(pcall(f.commands["sync-status"], "2026-12-01", "2026-12-01")):eq(false)
  t.expect(pcall(f.commands["sync-status"], "2026-12-01", "2026-12-01", "9001", "before=x")):eq(false)
  t.expect(f.calls):eq(0)
end)

t.it("passes a trimmed printer to preview_jobs", function()
  local f = plugin_fixture()
  f.commands["preview-jobs"]("2026-12-01", "2026-12-01", " 9001 ")
  t.expect(f.last.input.printer):eq("9001")
end)

t.it("omits the printer when none is given", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("2026-12-01", "2026-12-01")
  t.expect(f.last.input.printer):eq(nil)
end)

t.it("passes generic action JSON", function()
  local f = plugin_fixture()
  f.commands.run("preview_jobs", '{"from_date":"2026-12-01","to_date":"2026-12-01"}')
  t.expect(f.last.input.from_date):eq("2026-12-01")
end)

t.it("passes an empty object to a generic action without input", function()
  local f = plugin_fixture()
  f.commands.run("discover_printers")
  t.expect(json.encode(f.last.input)):eq("{}")
end)

t.it("uses the action mutation", function()
  local f = plugin_fixture()
  f.commands["discover-printers"]()
  t.expect(string.find(f.mutationDocument, "mutation DurstAction", 1, true) ~= nil):eq(true)
end)

-- Instance selection

t.it("targets the discovered instance without an ID", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("2026-12-01", "2026-12-01")
  t.expect(f.last.instanceId):eq("igi_found")
end)

t.it("targets an explicit instance", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("igi_explicit", "2026-12-01", "2026-12-01")
  t.expect(f.last.instanceId):eq("igi_explicit")
end)

t.it("skips discovery for an explicit instance", function()
  local f = plugin_fixture()
  f.commands["preview-jobs"]("igi_explicit", "2026-12-01", "2026-12-01")
  t.expect(#f.discovery):eq(0)
end)

t.it("follows discovery to the next page", function()
  local f = plugin_fixture()
  f.commands.status()
  t.expect(f.discovery[2]):eq("page2")
end)

t.it("lists only Durst Analytics instances", function()
  local f = plugin_fixture()
  f.commands.instances()
  t.expect(#f.output):eq(1)
end)

t.it("shows the discovered instance in status", function()
  local f = plugin_fixture()
  f.commands.status()
  t.expect(f.output.id):eq("igi_found")
end)

t.it("allows status of a paused instance", function()
  local f = plugin_fixture("paused")
  t.expect(pcall(f.commands.status)):eq(true)
end)

t.it("explains when no instance is found", function()
  local f = plugin_fixture("missing")
  local _, message = pcall(f.commands["discover-printers"])
  t.expect(string.find(tostring(message), "No Durst Analytics instance", 1, true) ~= nil):eq(true)
end)

t.it("names every candidate when several instances match", function()
  local f = plugin_fixture("multiple")
  local _, message = pcall(f.commands["discover-printers"])
  t.expect(string.find(tostring(message), "igi_second", 1, true) ~= nil):eq(true)
end)

t.it("makes no mutation when several instances match", function()
  local f = plugin_fixture("multiple")
  pcall(f.commands["discover-printers"])
  t.expect(f.mutations):eq(0)
end)

t.it("stops when discovery pagination repeats", function()
  local f = plugin_fixture("broken-pagination")
  t.expect(fails(f, "status")):eq(true)
end)

t.it("refuses an instance of another integration", function()
  local f = plugin_fixture("wrong")
  pcall(f.commands["sync-jobs"], "igi_test", "2026-12-01", "2026-12-01")
  t.expect(f.mutations):eq(0)
end)

t.it("refuses an unknown instance", function()
  local f = plugin_fixture("unknown")
  t.expect(fails(f, "status", "igi_gone")):eq(true)
end)

t.it("refuses to run on a paused instance", function()
  local f = plugin_fixture("paused")
  pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01")
  t.expect(f.mutations):eq(0)
end)

-- Argument validation: nothing reaches the platform

t.it("requires a date range", function()
  local f = plugin_fixture()
  pcall(f.commands["sync-jobs"])
  t.expect(f.calls):eq(0)
end)

t.it("requires TO_DATE", function()
  local f = plugin_fixture()
  pcall(f.commands["sync-jobs"], "2026-12-01")
  t.expect(f.calls):eq(0)
end)

t.it("rejects a timestamp where a day is expected", function()
  local f = plugin_fixture()
  pcall(f.commands["preview-jobs"], "2026-12-01T00:00:00Z", "2026-12-02")
  t.expect(f.calls):eq(0)
end)

t.it("rejects an impossible date", function()
  local f = plugin_fixture()
  pcall(f.commands["preview-jobs"], "2026-02-29", "2026-03-01")
  t.expect(f.calls):eq(0)
end)

t.it("accepts 29 February in a leap year", function()
  local f = plugin_fixture()
  f.commands["preview-jobs"]("2028-02-29", "2028-03-01")
  t.expect(f.last.input.from_date):eq("2028-02-29")
end)

t.it("rejects a reversed range", function()
  local f = plugin_fixture()
  pcall(f.commands["sync-jobs"], "2026-12-02", "2026-12-01")
  t.expect(f.calls):eq(0)
end)

t.it("rejects a blank printer", function()
  local f = plugin_fixture()
  pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01", " ")
  t.expect(f.calls):eq(0)
end)

t.it("rejects array input for generic actions", function()
  local f = plugin_fixture()
  pcall(f.commands.run, "sync_jobs", "[]")
  t.expect(f.calls):eq(0)
end)

t.it("requires an action name for run", function()
  local f = plugin_fixture()
  t.expect(fails(f, "run")):eq(true)
end)

-- Results

t.it("prints the action result as JSON", function()
  local f = plugin_fixture()
  f.commands["sync-jobs"]("2026-12-01", "2026-12-01")
  t.expect(f.output.counts.written):eq(3)
end)

t.it("reports failure when the platform rejects the action", function()
  local f = plugin_fixture("rejected")
  t.expect(fails(f, "sync-jobs", "2026-12-01", "2026-12-01")):eq(true)
end)

t.it("runs a rejected action only once", function()
  local f = plugin_fixture("rejected")
  pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01")
  t.expect(f.mutations):eq(1)
end)

t.it("reports failure when a run stopped early", function()
  local f = plugin_fixture("stopped")
  local _, message = pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01")
  t.expect(string.find(tostring(message), "rate_limited", 1, true) ~= nil):eq(true)
end)

t.it("prints the result before reporting a stopped run", function()
  local f = plugin_fixture("stopped")
  pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01")
  t.expect(f.output.stopped):eq("rate_limited")
end)

t.it("reports failure when jobs failed", function()
  local f = plugin_fixture("failures")
  t.expect(fails(f, "sync-jobs", "2026-12-01", "2026-12-01")):eq(true)
end)

t.it("prints the problems before reporting failed jobs", function()
  local f = plugin_fixture("failures")
  pcall(f.commands["sync-jobs"], "2026-12-01", "2026-12-01")
  t.expect(f.output.problems[1].printer):eq("p1")
end)

t.it("routes dump-printers to dump_printers with an empty input", function()
  local f = plugin_fixture("raw")
  f.commands["dump-printers"]()
  t.expect(f.last.name .. json.encode(f.last.input)):eq("dump_printers{}")
end)

t.it("targets an explicit instance for dump-printers", function()
  local f = plugin_fixture("raw")
  f.commands["dump-printers"]("igi_explicit")
  t.expect(f.last.instanceId):eq("igi_explicit")
end)

t.it("passes a dump-printers cursor through", function()
  local f = plugin_fixture("raw")
  f.commands["dump-printers"]("c2")
  t.expect(f.last.input.after):eq("c2")
end)

t.it("prints the Durst body as sent, without re-encoding", function()
  local f = plugin_fixture("raw")
  f.commands["dump-printers"]()
  t.expect(f.outputs[1]):eq('{"items":[{"id":"p1"}],  "cursors":{}}')
end)

t.it("fails after printing a non-2xx Durst body", function()
  local f = plugin_fixture("raw-401")
  local ok = pcall(f.commands["dump-printers"])
  t.expect(ok):eq(false)
  t.expect(f.outputs[1]):eq("denied")
end)

t.it("fails when a dump was stopped before Durst answered", function()
  local f = plugin_fixture("raw-stopped")
  local _, message = pcall(f.commands["dump-printers"])
  t.expect(string.find(tostring(message), "rate_limited", 1, true) ~= nil):eq(true)
end)

t.it("routes dump-endpoint to dump_endpoint with the endpoint and printer", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("status", "PRAl-iLUw51-")
  t.expect(f.last.name):eq("dump_endpoint")
  t.expect(f.last.input.endpoint .. " " .. f.last.input.printer):eq("status PRAl-iLUw51-")
end)

t.it("passes dump options as typed input", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("kpis", "PR1", "from=2026-12-01T00:00:00Z", "to=2026-12-02T00:00:00Z", "limit=20", "after=c2")
  t.expect(f.last.input.from):eq("2026-12-01T00:00:00Z")
  t.expect(f.last.input.to):eq("2026-12-02T00:00:00Z")
  t.expect(f.last.input.limit):eq(20)
  t.expect(f.last.input.after):eq("c2")
end)

t.it("passes isDeleted as a boolean", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("substrates", "PR1", "isDeleted=true")
  t.expect(f.last.input.isDeleted):eq(true)
end)

t.it("dumps the printer list without a printer", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("printers")
  t.expect(f.last.input.printer):eq(nil)
end)

t.it("takes an explicit instance before the dump endpoint", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("igi_explicit", "status", "PR1")
  t.expect(f.last.instanceId):eq("igi_explicit")
end)

t.it("prints the dumped body as sent", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("status", "PR1")
  t.expect(f.outputs[1]):eq('{"items":[{"id":"p1"}],  "cursors":{}}')
end)

t.it("fails after printing a non-2xx dump", function()
  local f = plugin_fixture("raw-401")
  t.expect(pcall(f.commands["dump-endpoint"], "status", "PR1")):eq(false)
  t.expect(f.outputs[1]):eq("denied")
end)

t.it("rejects an unknown dump option without calling the platform", function()
  local f = plugin_fixture("raw")
  pcall(f.commands["dump-endpoint"], "status", "PR1", "colour=red")
  t.expect(f.calls):eq(0)
end)

t.it("rejects a non-numeric dump limit without calling the platform", function()
  local f = plugin_fixture("raw")
  pcall(f.commands["dump-endpoint"], "events", "PR1", "limit=lots")
  t.expect(f.calls):eq(0)
end)

t.it("requires a dump endpoint", function()
  local f = plugin_fixture("raw")
  pcall(f.commands["dump-endpoint"])
  t.expect(f.calls):eq(0)
end)

t.it("prints a status and rate header line before the body with --meta", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("status", "PR1", "--meta")
  local meta = json.decode(f.outputs[1])
  t.expect(meta.status):eq(200)
  t.expect(meta.rate["ratelimit-remaining"]):eq("4")
  t.expect(f.outputs[2]):eq('{"items":[{"id":"p1"}],  "cursors":{}}')
end)

t.it("does not send --meta to the action", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("--meta", "status", "PR1")
  t.expect(f.last.input.endpoint):eq("status")
  t.expect(f.last.input.meta == nil):eq(true)
end)

t.it("prints only the body without --meta", function()
  local f = plugin_fixture("raw")
  f.commands["dump-endpoint"]("status", "PR1")
  t.expect(#f.outputs):eq(1)
end)

t.it("prints the header line before failing on a non-2xx with --meta", function()
  local f = plugin_fixture("raw-401")
  pcall(f.commands["dump-endpoint"], "status", "PR1", "--meta")
  t.expect(json.decode(f.outputs[1]).status):eq(401)
  t.expect(f.outputs[2]):eq("denied")
end)
