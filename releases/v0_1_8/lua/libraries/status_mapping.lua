-- Builds a recordWorkCenterStatusEvent input from one Durst printer event.
--
-- Durst's runningMode is matched without regard to case. The modes come from
-- Durst's documentation and from what printers were seen to send.

local M = {}

-- mode → { status, phase }
local MODES = {
  printing = { "RUNNING", "RUNNING" },
  idle = { "IDLE", "IDLE" },
  setup = { "SETUP", "SETUP" },
  breakdown = { "ERROR", "STOPPED" },
  online = { "READY", "IDLE" },
  offline = { "DOWN", "UNKNOWN" },
  disconnected = { "DOWN", "UNKNOWN" },
  installation = { "MAINTENANCE", "MAINTENANCE" },
  missing_data = { "UNKNOWN", "UNKNOWN" },
}

local function text(value)
  if value == nil or json.isnull(value) then return nil end
  local trimmed = string.trim(tostring(value))
  if trimmed == "" then return nil end
  return trimmed
end

-- context: work_center_id, and from_phase (the last phase sent, if any).
-- Returns nil for an event with no time.
function M.build(event, context)
  local timestamp = text(event.timestamp)
  if timestamp == nil then return nil end

  local mode = text(event.runningMode) or "unknown"
  local known = MODES[string.lower(mode)]

  local input = {
    workCenterId = context.work_center_id,
    fromPhase = context.from_phase,
    toPhase = known and known[2] or "UNKNOWN",
    status = known and known[1] or "CUSTOM",
    customStatus = (not known) and mode or nil,
    source = "DURST_ANALYTICS",
    timestamp = timestamp,
  }

  local metadata = {}
  for _, key in ipairs({ "runningSubMode", "details" }) do
    local value = text(event[key])
    if value ~= nil then table.insert(metadata, { key = key, value = value }) end
  end
  if #metadata > 0 then input.metadata = metadata end

  return input
end

return M
