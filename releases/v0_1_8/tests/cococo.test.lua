local t = require("test")
local subject = require("cococo.subject")

-- Answers every GraphQL call with `data`, and records the variables sent.
local function graphql_returns(data)
  local calls = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    table.insert(calls, variables)
    return true, { data = data }
  end)
  return calls
end

local function jobs(...)
  local edges = {}
  for _, id in ipairs({ ... }) do
    table.insert(edges, { node = { id = id } })
  end
  return { listJobs = { edges = edges } }
end

t.it("finds the one job with a number", function()
  local calls = graphql_returns(jobs("job_1"))

  t.expect(subject.load().find_job("233821")):eq("job_1")
  t.expect(calls[1].number):eq("233821")
end)

t.it("finds no job when the number is unknown or ambiguous", function()
  graphql_returns(jobs())
  t.expect(subject.load().find_job("1") == nil):eq(true)

  graphql_returns(jobs("job_1", "job_2"))
  t.expect(subject.load().find_job("1") == nil):eq(true)
end)

t.it("raises when a lookup fails", function()
  t.mock.host("ctx.graphql.query"):using(function()
    return true, { errors = { { message = "forbidden" } } }
  end)
  local cococo = subject.load()

  t.expect(pcall(cococo.find_job, "1")):eq(false)
  t.expect(pcall(cococo.job_operations, "job_1", "wcr_1")):eq(false)
end)

t.it("lists the job's operations on the work centre", function()
  local calls = graphql_returns({
    listOperations = { edges = { { node = { id = "opr_1" } }, { node = { id = "opr_2" } } } },
  })

  local operations = subject.load().job_operations("job_1", "wcr_1")
  t.expect(#operations):eq(2)
  t.expect(operations[2].id):eq("opr_2")
  t.expect(calls[1].job):eq("job_1")
  t.expect(calls[1].workCenter):eq("wcr_1")
end)

t.it("reports a written report", function()
  local calls = graphql_returns({
    createProductionReport = { productionReport = { id = "prr_1", isFinal = true }, errors = {} },
  })

  local written = subject.load().create_report({ name = "Synthetic" })
  t.expect(written.outcome):eq("written")
  t.expect(written.id):eq("prr_1")
  t.expect(calls[1].input.name):eq("Synthetic")
end)

t.it("reports a changed final report as a conflict", function()
  graphql_returns({
    createProductionReport = {
      productionReport = json.null(),
      errors = { { path = "source.revision", message = "already reported with different content" } },
    },
  })

  local written = subject.load().create_report({})
  t.expect(written.outcome):eq("conflict")
end)

t.it("reports any other refusal or failure as failed", function()
  graphql_returns({
    createProductionReport = {
      productionReport = json.null(),
      errors = { { path = "operationId", message = "operation not found" } },
    },
  })
  local refused = subject.load().create_report({})
  t.expect(refused.outcome):eq("failed")
  t.expect(refused.message):eq("operationId: operation not found")

  t.mock.host("ctx.graphql.query"):using(function() return false, "timeout" end)
  t.expect(subject.load().create_report({}).outcome):eq("failed")
end)

t.it("finds a work centre by external id", function()
  local calls = graphql_returns({ getWorkCenterBy = { id = "wcr_1", name = "P5 350" } })

  local found = subject.load().find_work_center("durst:1234")
  t.expect(found.id):eq("wcr_1")
  t.expect(found.name):eq("P5 350")
  t.expect(calls[1].externalId):eq("durst:1234")
end)

-- An integration's getWorkCenterBy sees only its own external identities;
-- one set by IaC or by hand (integrationId null) is found by listing.
local function scoped_lookup(pages)
  local calls = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    table.insert(calls, { document = document, variables = variables })
    if string.find(document, "getWorkCenterBy", 1, true) then
      return true, { data = { getWorkCenterBy = json.null() } }
    end
    local index = 1
    if variables.after ~= nil then index = tonumber(variables.after) end
    return true, { data = { listWorkCenters = pages[index] } }
  end)
  return calls
end

local function wc(id, external_id, integration_id)
  return { node = { id = id, name = "WC " .. id, externalId = json.null(),
    externalIdentities = { { externalId = external_id, integrationId = integration_id or json.null() } } } }
end

