-- Paged reads from the Durst Analytics API through the bound `durst` device.
--
-- Durst allows one request at a time per key, 5 a second and 60 a minute.
-- Requests here are sequential, and a run makes at most requests_per_minute
-- of them (instance configuration, default 30): the timer fires once a
-- minute, so that is the integration's rate. The runtime cannot sleep, so a
-- run that needs more stops and the next run carries on. HTTP 429, or Durst
-- saying none remain in its window, also stops a run, without raising.
--
-- The API key is shared with the customer's own use of the API: whatever
-- requests_per_minute takes out of Durst's 60 a minute, they cannot use.

local M = {}

local DEFAULT_REQUESTS_PER_MINUTE = 30
local PAGE_LIMIT = 100
local REQUEST_TIMEOUT_MS = 25000

local function is_nonblank(value)
  return type(value) == "string" and value ~= ""
end

local Client = {}
Client.__index = Client

-- Returns the HTTP response, or nil and a reason ("rate_limited",
-- "request_budget") when the run should stop. Raises on a transport failure.
function Client:fetch(path, query)
  if self.exhausted then return nil, "rate_limited" end
  if self.requests >= self.max_requests then return nil, "request_budget" end
  self.requests = self.requests + 1

  local ok, response = ctx.device.http("durst", {
    method = "GET",
    path = path,
    query = query,
    timeoutMs = REQUEST_TIMEOUT_MS,
    headers = {
      ["Authorization"] = "Bearer " .. self.api_key,
      ["Accept"] = "application/json",
    },
  })
  if not ok then error("durst: HTTP transport failed") end
  if type(response) ~= "table" or type(response.status) ~= "number" then
    error("durst: invalid HTTP response")
  end
  if response.status == 429 then return nil, "rate_limited" end

  -- Durst says how many requests remain in its window. The runtime cannot
  -- wait, so stop before the next one would be refused.
  local headers = response.headers or {}
  local remaining = tonumber(headers["RateLimit-Remaining"] or headers["ratelimit-remaining"])
  if remaining ~= nil and remaining <= 0 then self.exhausted = true end
  return response
end

-- One response exactly as Durst sent it: its status, undecoded body and
-- rate-limit headers (names lower-cased), for looking at the data. A non-2xx
-- status is returned, not raised.
function Client:raw(path, query)
  local response, reason = self:fetch(path, query)
  if response == nil then return nil, reason end
  local rate = {}
  for name, value in pairs(response.headers or {}) do
    local lower = string.lower(tostring(name))
    if string.sub(lower, 1, 9) == "ratelimit" or lower == "retry-after" then rate[lower] = value end
  end
  return { status = response.status, body = response.body or "", rate = rate }
end

-- Returns the decoded body, or nil and a reason ("rate_limited",
-- "request_budget") when the run should stop. Raises on anything else.
function Client:request(path, query)
  local response, reason = self:fetch(path, query)
  if response == nil then return nil, reason end
  if response.status < 200 or response.status >= 300 then
    error("durst: HTTP status " .. tostring(response.status))
  end

  local decoded, data = pcall(json.decode, response.body or "")
  if not decoded or type(data) ~= "table" then
    error("durst: invalid JSON response")
  end
  return data
end

-- Every item of a paged list, or nil and a reason.
function Client:all(path, query)
  local items = {}
  local after = nil
  repeat
    local page_query = { limit = PAGE_LIMIT }
    for key, value in pairs(query or {}) do page_query[key] = value end
    page_query.after = after

    local page, reason = self:request(path, page_query)
    if page == nil then return nil, reason end

    for _, item in ipairs(page.items or {}) do table.insert(items, item) end

    after = nil
    local cursors = page.cursors
    if type(cursors) == "table" and is_nonblank(cursors.after) then after = cursors.after end
  until after == nil
  return items
end

function Client:printers()
  return self:all("/api/v1/printers")
end

-- Jobs running at any point in [from_iso, to_iso]. Adjacent ranges can
-- return the same job; callers rely on the report's source identity.
function Client:jobs(printer_id, from_iso, to_iso)
  return self:all("/api/v1/printers/" .. printer_id .. "/jobs",
    { from = from_iso, to = to_iso, rangeMode = "overlap" })
end

function Client:events(printer_id, from_iso, to_iso)
  return self:all("/api/v1/printers/" .. printer_id .. "/events", { from = from_iso, to = to_iso })
end

-- One page of a printer's jobs running at any point in [from_iso, to_iso]:
-- the decoded body (items, cursors), or nil and a reason.
function Client:jobs_page(printer_id, from_iso, to_iso, after)
  return self:request("/api/v1/printers/" .. printer_id .. "/jobs",
    { from = from_iso, to = to_iso, rangeMode = "overlap", limit = PAGE_LIMIT, after = after })
end

-- One page of a printer's events, oldest first: the decoded body (items,
-- cursors), or nil and a reason. For reading a long range across runs.
function Client:events_page(printer_id, from_iso, to_iso, after)
  return self:request("/api/v1/printers/" .. printer_id .. "/events",
    { from = from_iso, to = to_iso, limit = PAGE_LIMIT, after = after })
end

function M.client(config)
  assert(type(config) == "table" and is_nonblank(config.api_key), "durst: missing API key")
  local limit = config.requests_per_minute
  if limit == nil or json.isnull(limit) then limit = DEFAULT_REQUESTS_PER_MINUTE end
  if type(limit) ~= "number" or limit ~= math.floor(limit) or limit < 1 or limit > 60 then
    error("durst: requests_per_minute must be a whole number from 1 to 60")
  end
  return setmetatable({ api_key = config.api_key, requests = 0, max_requests = limit }, Client)
end

function M.epoch_ms(iso)
  return time.parse(iso):epoch_millis()
end

-- Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
local function civil_from_days(days)
  local z = days + 719468
  local era = (z >= 0 and z or z - 146096) // 146097
  local doe = z - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mp = (5 * doy + 2) // 153
  local day = doy - (153 * mp + 2) // 5 + 1
  local month = mp < 10 and mp + 3 or mp - 9
  local year = yoe + era * 400 + (month <= 2 and 1 or 0)
  return year, month, day
end

-- "YYYY-MM-DDTHH:MM:00Z" for an epoch time, seconds dropped. Durst has been
-- seen to fail on ranges with non-zero seconds.
function M.iso_minute(epoch_ms)
  local minutes = math.floor(epoch_ms / 60000)
  local days = minutes // 1440
  local minute_of_day = minutes % 1440
  local year, month, day = civil_from_days(days)
  return string.format("%04d-%02d-%02dT%02d:%02d:00Z",
    year, month, day, minute_of_day // 60, minute_of_day % 60)
end

return M
