local t = require("test")
local subject = require("cococo.subject")

local function event(mode, overrides)
  local e = { timestamp = "2026-01-01T10:00:00Z", runningMode = mode }
  for key, value in pairs(overrides or {}) do e[key] = value end
  return e
end

local function build(mode, from_phase, overrides)
  return subject.load().build(event(mode, overrides), { work_center_id = "wcr_1", from_phase = from_phase })
end

t.it("maps printing in any case", function()
  for _, mode in ipairs({ "PRINTING", "Printing", "printing" }) do
    local input = build(mode)
    t.expect(input.status):eq("RUNNING")
    t.expect(input.toPhase):eq("RUNNING")
  end
end)

t.it("maps every known mode", function()
  local expected = {
    idle = { "IDLE", "IDLE" },
    setup = { "SETUP", "SETUP" },
    breakdown = { "ERROR", "STOPPED" },
    online = { "READY", "IDLE" },
    offline = { "DOWN", "UNKNOWN" },
    disconnected = { "DOWN", "UNKNOWN" },
    installation = { "MAINTENANCE", "MAINTENANCE" },
    missing_data = { "UNKNOWN", "UNKNOWN" },
  }
  for mode, pair in pairs(expected) do
    local input = build(mode)
    t.expect(input.status):eq(pair[1])
    t.expect(input.toPhase):eq(pair[2])
    t.expect(input.customStatus == nil):eq(true)
  end
end)

t.it("keeps an unknown mode as a custom status", function()
  local input = build("Weird")
  t.expect(input.status):eq("CUSTOM")
  t.expect(input.customStatus):eq("Weird")
  t.expect(input.toPhase):eq("UNKNOWN")
end)

t.it("fills in the event's context", function()
  local input = build("IDLE", "RUNNING", { runningSubMode = "Waiting", details = json.null() })
  t.expect(input.workCenterId):eq("wcr_1")
  t.expect(input.fromPhase):eq("RUNNING")
  t.expect(input.timestamp):eq("2026-01-01T10:00:00Z")
  t.expect(input.source):eq("DURST_ANALYTICS")
  t.expect(#input.metadata):eq(1)
  t.expect(input.metadata[1].key):eq("runningSubMode")
  t.expect(input.metadata[1].value):eq("Waiting")
end)

t.it("leaves out the previous phase on a first event", function()
  t.expect(build("IDLE").fromPhase == nil):eq(true)
end)

t.it("skips an event with no time", function()
  t.expect(build("IDLE", nil, { timestamp = json.null() }) == nil):eq(true)
end)