t.it("finds a work centre whose external id was set outside the integration", function()
  local calls = scoped_lookup({
    { edges = { wc("wcr_9", "other:1") }, pageInfo = { hasNextPage = true, endCursor = "2" } },
    { edges = { wc("wcr_1", "durst:1234") }, pageInfo = { hasNextPage = false, endCursor = json.null() } },
  })
  local found = subject.load().find_work_center("durst:1234")
  t.expect(found.id):eq("wcr_1")
  t.expect(found.name):eq("WC wcr_1")
  t.expect(#calls):eq(3)
end)

t.it("finds no work centre when no identity matches", function()
  scoped_lookup({ { edges = { wc("wcr_9", "durst:9999") }, pageInfo = { hasNextPage = false } } })
  t.expect(subject.load().find_work_center("durst:1234") == nil):eq(true)
end)

t.it("refuses to guess between two work centres with the same identity", function()
  scoped_lookup({ { edges = { wc("wcr_1", "durst:1234"), wc("wcr_2", "durst:1234", "igr_x") },
    pageInfo = { hasNextPage = false } } })
  t.expect(pcall(subject.load().find_work_center, "durst:1234")):eq(false)
end)

t.it("raises when work centre listing does not advance", function()
  scoped_lookup({ { edges = {}, pageInfo = { hasNextPage = true, endCursor = "1" } } })
  t.expect(pcall(subject.load().find_work_center, "durst:1234")):eq(false)
end)

t.it("raises when a work centre lookup fails", function()
  t.mock.host("ctx.graphql.query"):using(function()
    return true, { errors = { { message = "forbidden" } } }
  end)
  t.expect(pcall(subject.load().find_work_center, "durst:1234")):eq(false)
end)

t.it("creates a work centre", function()
  local calls = graphql_returns({ createWorkCenter = { workCenter = { id = "wcr_2" }, errors = {} } })

  local id = subject.load().create_work_center({ name = "P5 350", externalId = "durst:1234" })
  t.expect(id):eq("wcr_2")
  t.expect(calls[1].input.externalId):eq("durst:1234")
end)

t.it("raises when a work centre is refused", function()
  graphql_returns({
    createWorkCenter = { workCenter = json.null(), errors = { { path = "externalId", message = "in use" } } },
  })
  t.expect(pcall(subject.load().create_work_center, { name = "P5" })):eq(false)
end)

t.it("records a status event", function()
  local calls = graphql_returns({ recordWorkCenterStatusEvent = { event = { id = "wse_1" }, errors = {} } })

  local recorded = subject.load().record_status({ workCenterId = "wcr_1", status = "RUNNING" })
  t.expect(recorded.outcome):eq("written")
  t.expect(calls[1].input.status):eq("RUNNING")
end)

t.it("reports a refused status event", function()
  graphql_returns({
    recordWorkCenterStatusEvent = {
      event = json.null(),
      errors = { { path = "timestamp", message = "too far in the future" } },
    },
  })
  local recorded = subject.load().record_status({})
  t.expect(recorded.outcome):eq("failed")
  t.expect(recorded.message):eq("timestamp: too far in the future")
end)


t.it("reads a work centre's status events in a range, oldest first, over pages", function()
  local pages = {
    { listWorkCenterStatusEvents = { events = {} } },
  }
  -- 200 newest first, then the rest.
  local first = {}
  for i = 200, 1, -1 do
    table.insert(first, { id = "e" .. (i + 1), timestamp = string.format("2026-01-02T10:%02d:%02dZ", (i + 1) // 60, (i + 1) % 60), status = "IDLE", toPhase = "IDLE" })
  end
  local calls = {}
  t.mock.host("ctx.graphql.query"):using(function(_, variables)
    table.insert(calls, variables)
    if #calls == 1 then return true, { data = { listWorkCenterStatusEvents = { events = first } } } end
    -- The second page repeats the oldest of the first (the bound is inclusive).
    return true, { data = { listWorkCenterStatusEvents = { events = {
      { id = "e2", timestamp = "2026-01-02T10:00:02Z", status = "IDLE", toPhase = "IDLE" },
      { id = "e1", timestamp = "2026-01-02T10:00:01Z", status = "SETUP", toPhase = "SETUP" },
    } } } }
  end)

  local events = subject.load().status_events("wcr_1", "2026-01-02T00:00:00Z", "2026-01-02T23:59:59Z")

  t.expect(#events):eq(201)
  t.expect(events[1].id):eq("e1")
  t.expect(events[201].id):eq("e201")
  t.expect(calls[1].workCenter):eq("wcr_1")
  t.expect(calls[1].from):eq("2026-01-02T00:00:00Z")
  t.expect(calls[2].to):eq("2026-01-02T10:00:02Z")
end)

t.it("finds the status in force just before a moment", function()
  local calls = graphql_returns({ listWorkCenterStatusEvents = { events = {
    { id = "e3", timestamp = "2026-01-02T10:00:00Z", status = "RUNNING", toPhase = "RUNNING" },
    { id = "e2", timestamp = "2026-01-02T09:00:00Z", status = "IDLE", toPhase = "IDLE" },
  } } })

  local before = subject.load().status_before("wcr_1", "2026-01-02T10:00:00Z")

  t.expect(before.id):eq("e2")
  t.expect(calls[1].to):eq("2026-01-02T10:00:00Z")
end)

t.it("raises when status history cannot be read", function()
  t.mock.host("ctx.graphql.query"):using(function()
    return true, { errors = { { message = "forbidden" } } }
  end)
  t.expect(pcall(subject.load().status_events, "wcr_1", "2026-01-02T00:00:00Z", "2026-01-02T01:00:00Z")):eq(false)
end)
