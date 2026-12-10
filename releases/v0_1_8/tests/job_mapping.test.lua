local t = require("test")
local subject = require("cococo.subject")

local printer = {
  id = "p1",
  systemNumber = "9001",
  inkConfiguration = { { id = 1, name = "Cyan" }, { id = 2, name = "Magenta" } },
}

local function order_job(overrides)
  local job = {
    jobId = 123456,
    printJobId = 789,
    uuid = "a6367ea7-ccd6-4e5e-8686-b52924e9d6dc",
    title = "Synthetic banner",
    state = "Done",
    category = "Order",
    externalId = "233821",
    modified = "2026-05-05T10:46:00Z",
    startTime = "2026-05-05T10:22:00Z",
    endTime = "2026-05-05T10:45:00Z",
    expectedCopies = 10,
    completedCopies = 10,
    area = 12,
    width = 1500,
    length = 8000,
    printDuration = 1380,
    substrate = "Synthetic PVC",
    substrateType = "PVC Banner",
    -- Durst's substrateSqm is the roll's nominal area, never the job's.
    substrateSqm = 32000,
    substrateWidth = 1600,
    substrateLength = 1.0E+7,
    substrateThickness = 0.4,
    horizontalResolution = 600,
    verticalResolution = 900,
    printMode = "Production",
    printPasses = 4,
    printDirection = "Bidirectional",
    colorPolicy = "-",
    saveInkMethod = "Eco",
    speedMode = json.null(),
    speed = 85.5,
    errorNr = "",
    inkConsumption = { { inkConfigurationId = 1, consumption = 0.12 }, { inkConfigurationId = 2, consumption = 0 } },
  }
  for key, value in pairs(overrides or {}) do job[key] = value end
  return job
end

local function context(overrides)
  local c = { run_kind = "PRODUCTION", capability_code = "PRINT_WIDE_FORMAT", work_center_id = "wcr_1" }
  for key, value in pairs(overrides or {}) do c[key] = value end
  return c
end

local function find(list, field, value)
  for _, entry in ipairs(list or {}) do
    if entry[field] == value then return entry end
  end
  return nil
end

