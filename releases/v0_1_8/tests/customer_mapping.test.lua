local t = require("test")
local subject = require("cococo.subject")

-- A mapper with no customer_mapper bound, or with `hooks` as the table the
-- bound script returns.
local function mapper(hooks)
  t.mock.host("ctx.integration.getBindings"):using(function()
    return true, hooks and { customer_mapper = "script" } or {}
  end)
  if hooks then
    t.mock.host("ctx.script.load"):using(function() return hooks end)
  end
  return subject.load().new()
end

local printer = { id = "p1", systemNumber = "9001", systemName = "P5 350" }

t.it("includes only jobs that have ended", function()
  local m = mapper()
  t.expect(m.include_job({ endTime = "2026-01-01T10:45:00Z" }, printer)):eq(true)
  t.expect(m.include_job({}, printer)):eq(false)
  t.expect(m.include_job({ endTime = json.null() }, printer)):eq(false)
end)

t.it("reads the job number from the external id", function()
  local m = mapper()
  t.expect(m.job_number({ externalId = " 233821 " }, printer)):eq("233821")
  t.expect(m.job_number({ externalId = json.null() }, printer) == nil):eq(true)
  t.expect(m.job_number({ externalId = "  " }, printer) == nil):eq(true)
  t.expect(m.job_number({}, printer) == nil):eq(true)
end)

t.it("reads the run kind from the category", function()
  local m = mapper()
  t.expect(m.run_kind({ category = "Order" }, printer)):eq("PRODUCTION")
  t.expect(m.run_kind({ category = "ORDER" }, printer)):eq("PRODUCTION")
  t.expect(m.run_kind({ category = "Test" }, printer)):eq("TEST")
  t.expect(m.run_kind({ category = "Profiling" }, printer)):eq("CALIBRATION")
  t.expect(m.run_kind({ category = "Proofing" }, printer)):eq("PROOF")
  t.expect(m.run_kind({ category = "Setup" }, printer)):eq("SETUP")
  t.expect(m.run_kind({ category = "Undefined" }, printer)):eq("PRODUCTION")
  t.expect(m.run_kind({}, printer)):eq("PRODUCTION")
end)

t.it("selects the only operation", function()
  local m = mapper()
  t.expect(m.select_operation({}, { { id = "opr_1" } })):eq("opr_1")
  t.expect(m.select_operation({}, { { id = "opr_1" }, { id = "opr_2" } }) == nil):eq(true)
  t.expect(m.select_operation({}, {}) == nil):eq(true)
end)

t.it("defaults the capability and work centre name", function()
  local m = mapper()
  t.expect(m.capability_code({}, printer)):eq("PRINT_WIDE_FORMAT")
  t.expect(m.work_center_name(printer)):eq("P5 350")
  t.expect(m.work_center_name({ id = "p2", systemNumber = "9002", systemName = json.null() })):eq("9002")
  t.expect(m.work_center_name({ id = "p3" })):eq("p3")
end)

t.it("passes reports and statuses through by default", function()
  local m = mapper()
  local report = { name = "x" }
  local status = { status = "IDLE" }
  t.expect(m.map_report({}, printer, report)):eq(report)
  t.expect(m.map_status({}, printer, status)):eq(status)
end)

t.it("lets a hook replace a default", function()
  local m = mapper({
    job_number = function(job, p, default) return "J-" .. job.title end,
    select_operation = function() return false end,
    map_status = function() return false end,
  })
  t.expect(m.job_number({ title = "42", externalId = "1" }, printer)):eq("J-42")
  t.expect(m.select_operation({}, { { id = "opr_1" } }) == nil):eq(true)
  t.expect(m.map_status({}, printer, { status = "IDLE" })):eq(false)
end)

t.it("keeps the default when a hook returns nil", function()
  local m = mapper({ run_kind = function() return nil end })
  t.expect(m.run_kind({ category = "Test" }, printer)):eq("TEST")
end)

t.it("rejects a hook result of the wrong kind", function()
  t.expect(pcall(mapper({ run_kind = function() return "BOGUS" end }).run_kind, { }, printer)):eq(false)
  t.expect(pcall(mapper({ include_job = function() return "yes" end }).include_job, { }, printer)):eq(false)
  t.expect(pcall(mapper({ map_report = function() return 1 end }).map_report, { }, printer, {})):eq(false)
end)

t.it("rejects a bound script that does not return a table", function()
  t.mock.host("ctx.integration.getBindings"):using(function()
    return true, { customer_mapper = "script" }
  end)
  t.mock.host("ctx.script.load"):using(function() return "nope" end)
  t.expect(pcall(subject.load().new)):eq(false)
end)
