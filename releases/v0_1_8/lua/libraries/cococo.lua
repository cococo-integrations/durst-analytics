-- Cococo lookups and the production report write, over GraphQL.
--
-- A failed lookup raises: it is not evidence that a record is missing.

local M = {}

local FIND_JOB = [[
  query($number: String!) {
    listJobs(first: 2, filter: { jobNumber: { eq: $number } }) {
      edges { node { id jobNumber } }
    }
  }
]]

local JOB_OPERATIONS = [[
  query($job: ID!, $workCenter: ID!) {
    listOperations(
      first: 50
      filter: { jobId: { eq: $job }, requestedWorkCenterId: { eq: $workCenter } }
      sort: [{ field: SORT_ORDER, direction: ASC }]
    ) {
      edges { node { id name status sortOrder } }
    }
  }
]]

local CREATE_REPORT = [[
  mutation($input: CreateProductionReportInput!) {
    createProductionReport(input: $input) {
      productionReport { id isFinal }
      errors { path message }
    }
  }
]]

local FIND_WORK_CENTER = [[
  query($externalId: String) {
    getWorkCenterBy(externalId: $externalId) { id name }
  }
]]

-- Every work centre with its external identities, which every caller that
-- can read a record sees, whichever integration (if any) they belong to.
local LIST_WORK_CENTERS = [[
  query($after: String) {
    listWorkCenters(first: 100, after: $after) {
      edges { node { id name externalId externalIdentities { externalId integrationId } } }
      pageInfo { hasNextPage endCursor }
    }
  }
]]

-- A work centre's current status events (voided and superseded ones left
-- out), newest first, at most STATUS_PAGE a call.
local LIST_STATUS = [[
  query($workCenter: WorkCenterID!, $from: ISO8601, $to: ISO8601, $limit: Int) {
    listWorkCenterStatusEvents(workCenterId: $workCenter, from: $from, to: $to,
      limit: $limit, includeCorrected: false) {
      events { id timestamp status customStatus toPhase }
    }
  }
]]
local STATUS_PAGE = 200
-- Bounds a status listing that never ends: 100 pages is 20,000 events.
local MAX_STATUS_PAGES = 100

-- Work centres are few; this bounds a listing that never ends.
local MAX_WORK_CENTER_PAGES = 50

local CREATE_WORK_CENTER = [[
  mutation($input: CreateWorkCenterInput!) {
    createWorkCenter(input: $input) {
      workCenter { id }
      errors { path message }
    }
  }
]]

local RECORD_STATUS = [[
  mutation($input: RecordWorkCenterStatusEventInput!) {
    recordWorkCenterStatusEvent(input: $input) {
      event { id }
      errors { path message }
    }
  }
]]

-- The platform's answer when a final report is sent again with different
-- content: the earlier report stands.
local CONFLICT_PATH = "source.revision"

local function first_error(errors)
  if type(errors) ~= "table" or #errors == 0 then return nil end
  local first = errors[1]
  if type(first.path) == "string" and first.path ~= "" then
    return first.path .. ": " .. tostring(first.message), first.path
  end
  return tostring(first.message), nil
end

-- Returns (data, nil) or (nil, message).
local function run(document, variables)
  local ok, result = ctx.graphql.query(document, variables)
  if not ok then return nil, tostring(result) end

  local message = first_error(result.errors)
  if message then return nil, message end
  if result.data == nil or json.isnull(result.data) then return nil, "no data returned" end
  return result.data, nil
end

local function nodes(connection)
  local list = {}
  if type(connection) ~= "table" or type(connection.edges) ~= "table" then return list end
  for _, edge in ipairs(connection.edges) do
    table.insert(list, edge.node)
  end
  return list
end

-- The ID of the one job with this number, or nil when there is none or the
-- number is ambiguous.
function M.find_job(job_number)
  local data, err = run(FIND_JOB, { number = job_number })
  if err then error("durst: job lookup failed for " .. job_number .. ": " .. err) end

  local jobs = nodes(data.listJobs)
  if #jobs ~= 1 then return nil end
  return jobs[1].id
end

-- The job's operations requested on one work centre, in routing order.
function M.job_operations(job_id, work_center_id)
  local data, err = run(JOB_OPERATIONS, { job = job_id, workCenter = work_center_id })
  if err then error("durst: operation lookup failed for job " .. job_id .. ": " .. err) end
  return nodes(data.listOperations)
end

-- Creates the report, or replays it when the platform already has it.
-- Returns { outcome = "written", id = … }, or { outcome = "conflict" | "failed",
-- message = … }. A conflict means the row changed after its report was final.
function M.create_report(input)
  local data, err = run(CREATE_REPORT, { input = input })
  if err then return { outcome = "failed", message = err } end

  local payload = data.createProductionReport
  if type(payload) ~= "table" then
    return { outcome = "failed", message = "no payload returned" }
  end

  local message, path = first_error(payload.errors)
  if message then
    local outcome = path == CONFLICT_PATH and "conflict" or "failed"
    return { outcome = outcome, message = message }
  end

  local report = payload.productionReport
  if type(report) ~= "table" then
    return { outcome = "failed", message = "no report returned" }
  end
  return { outcome = "written", id = report.id }