t.it("maps a completed order job", function()
  local report = subject.load().build(order_job(), printer, context({ job_id = "job_1", operation_id = "opr_1" }))

  t.expect(report.name):eq("Synthetic banner")
  t.expect(report.source.series):eq("durst:a6367ea7-ccd6-4e5e-8686-b52924e9d6dc")
  t.expect(report.source.revision):eq("2026-05-05T10:46:00Z")
  t.expect(report.runKind):eq("PRODUCTION")
  t.expect(report.capabilityCode):eq("PRINT_WIDE_FORMAT")
  t.expect(report.jobId):eq("job_1")
  t.expect(report.operationId):eq("opr_1")
  t.expect(report.workCenterId):eq("wcr_1")
  t.expect(report.startedAt):eq("2026-05-05T10:22:00Z")
  t.expect(report.endedAt):eq("2026-05-05T10:45:00Z")
  t.expect(report.goodCount):eq(10)
  t.expect(report.countUnit):eq("CUSTOM")
  t.expect(report.customCountUnit):eq("copies")
  t.expect(report.totalPlanned):eq(10)
  t.expect(report.actualPrintingDurationSeconds):eq(1380)
  t.expect(report.areaPrinted.value):eq(12)
  t.expect(report.areaPrinted.unit):eq("M2")
  t.expect(report.substrateName):eq("Synthetic PVC")
  t.expect(report.substrateType):eq("PVC Banner")
  t.expect(report.substrateWidth.value):eq(1600)
  t.expect(report.substrateWidth.unit):eq("MM")
  t.expect(report.substrateThickness.value):eq(0.4)
  t.expect(report.errorCode == nil):eq(true)

  local substrate = find(report.consumption, "stockableType", "SUBSTRATE")
  -- 12 m² printed 1500 mm wide uses 12 × 1600/1500 m² of a 1600 mm roll.
  t.expect(substrate.quantity):eq(12.8)
  t.expect(substrate.unit):eq("SQUARE_METERS")
  local cyan = find(report.consumption, "label", "Cyan")
  t.expect(cyan.stockableType):eq("INK")
  t.expect(cyan.quantity):eq(0.12)
  t.expect(cyan.unit):eq("LITERS")
  t.expect(cyan.stockableExternalId):eq("1")
  t.expect(find(report.consumption, "label", "Magenta") == nil):eq(true)

  t.expect(find(report.operationData, "key", "/dpi/horizontal").value):eq(600)
  t.expect(find(report.operationData, "key", "/dpi/vertical").value):eq(900)
  t.expect(find(report.operationData, "key", "/mode").value):eq("Production")
  t.expect(find(report.operationData, "key", "/passes").value):eq(4)
  t.expect(find(report.operationData, "key", "/direction").value):eq("Bidirectional")
  t.expect(find(report.operationData, "key", "/saveInkMethod").value):eq("Eco")
  t.expect(find(report.operationData, "key", "/custom/durst/printMode") == nil):eq(true)
  t.expect(find(report.operationData, "key", "/custom/durst/printPasses") == nil):eq(true)
  t.expect(report.widthPrinted.value):eq(1500)
  t.expect(report.widthPrinted.unit):eq("MM")
  t.expect(report.lengthPrinted.value):eq(8000)
  t.expect(report.lengthPrinted.unit):eq("MM")
  t.expect(find(report.operationData, "key", "/custom/durst/state").value):eq("Done")

  t.expect(find(report.groupingKeys, "key", "jobId").value):eq("123456")
  t.expect(find(report.groupingKeys, "key", "printJobId").value):eq("789")
  t.expect(find(report.groupingKeys, "key", "externalId").value):eq("233821")
  t.expect(find(report.groupingKeys, "key", "systemNumber").value):eq("9001")

  t.expect(report.metadata.durst.printerId):eq("p1")
  t.expect(report.metadata.durst.uuid):eq("a6367ea7-ccd6-4e5e-8686-b52924e9d6dc")
  t.expect(report.isFinal):eq(true)
end)

t.it("names an unknown ink channel by id", function()
  local job = order_job({ inkConsumption = { { inkConfigurationId = 7, consumption = 0.2 } } })
  local report = subject.load().build(job, printer, context())
  t.expect(find(report.consumption, "label", "ink 7").quantity):eq(0.2)
end)

t.it("treats null fields as absent", function()
  local job = order_job({ substrate = json.null(), externalId = json.null(), errorNr = json.null(), area = json.null() })
  local report = subject.load().build(job, printer, context())

  t.expect(report.substrateName == nil):eq(true)
  t.expect(report.areaPrinted == nil):eq(true)
  t.expect(report.errorCode == nil):eq(true)
  t.expect(find(report.groupingKeys, "key", "externalId") == nil):eq(true)
  t.expect(find(report.consumption, "stockableType", "SUBSTRATE") == nil):eq(true)
end)

t.it("labels substrate consumption by name, or generically", function()
  local mapping = subject.load()
  local named = mapping.build(order_job(), printer, context())
  t.expect(find(named.consumption, "stockableType", "SUBSTRATE").label):eq("Synthetic PVC")
  local unnamed = mapping.build(order_job({ substrate = json.null() }), printer, context())
  t.expect(find(unnamed.consumption, "stockableType", "SUBSTRATE").label):eq("substrate")
end)

t.it("reports no substrate used, and no printed size, for a job that printed nothing", function()
  -- Durst's failed jobs carry the planned image size with an area of 0 and
  -- no ink: what they used is unknown, not the planned size.
  local job = order_job({ state = "Error", area = 0, completedCopies = 0, inkConsumption = json.null(),
    width = 3198.88, length = 21245, substrateSqm = 0 })
  local report = subject.load().build(job, printer, context())
  t.expect(report.consumption == nil):eq(true)
  t.expect(report.widthPrinted == nil):eq(true)
  t.expect(report.lengthPrinted == nil):eq(true)
  t.expect(report.areaPrinted.value):eq(0)
end)

