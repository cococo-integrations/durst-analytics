local t = require("test")
local subject = require("cococo.subject")

-- An in-memory store keyed by schema and name.
local function store()
  local records = {}
  t.mock.host("ctx.store.get"):using(function(name, schema)
    local data = records[schema .. "/" .. name]
    if data == nil then return true, nil end
    return true, { name = name, schemaName = schema, data = data }
  end)
  t.mock.host("ctx.store.put"):using(function(name, data, schema)
    records[schema .. "/" .. name] = data
    return true, { name = name, schemaName = schema, data = data }
  end)
  return records
end

t.it("starts a printer with no position", function()
  store()
  local record = subject.load().printer("p1")
  t.expect(record.jobs_watermark == nil):eq(true)
end)

t.it("keeps a printer's position", function()
  local records = store()
  local state = subject.load()

  state.save_printer("p1", { jobs_watermark = "2026-01-01T10:00:00Z", last_phase = "IDLE" })

  t.expect(records["printer_state/p1"].jobs_watermark):eq("2026-01-01T10:00:00Z")
  t.expect(state.printer("p1").last_phase):eq("IDLE")
end)

t.it("keeps where the next run starts", function()
  local records = store()
  local state = subject.load()

  t.expect(state.next_index()):eq(0)
  state.save_next_index(2)
  t.expect(state.next_index()):eq(2)
  t.expect(records["run_state/fleet"].next_index):eq(2)
end)

t.it("raises when the store fails", function()
  t.mock.host("ctx.store.get"):using(function() return false, "down" end)
  t.mock.host("ctx.store.put"):using(function() return false, "down" end)
  local state = subject.load()

  t.expect(pcall(state.printer, "p1")):eq(false)
  t.expect(pcall(state.save_printer, "p1", {})):eq(false)
end)