end

local function has_identity(node, external_id)
  if node.externalId == external_id then return true end
  for _, identity in ipairs(type(node.externalIdentities) == "table" and node.externalIdentities or {}) do
    if identity.externalId == external_id then return true end
  end
  return false
end

-- The one work centre carrying this external identity, from a full listing.
local function list_work_center(external_id)
  local matches, seen = {}, {}
  local after = nil
  for _ = 1, MAX_WORK_CENTER_PAGES do
    local variables = {}
    if after ~= nil then variables.after = after end
    local data, err = run(LIST_WORK_CENTERS, variables)
    if err then error("durst: work centre listing failed: " .. err) end
    local page = data.listWorkCenters
    for _, node in ipairs(nodes(page)) do
      if type(node) == "table" and has_identity(node, external_id) then
        table.insert(matches, { id = node.id, name = node.name })
      end
    end
    local info = type(page) == "table" and page.pageInfo or nil
    if type(info) ~= "table" or info.hasNextPage ~= true then
      if #matches > 1 then
        error("durst: " .. #matches .. " work centres carry the external ID " .. external_id .. "; keep it on one")
      end
      return matches[1]
    end
    local cursor = info.endCursor
    if type(cursor) ~= "string" or cursor == "" or seen[cursor] then
      error("durst: work centre listing did not advance")
    end
    seen[cursor] = true
    after = cursor
  end
  error("durst: more than " .. MAX_WORK_CENTER_PAGES .. " pages of work centres")
end

-- The work centre with this external ID, as { id, name }, or nil.
--
-- getWorkCenterBy, called by an integration, sees only that integration's own
-- external identities: it finds work centres the integration created, not
-- one given durst:<systemNumber> by IaC or by hand. Those are found by
-- listing every work centre and matching its identities.
function M.find_work_center(external_id)
  local data, err = run(FIND_WORK_CENTER, { externalId = external_id })
  if err then error("durst: work centre lookup failed for " .. external_id .. ": " .. err) end

  local found = data.getWorkCenterBy
  if type(found) == "table" and not json.isnull(found) then
    return { id = found.id, name = found.name }
  end
  return list_work_center(external_id)
end

-- Creates a work centre and returns its ID. Raises when it is refused.
function M.create_work_center(input)
  local data, err = run(CREATE_WORK_CENTER, { input = input })
  if err then error("durst: work centre not created: " .. err) end

  local payload = data.createWorkCenter or {}
  local message = first_error(payload.errors)
  if message then error("durst: work centre not created: " .. message) end
  if payload.workCenter == nil or json.isnull(payload.workCenter) then error("durst: work centre not created: none returned") end
  return payload.workCenter.id
end

-- Returns { outcome = "written" } or { outcome = "failed", message = … }.
function M.record_status(input)
  local data, err = run(RECORD_STATUS, { input = input })
  if err then return { outcome = "failed", message = err } end

  local payload = data.recordWorkCenterStatusEvent
  if type(payload) ~= "table" then return { outcome = "failed", message = "no payload returned" } end
  local message = first_error(payload.errors)
  if message then return { outcome = "failed", message = message } end
  return { outcome = "written" }
end

local function epoch(iso) return time.parse(iso):epoch_millis() end

local function status_page(work_center_id, from_iso, to_iso, limit)
  local data, err = run(LIST_STATUS, { workCenter = work_center_id, from = from_iso, to = to_iso, limit = limit })
  if err then error("cococo: cannot read status history: " .. err) end
  local connection = data.listWorkCenterStatusEvents
  if type(connection) ~= "table" or type(connection.events) ~= "table" then
    error("cococo: cannot read status history: no events returned")
  end
  return connection.events
end

-- The work centre's status events in [from_iso, to_iso], oldest first.
-- Raises when they cannot be read: an unread history is not an empty one.
function M.status_events(work_center_id, from_iso, to_iso)
  local seen, out = {}, {}
  local to = to_iso
  for _ = 1, MAX_STATUS_PAGES do
    local page = status_page(work_center_id, from_iso, to, STATUS_PAGE)
    local added = 0
    for _, event in ipairs(page) do
      if not seen[event.id] then
        seen[event.id] = true
        table.insert(out, event)
        added = added + 1
      end
    end
    -- A short page is the last. The bound is inclusive, so the next page
    -- starts at the oldest event seen and repeats it.
    if #page < STATUS_PAGE then
      table.sort(out, function(a, b) return epoch(a.timestamp) < epoch(b.timestamp) end)
      return out
    end
    if added == 0 then error("cococo: status history listing did not advance") end
    to = page[#page].timestamp
  end
  error("cococo: status history has more than " .. (STATUS_PAGE * MAX_STATUS_PAGES) .. " events in range")
end

-- The latest status event strictly before `iso`, or nil when there is none.
function M.status_before(work_center_id, iso)
  local limit_ms = epoch(iso)
  -- A few, in case several share the moment itself.
  for _, event in ipairs(status_page(work_center_id, nil, iso, 5)) do
    if epoch(event.timestamp) < limit_ms then return event end
  end
  return nil
end

return M
