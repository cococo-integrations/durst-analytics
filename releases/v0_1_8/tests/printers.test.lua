local t = require("test")
local subject = require("cococo.subject")

local printer = { id = "p1", systemNumber = "9001", systemName = "P5 350", systemType = "P5", timeZone = "Europe/Vienna" }

local mapper = {
  work_center_name = function(p) return p.systemName end,
}

-- A fake cococo library holding work centres by external id.
local function cococo_with(existing)
  local seen = { created = {} }
  local fake = {
    find_work_center = function(external_id)
      seen.looked_up = external_id
      local id = existing[external_id]
      if id then return { id = id, name = "existing" } end
      return nil
    end,
    create_work_center = function(input)
      table.insert(seen.created, input)
      return "wcr_new"
    end,
  }
  t.mock.host("ctx.script.load"):using(function(name)
    t.expect(name):eq("cococo")
    return fake
  end)
  return seen
end

t.it("links by external id", function()
  local seen = cococo_with({ ["durst:9001"] = "wcr_1" })

  local id, created = subject.load().work_center(printer, mapper, true)
  t.expect(id):eq("wcr_1")
  t.expect(created):eq(false)
  t.expect(seen.looked_up):eq("durst:9001")
  t.expect(#seen.created):eq(0)
end)

t.it("creates a missing work centre when asked", function()
  local seen = cococo_with({})

  local id, created = subject.load().work_center(printer, mapper, true)
  t.expect(id):eq("wcr_new")
  t.expect(created):eq(true)
  t.expect(seen.created[1].name):eq("P5 350")
  t.expect(seen.created[1].externalId):eq("durst:9001")
  t.expect(seen.created[1].resourceType):eq("MACHINE")
end)

t.it("leaves a missing work centre alone", function()
  local seen = cococo_with({})

  local id, created = subject.load().work_center(printer, mapper, false)
  t.expect(id == nil):eq(true)
  t.expect(created):eq(false)
  t.expect(#seen.created):eq(0)
end)

t.it("falls back to the printer id", function()
  local printers = subject.load()
  t.expect(printers.external_id({ id = "p1", systemNumber = json.null() })):eq("durst:p1")
  t.expect(printers.external_id({ id = "p1", systemNumber = " " })):eq("durst:p1")
  t.expect(printers.external_id(printer)):eq("durst:9001")
end)

t.it("refuses a printer with neither system number nor id", function()
  local printers = subject.load()
  t.expect(pcall(printers.external_id, { id = json.null(), systemNumber = " " })):eq(false)
end)

t.it("describes a printer", function()
  local described = subject.load().describe(printer, "wcr_1")
  t.expect(described.id):eq("p1")
  t.expect(described.systemNumber):eq("9001")
  t.expect(described.systemName):eq("P5 350")
  t.expect(described.systemType):eq("P5")
  t.expect(described.timeZone):eq("Europe/Vienna")
  t.expect(described.workCenterId):eq("wcr_1")
  t.expect(described.workCenterExternalId):eq("durst:9001")
end)