t.it("never reports the roll's nominal area as substrate used", function()
  local job = order_job({ width = json.null() })
  local report = subject.load().build(job, printer, context())
  t.expect(find(report.consumption, "stockableType", "SUBSTRATE") == nil):eq(true)
end)

t.it("reports the roll length unless Durst's unknown-length placeholder", function()
  local mapping = subject.load()
  t.expect(mapping.build(order_job(), printer, context()).substrateLength == nil):eq(true)
  local report = mapping.build(order_job({ substrateLength = 50000 }), printer, context())
  t.expect(report.substrateLength.value):eq(50000)
  t.expect(report.substrateLength.unit):eq("MM")
end)

t.it("leaves out Durst's '-' for no colour policy or ink-save method", function()
  local report = subject.load().build(order_job({ saveInkMethod = "-", colorPolicy = "ICC" }), printer, context())
  t.expect(find(report.operationData, "key", "/saveInkMethod") == nil):eq(true)
  t.expect(find(report.operationData, "key", "/colorPolicy").value):eq("ICC")
  t.expect(find(report.operationData, "key", "/speedMode") == nil):eq(true)
end)

t.it("sends passes as a whole number", function()
  local mapping = subject.load()
  t.expect(find(mapping.build(order_job({ printPasses = 3.0 }), printer, context()).operationData,
    "key", "/passes").value):eq(3)
  t.expect(pcall(mapping.build, order_job({ printPasses = 2.5 }), printer, context())):eq(false)
end)

t.it("is a draft until an order job is bound", function()
  local mapping = subject.load()
  t.expect(mapping.build(order_job(), printer, context()).isFinal):eq(false)
  t.expect(mapping.build(order_job(), printer, context({ job_id = "job_1" })).isFinal):eq(true)
end)

t.it("finalises non-production runs unbound", function()
  local report = subject.load().build(order_job({ category = "Test" }), printer, context({ run_kind = "TEST" }))
  t.expect(report.runKind):eq("TEST")
  t.expect(report.isFinal):eq(true)
end)

t.it("is a draft when it measures nothing", function()
  local job = order_job({
    completedCopies = json.null(), printDuration = json.null(),
    area = json.null(), inkConsumption = {},
  })
  t.expect(subject.load().build(job, printer, context({ job_id = "job_1" })).isFinal):eq(false)
end)

t.it("keeps the state and error of stopped jobs", function()
  local report = subject.load().build(order_job({ state = "Stopped", errorNr = "E42" }), printer, context())
  t.expect(find(report.operationData, "key", "/custom/durst/state").value):eq("Stopped")
  t.expect(report.errorCode):eq("E42")
  t.expect(report.wasteCount == nil):eq(true)
end)

t.it("marks a job Durst ended in error with an error severity", function()
  local mapping = subject.load()
  local failed = mapping.build(order_job({ state = "Error", completedCopies = 0, area = 0 }), printer, context())
  t.expect(failed.errorSeverity):eq("ERROR")
  t.expect(failed.goodCount):eq(0)
  t.expect(failed.totalPlanned):eq(10)
  t.expect(mapping.build(order_job({ state = "error" }), printer, context()).errorSeverity):eq("ERROR")
end)

t.it("gives stopped and done jobs no error severity, even with an error number", function()
  local mapping = subject.load()
  t.expect(mapping.build(order_job({ state = "Stopped", errorNr = "7000" }), printer, context()).errorSeverity == nil):eq(true)
  t.expect(mapping.build(order_job({ state = "Done", errorNr = "2035" }), printer, context()).errorSeverity == nil):eq(true)
  t.expect(mapping.build(order_job(), printer, context()).errorSeverity == nil):eq(true)
end)

t.it("rejects negative amounts and missing identity", function()
  local mapping = subject.load()
  t.expect(pcall(mapping.build, order_job({ area = -1 }), printer, context())):eq(false)
  t.expect(pcall(mapping.build, order_job({ area = "lots" }), printer, context())):eq(false)
  t.expect(pcall(mapping.build, order_job({ uuid = json.null() }), printer, context())):eq(false)
  t.expect(pcall(mapping.build, order_job({ modified = json.null() }), printer, context())):eq(false)
end)
