local t = require("test")
local subject = require("cococo.subject")

local function at(iso) return time.parse(iso):epoch_millis() end

-- The fake Durst library writes times as "T<epoch ms>" so windows can be
-- checked exactly; the real formatting is tested in durst.test.lua.
local function iso(ms) return "T" .. tostring(ms - ms % 60000) end
local function epoch(value)
  if string.sub(value, 1, 1) == "T" then return tonumber(string.sub(value, 2)) end
  return at(value)
end

local NOW = at("2026-01-02T12:00:30Z")

local function printer(id, number)
  return { id = id, systemNumber = number or ("900" .. string.sub(id, 2)), systemName = "Printer " .. id }
end

local function job(uuid, overrides)
  local j = { uuid = uuid, jobId = 1, endTime = "2026-01-02T11:00:00Z", externalId = "233821", modified = "m" }
  for key, value in pairs(overrides or {}) do j[key] = value end
  return j
end

local function running(uuid)
  local j = job(uuid)
  j.endTime = nil
  return j
end

-- Replaces every library the sync loads with fakes and records what they
-- were asked. `world` sets printers, jobs and events per printer id,
-- work centres per printer id, stored state, and refusals.
local function sync_with(world)
  world.jobs = world.jobs or {}
  world.events = world.events or {}
  world.work_centers = world.work_centers or {}
  world.state = world.state or {}
  world.refuse = world.refuse or {}
  world.raise = world.raise or {}

  local seen = { job_ranges = {}, event_ranges = {}, written = {}, statuses = {}, saved = {}, created = {}, visited = {}, pages = {}, job_pages = {} }

  local client = { requests = 0 }
  local function spend()
    if world.budget ~= nil and client.requests >= world.budget then return false end
    client.requests = client.requests + 1
    return true
  end
  function client:printers()
    if world.refuse.printers then return nil, world.refuse.printers end
    if not spend() then return nil, "request_budget" end
    return world.printers
  end
  function client:jobs(id, from, to)
    if not spend() then return nil, "request_budget" end
    table.insert(seen.visited, id)
    seen.job_ranges[id] = { from = from, to = to }
    if world.raise[id] then error("durst: HTTP status 500") end
    if world.refuse.jobs == id then return nil, "rate_limited" end
    return world.jobs[id] or {}
  end
  -- world.job_pages[id][cursor or ""] = { items = {...}, after = next cursor };
  -- without it, world.jobs[id] is one page.
  function client:jobs_page(id, from, to, after)
    if not spend() then return nil, "request_budget" end
    if after == nil then
      table.insert(seen.visited, id)
      seen.job_ranges[id] = { from = from, to = to }
    end
    table.insert(seen.job_pages, { id = id, from = from, to = to, after = after })
    if world.raise[id] then error("durst: HTTP status 500") end
    if world.raise_after ~= nil and world.raise_after == after then error("durst: HTTP status 400") end
    if world.refuse.jobs == id then return nil, "rate_limited" end
    local pages = (world.job_pages or {})[id]
    if pages ~= nil then
      local page = pages[after or ""] or { items = {} }
      return { items = page.items, cursors = { after = page.after } }
    end
    return { items = world.jobs[id] or {}, cursors = {} }
  end
  function client:events(id, from, to)
    if not spend() then return nil, "request_budget" end
    seen.event_ranges[id] = { from = from, to = to }
    if world.refuse.events == id then return nil, "rate_limited" end
    return world.events[id] or {}
  end
  -- world.event_pages[id][cursor or ""] = { items = {...}, after = next cursor }
  function client:events_page(id, from, to, after)
    if not spend() then return nil, "request_budget" end
    table.insert(seen.pages, { id = id, from = from, to = to, after = after })
    local page = ((world.event_pages or {})[id] or {})[after or ""] or { items = {} }
    return { items = page.items, cursors = { after = page.after } }
  end

  local libraries = {
    durst = {
      client = function() return client end,
      iso_minute = iso,
      epoch_ms = epoch,
    },
    cococo = {
      find_job = function(number) return "job_" .. number end,
      job_operations = function() return { { id = "opr_1" } } end,
      create_report = world.create_report or function(input)
        table.insert(seen.written, input)
        return { outcome = "written", id = "prr" }
      end,
      record_status = world.record_status or function(input)
        table.insert(seen.statuses, input)
        return { outcome = "written" }
      end,
      -- world.existing[work centre] = events Cococo already has, any order.
      status_events = function(work_center_id, from, to)
        table.insert(seen.status_reads or {}, { from = from, to = to })
        local out = {}
        for _, e in ipairs((world.existing or {})[work_center_id] or {}) do
          local ms = at(e.timestamp)
          if ms >= at(from) and ms <= at(to) then table.insert(out, e) end
        end
        table.sort(out, function(a, b) return at(a.timestamp) < at(b.timestamp) end)
        return out
      end,
      status_before = function(work_center_id, timestamp)
        local best = nil
        for _, e in ipairs((world.existing or {})[work_center_id] or {}) do
          if at(e.timestamp) < at(timestamp) and (best == nil or at(e.timestamp) > at(best.timestamp)) then best = e end
        end
        return best
      end,
    },
    printers = {
      work_center = function(p, _, create)
        if world.work_centers[p.id] then return world.work_centers[p.id], false end
        if create then
          table.insert(seen.created, p.id)
          return "wcr_new_" .. p.id, true
        end
        return nil, false
      end,
    },
    state = {
      printer = function(id) return world.state[id] or {} end,
      save_printer = function(id, record) seen.saved[id] = record end,
      next_index = function() return world.next_index or 0 end,
      save_next_index = function(n) seen.next_index = n end,
    },
    customer_mapping = {
      new = function()
        return {
          include_job = function(j) return j.endTime ~= nil end,
          job_number = function(j) return j.externalId end,
          run_kind = function() return "PRODUCTION" end,
          select_operation = function(_, operations) return operations[1].id end,
          capability_code = function() return "PRINT_WIDE_FORMAT" end,
          map_report = function(_, _, default) return default end,
          map_status = world.map_status or function(_, _, default) return default end,
        }
      end,
    },
    job_mapping = {
      build = function(j, p, context)
        return { series = j.uuid, printer = p.id, jobId = context.job_id, operationId = context.operation_id }
      end,
    },
    status_mapping = {
      build = function(event, context)
        return { timestamp = event.timestamp, status = event.runningMode, toPhase = event.runningMode,
          fromPhase = context.from_phase, workCenterId = context.work_center_id }
      end,
    },
  }

  t.mock.host("ctx.script.load"):using(function(name) return libraries[name] end)
  return subject.load(), seen
end

local base_config = { api_key = "sample-key", overlap_minutes = 30, status_lag_minutes = 20 }

t.it("reports completed jobs and skips running ones", function()
  local sync, seen = sync_with({
    printers = { printer("p1") },
    work_centers = { p1 = "wcr_1" },
    jobs = { p1 = { job("u1"), running("u2") } },
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(result.counts.rows):eq(2)
  t.expect(result.counts.written):eq(1)
  t.expect(result.counts.skipped):eq(1)
  t.expect(seen.written[1].series):eq("u1")
  t.expect(seen.written[1].jobId):eq("job_233821")
  t.expect(seen.written[1].operationId):eq("opr_1")
end)

t.it("reads jobs from the watermark minus the overlap", function()
  local sync, seen = sync_with({
    printers = { printer("p1") },
    state = { p1 = { jobs_watermark = "2026-01-02T10:00:00Z" } },
  })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.job_ranges.p1.from):eq(iso(at("2026-01-02T09:30:00Z")))
  t.expect(seen.job_ranges.p1.to):eq(iso(NOW))
  t.expect(seen.saved.p1.jobs_watermark):eq(iso(NOW))
end)

t.it("starts from start_from on a printer's first run", function()
  local config = { api_key = "k", overlap_minutes = 30, start_from = "2026-01-01" }
  local sync, seen = sync_with({ printers = { printer("p1") } })

  sync.fleet(config, { now_ms = NOW })

  t.expect(seen.job_ranges.p1.from):eq(iso(at("2025-12-31T23:30:00Z")))
end)

t.it("starts a day back without start_from", function()
  local sync, seen = sync_with({ printers = { printer("p1") } })

  sync.fleet({ api_key = "k" }, { now_ms = NOW })

  t.expect(seen.job_ranges.p1.from):eq(iso(NOW - 24 * 3600000 - 30 * 60000))
end)

t.it("leaves watermarks alone when Durst refuses mid-printer", function()
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2") },
    refuse = { jobs = "p2" },
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(result.stopped):eq("rate_limited")
  t.expect(seen.saved.p1 ~= nil):eq(true)
  t.expect(seen.saved.p2 == nil):eq(true)
  t.expect(seen.next_index):eq(0)
end)

t.it("stops before any printer when the printer list is refused", function()
  local sync, seen = sync_with({ printers = {}, refuse = { printers = "request_budget" } })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(result.stopped):eq("request_budget")
  t.expect(#seen.visited):eq(0)
end)

t.it("resumes round-robin where it stopped", function()
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2"), printer("p3") },
    next_index = 1,
  })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(table.concat(seen.visited, ",")):eq("p2,p3,p1")
  t.expect(seen.next_index):eq(1)
end)

-- Printers that have synced before, so each costs two requests: jobs and status.
local function seasoned(ids)
  local state = {}
  for _, id in ipairs(ids) do state[id] = { status_watermark = "2026-01-02T11:00:00Z" } end
  return state
end

t.it("starts the next run at a printer the budget ran out before", function()
  -- Five requests: the printer list, then jobs and status for p1 and p2.
  -- p3 is reached with none left, so the next run starts at p3, not p4.
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2"), printer("p3"), printer("p4") },
    work_centers = { p1 = "wcr_1", p2 = "wcr_2", p3 = "wcr_3", p4 = "wcr_4" },
    state = seasoned({ "p1", "p2", "p3", "p4" }),
    budget = 5,
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(result.stopped):eq("request_budget")
  t.expect(table.concat(seen.visited, ",")):eq("p1,p2")
  t.expect(seen.saved.p3 == nil):eq(true)
  t.expect(seen.next_index):eq(2)
end)

t.it("visits every printer in turn when each run's budget runs out", function()
  -- Three printers, two a run: a printer skipped untouched would repeat
  -- with any fleet a multiple of three.
  local printers = { printer("p1"), printer("p2"), printer("p3") }
  local centres = { p1 = "wcr_1", p2 = "wcr_2", p3 = "wcr_3" }
  local index, order = 0, {}
  for _ = 1, 3 do
    local sync, seen = sync_with({ printers = printers, work_centers = centres, budget = 5, next_index = index,
      state = seasoned({ "p1", "p2", "p3" }) })
    sync.fleet(base_config, { now_ms = NOW })
    for _, id in ipairs(seen.visited) do table.insert(order, id) end
    index = seen.next_index
  end
  t.expect(table.concat(order, ",")):eq("p1,p2,p3,p1,p2,p3")
end)

t.it("moves past a printer that ran out of budget part way through", function()
  -- Four requests: the list, p1's jobs and status, then p2's jobs. p2 used
  -- some of the budget, so the next run starts after it and one printer that
  -- cannot finish never holds up the rest.
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2"), printer("p3") },
    work_centers = { p1 = "wcr_1", p2 = "wcr_2", p3 = "wcr_3" },
    state = seasoned({ "p1", "p2", "p3" }),
    budget = 4,
  })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.saved.p2 == nil):eq(true)
  t.expect(seen.next_index):eq(2)
end)

t.it("keeps going when one printer fails", function()
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2") },
    raise = { p1 = true },
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.saved.p1 == nil):eq(true)
  t.expect(seen.saved.p2 ~= nil):eq(true)
  t.expect(result.counts.failed):eq(1)
  t.expect(result.problems[1].printer):eq("p1")
end)

t.it("sends only events after the status watermark, oldest first", function()
  local wm = "2026-01-02T11:00:00Z"
  local sync, seen = sync_with({
    printers = { printer("p1") },
    work_centers = { p1 = "wcr_1" },
    state = { p1 = { status_watermark = wm, last_phase = "IDLE" } },
    events = { p1 = {
      { timestamp = "2026-01-02T11:02:00Z", runningMode = "SETUP" },
      { timestamp = wm, runningMode = "IDLE" },
      { timestamp = "2026-01-02T11:01:00Z", runningMode = "RUNNING" },
    } },
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(#seen.statuses):eq(2)
  t.expect(seen.statuses[1].timestamp):eq("2026-01-02T11:01:00Z")
  t.expect(seen.statuses[1].fromPhase):eq("IDLE")
  t.expect(seen.statuses[2].fromPhase):eq("RUNNING")
  t.expect(seen.statuses[2].workCenterId):eq("wcr_1")
  t.expect(result.counts.events):eq(2)
  t.expect(seen.event_ranges.p1.from):eq(iso(at(wm)))
  t.expect(seen.event_ranges.p1.to):eq(iso(NOW - 20 * 60000))
  t.expect(seen.saved.p1.status_watermark):eq(iso(NOW - 20 * 60000))
  t.expect(seen.saved.p1.last_phase):eq("SETUP")
end)

t.it("keeps the status watermark at the last event sent when one is refused", function()
  local calls = 0
  local sync, seen = sync_with({
    printers = { printer("p1") },
    work_centers = { p1 = "wcr_1" },
    state = { p1 = { status_watermark = "2026-01-02T11:00:00Z" } },
    events = { p1 = {
      { timestamp = "2026-01-02T11:01:00Z", runningMode = "RUNNING" },
      { timestamp = "2026-01-02T11:02:00Z", runningMode = "SETUP" },
      { timestamp = "2026-01-02T11:03:00Z", runningMode = "IDLE" },
    } },
    record_status = function()
      calls = calls + 1
      if calls == 2 then return { outcome = "failed", message = "refused" } end
      return { outcome = "written" }
    end,
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(calls):eq(2)
  t.expect(seen.saved.p1.status_watermark):eq("2026-01-02T11:01:00Z")
  t.expect(seen.saved.p1.last_phase):eq("RUNNING")
  t.expect(result.counts.failed):eq(1)
end)

t.it("starts status at the lag on a printer's first run", function()
  local sync, seen = sync_with({ printers = { printer("p1") }, work_centers = { p1 = "wcr_1" } })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.event_ranges.p1 == nil):eq(true)
  t.expect(seen.saved.p1.status_watermark):eq(iso(NOW - 20 * 60000))
end)

t.it("sends no status for printers without a work centre or when turned off", function()
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2") },
    work_centers = { p2 = "wcr_2" },
    state = { p1 = { status_watermark = "2026-01-02T11:00:00Z" }, p2 = { status_watermark = "2026-01-02T11:00:00Z" } },
  })

  sync.fleet({ api_key = "k", sync_status = false }, { now_ms = NOW })
  t.expect(seen.event_ranges.p1 == nil):eq(true)
  t.expect(seen.event_ranges.p2 == nil):eq(true)

  sync, seen = sync_with({
    printers = { printer("p1") },
    state = { p1 = { status_watermark = "2026-01-02T11:00:00Z" } },
  })
  sync.fleet(base_config, { now_ms = NOW })
  t.expect(seen.event_ranges.p1 == nil):eq(true)
end)

t.it("creates work centres only when configured", function()
  local sync, seen = sync_with({ printers = { printer("p1") } })
  sync.fleet(base_config, { now_ms = NOW })
  t.expect(#seen.created):eq(0)

  sync, seen = sync_with({ printers = { printer("p1") } })
  local result = sync.fleet({ api_key = "k", create_work_centers = true }, { now_ms = NOW })
  t.expect(seen.created[1]):eq("p1")
  t.expect(result.counts.work_centers_created):eq(1)
end)

t.it("counts a conflict and keeps going", function()
  local calls = 0
  local sync = sync_with({
    printers = { printer("p1") },
    jobs = { p1 = { job("u1"), job("u2") } },
    create_report = function()
      calls = calls + 1
      if calls == 1 then return { outcome = "conflict", message = "source.revision: changed" } end
      return { outcome = "written" }
    end,
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(result.counts.conflicts):eq(1)
  t.expect(result.counts.written):eq(1)
  t.expect(result.problems[1].uuid):eq("u1")
  t.expect(result.problems[1].outcome):eq("conflict")
end)

t.it("previews a range without writing", function()
  local sync, seen = sync_with({
    printers = { printer("p1") },
    jobs = { p1 = { job("u1") } },
  })

  local result = sync.range(base_config, "2026-01-01", "2026-01-02", { write = false })

  t.expect(#result.reports):eq(1)
  t.expect(#seen.written):eq(0)
  local saved = 0
  for _ in pairs(seen.saved) do saved = saved + 1 end
  t.expect(saved):eq(0)
  t.expect(seen.job_ranges.p1.from):eq("2026-01-01T00:00:00Z")
  t.expect(seen.job_ranges.p1.to):eq(iso(at("2026-01-03T00:00:00Z")))
end)

t.it("syncs one printer by system number", function()
  local sync, seen = sync_with({
    printers = { printer("p1", "9001"), printer("p2", "9002") },
    jobs = { p2 = { job("u1") } },
  })

  local result = sync.range(base_config, "2026-01-01", "2026-01-01", { write = true, printer = "9002" })

  t.expect(table.concat(seen.visited, ",")):eq("p2")
  t.expect(result.counts.written):eq(1)
  t.expect(pcall(sync.range, base_config, "2026-01-01", "2026-01-01", { write = true, printer = "nope" })):eq(false)
end)

t.it("rejects a malformed or reversed range", function()
  local sync = sync_with({ printers = {} })
  t.expect(pcall(sync.range, base_config, "20260101", "2026-01-02", { write = false })):eq(false)
  t.expect(pcall(sync.range, base_config, "2026-01-03", "2026-01-02", { write = false })):eq(false)
end)

t.it("reads at most six hours of jobs per run", function()
  local sync, seen = sync_with({
    printers = { printer("p1") },
    state = { p1 = { jobs_watermark = "2025-12-30T00:30:00Z" } },
  })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.job_ranges.p1.from):eq(iso(at("2025-12-30T00:00:00Z")))
  t.expect(seen.job_ranges.p1.to):eq(iso(at("2025-12-30T06:00:00Z")))
  t.expect(seen.saved.p1.jobs_watermark):eq(iso(at("2025-12-30T06:00:00Z")))
end)

t.it("stops part-way through a printer's jobs when out of time", function()
  local ticks = 0
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2") },
    jobs = { p1 = { job("u1"), job("u2"), job("u3") } },
  })

  local result = sync.fleet(base_config, {
    now_ms = NOW,
    clock_ms = function()
      ticks = ticks + 1
      if ticks > 3 then return 100000 end
      return 0
    end,
  })

  t.expect(result.stopped):eq("time_budget")
  t.expect(#seen.written < 3):eq(true)
  t.expect(seen.saved.p1 == nil):eq(true)
end)

t.it("moves past a printer that stops the run", function()
  local sync, seen = sync_with({
    printers = { printer("p1"), printer("p2"), printer("p3") },
    refuse = { jobs = "p2" },
  })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.next_index):eq(2)
end)

t.it("keeps status sent before a mapping error", function()
  local calls = 0
  local sync, seen = sync_with({
    printers = { printer("p1") },
    work_centers = { p1 = "wcr_1" },
    state = { p1 = { status_watermark = "2026-01-02T11:00:00Z" } },
    events = { p1 = {
      { timestamp = "2026-01-02T11:01:00Z", runningMode = "RUNNING" },
      { timestamp = "2026-01-02T11:02:00Z", runningMode = "SETUP" },
    } },
    map_status = function(_, _, default)
      calls = calls + 1
      if calls == 2 then error("durst: map_status must return a table, false or nil") end
      return default
    end,
  })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(#seen.statuses):eq(1)
  t.expect(seen.saved.p1.status_watermark):eq("2026-01-02T11:01:00Z")
  t.expect(result.counts.failed):eq(1)
end)

t.it("asks Durst for whole minutes after a watermark with seconds", function()
  local sync, seen = sync_with({
    printers = { printer("p1") },
    work_centers = { p1 = "wcr_1" },
    state = { p1 = { status_watermark = "2026-01-02T11:01:37Z" } },
    events = { p1 = {
      { timestamp = "2026-01-02T11:01:30Z", runningMode = "IDLE" },
      { timestamp = "2026-01-02T11:01:40Z", runningMode = "RUNNING" },
    } },
  })

  sync.fleet(base_config, { now_ms = NOW })

  t.expect(seen.event_ranges.p1.from):eq(iso(at("2026-01-02T11:01:00Z")))
  t.expect(#seen.statuses):eq(1)
  t.expect(seen.statuses[1].timestamp):eq("2026-01-02T11:01:40Z")
end)


-- --- status backfill (status_range) ---

local function ev(ts, mode) return { timestamp = ts, runningMode = mode } end
local function modes(statuses)
  local out = {}
  for _, s in ipairs(statuses) do table.insert(out, tostring(s.fromPhase) .. ">" .. s.toPhase) end
  return table.concat(out, ",")
end
local DAY = "2026-01-02"
local backfill_world = function(extra)
  local w = { printers = { printer("p1") }, work_centers = { p1 = "wcr_1" },
    state = { p1 = { status_watermark = "2026-01-02T11:40:00Z" } } }
  for k, v in pairs(extra or {}) do w[k] = v end
  return w
end

t.it("backfills a printer's status oldest first, chaining phases and folding repeats", function()
  local sync, seen = sync_with(backfill_world({ event_pages = { p1 = { [""] = { items = {
    ev("2026-01-02T10:00:00.100Z", "IDLE"),
    ev("2026-01-02T10:05:00.200Z", "RUNNING"),
    ev("2026-01-02T10:06:00.300Z", "RUNNING"),
    ev("2026-01-02T10:10:00.400Z", "SETUP"),
  } } } } }))

  local result = sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW })

  t.expect(modes(seen.statuses)):eq("nil>IDLE,IDLE>RUNNING,RUNNING>SETUP")
  t.expect(seen.statuses[1].workCenterId):eq("wcr_1")
  t.expect(result.counts.events):eq(3)
  t.expect(result.counts.folded):eq(1)
  t.expect(result.next_after == nil):eq(true)
  t.expect(result.stopped == nil):eq(true)
end)

t.it("skips events Cococo already has, and repeats of them", function()
  local sync, seen = sync_with(backfill_world({
    existing = { wcr_1 = { { timestamp = "2026-01-02T10:05:00.200Z", status = "RUNNING", toPhase = "RUNNING" } } },
    event_pages = { p1 = { [""] = { items = {
      ev("2026-01-02T10:00:00.100Z", "IDLE"),
      ev("2026-01-02T10:05:00.2Z", "RUNNING"),
      ev("2026-01-02T10:07:00Z", "RUNNING"),
      ev("2026-01-02T10:10:00Z", "SETUP"),
    } } } },
  }))

  local result = sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW })

  t.expect(modes(seen.statuses)):eq("nil>IDLE,RUNNING>SETUP")
  t.expect(result.counts.skipped):eq(1)
  t.expect(result.counts.folded):eq(1)
end)

t.it("starts from the status in force before the first event", function()
  local sync, seen = sync_with(backfill_world({
    existing = { wcr_1 = { { timestamp = "2026-01-01T23:00:00Z", status = "IDLE", toPhase = "IDLE" } } },
    event_pages = { p1 = { [""] = { items = {
      ev("2026-01-02T10:00:00Z", "IDLE"),
      ev("2026-01-02T10:05:00Z", "RUNNING"),
    } } } },
  }))

  sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW })

  t.expect(modes(seen.statuses)):eq("IDLE>RUNNING")
end)

t.it("reads whole UTC days and stops at the live sync's status position", function()
  local sync, seen = sync_with(backfill_world({ event_pages = { p1 = { [""] = { items = {
    ev("2026-01-02T11:39:59Z", "SETUP"),
    ev("2026-01-02T11:40:00Z", "IDLE"),
    ev("2026-01-02T11:41:00Z", "RUNNING"),
  } } } } }))

  local result = sync.status_range(base_config, "2026-01-01", DAY, { printer = "p1", now_ms = NOW })

  t.expect(seen.pages[1].from):eq(iso(at("2026-01-01T00:00:00Z")))
  t.expect(seen.pages[1].to):eq(iso(at("2026-01-02T11:40:00Z")))
  t.expect(modes(seen.statuses)):eq("nil>SETUP,SETUP>IDLE")
  t.expect(result.to):eq("2026-01-02T11:40:00Z")
end)

t.it("does nothing when the range is all after the live sync's status position", function()
  local sync, seen = sync_with(backfill_world({ state = { p1 = { status_watermark = "2026-01-01T12:00:00Z" } } }))

  local result = sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW })

  t.expect(#seen.pages):eq(0)
  t.expect(result.counts.events):eq(0)
end)

t.it("returns where to carry on when the request budget runs out, and carries on from there", function()
  local pages = { p1 = {
    [""] = { items = { ev("2026-01-02T10:00:00Z", "IDLE") }, after = "c2" },
    c2 = { items = { ev("2026-01-02T10:05:00Z", "RUNNING") } },
  } }
  -- Two requests: the printer list and one page.
  local sync, seen = sync_with(backfill_world({ event_pages = pages, budget = 2 }))
  local first = sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW })
  t.expect(first.stopped):eq("request_budget")
  t.expect(first.next_after):eq("c2")
  t.expect(modes(seen.statuses)):eq("nil>IDLE")

  local existing = { wcr_1 = { { timestamp = "2026-01-02T10:00:00Z", status = "IDLE", toPhase = "IDLE" } } }
  local again, seen2 = sync_with(backfill_world({ event_pages = pages, existing = existing }))
  local second = again.status_range(base_config, DAY, DAY, { printer = "p1", after = "c2", now_ms = NOW })
  t.expect(seen2.pages[1].after):eq("c2")
  t.expect(modes(seen2.statuses)):eq("IDLE>RUNNING")
  t.expect(second.next_after == nil):eq(true)
end)

t.it("stops part way through a page when out of time, to read that page again", function()
  local clock = 0
  local sync, seen = sync_with(backfill_world({ event_pages = { p1 = {
    [""] = { items = { ev("2026-01-02T09:00:00Z", "SETUP") }, after = "c2" },
    c2 = { items = { ev("2026-01-02T10:00:00Z", "IDLE"), ev("2026-01-02T10:05:00Z", "RUNNING") } },
  } } }))

  local result = sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW,
    clock_ms = function() clock = clock + 15000; return clock end })

  t.expect(result.stopped):eq("time_budget")
  t.expect(result.next_after):eq("c2")
end)

t.it("counts a refused event and keeps going", function()
  local sync, seen = sync_with(backfill_world({
    record_status = function(input)
      if input.toPhase == "RUNNING" then return { outcome = "failed", message = "no" } end
      return { outcome = "written" }
    end,
    event_pages = { p1 = { [""] = { items = {
      ev("2026-01-02T10:00:00Z", "IDLE"), ev("2026-01-02T10:05:00Z", "RUNNING"), ev("2026-01-02T10:10:00Z", "SETUP"),
    } } } },
  }))

  local result = sync.status_range(base_config, DAY, DAY, { printer = "p1", now_ms = NOW })

  t.expect(result.counts.events):eq(2)
  t.expect(result.counts.failed):eq(1)
  t.expect(result.problems[1].timestamp):eq("2026-01-02T10:05:00Z")
end)

t.it("needs one printer, linked to a work centre", function()
  local sync = sync_with(backfill_world())
  t.expect(pcall(sync.status_range, base_config, DAY, DAY, { now_ms = NOW })):eq(false)
  local unlinked = sync_with(backfill_world({ work_centers = {} }))
  local ok, err = pcall(unlinked.status_range, base_config, DAY, DAY, { printer = "p1", now_ms = NOW })
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "no work centre", 1, true) ~= nil):eq(true)
end)


-- --- jobs a page at a time ---

local function two_pages()
  return { p1 = {
    [""] = { items = { job("u1") }, after = "j2" },
    j2 = { items = { job("u2") } },
  } }
end

t.it("carries a printer's jobs on from the page where a run's budget ran out", function()
  -- Two requests: the printer list and one page.
  local sync, seen = sync_with({ printers = { printer("p1") }, job_pages = two_pages(), budget = 2 })
  local first = sync.fleet(base_config, { now_ms = NOW })

  t.expect(first.stopped):eq("request_budget")
  t.expect(#seen.written):eq(1)
  local saved = seen.saved.p1
  t.expect(saved.jobs_cursor.after):eq("j2")
  t.expect(saved.jobs_watermark == nil):eq(true)

  -- The next run reads the saved record (a copy: the run changes it).
  local window = { from = saved.jobs_cursor.from, to = saved.jobs_cursor.to }
  local again, seen2 = sync_with({ printers = { printer("p1") }, job_pages = two_pages(),
    state = { p1 = { jobs_cursor = { from = window.from, to = window.to, after = "j2" } } } })
  again.fleet(base_config, { now_ms = NOW + 60000 })

  t.expect(seen2.job_pages[1].after):eq("j2")
  t.expect(seen2.job_pages[1].from):eq(window.from)
  t.expect(seen2.job_pages[1].to):eq(window.to)
  t.expect(seen2.written[1].series):eq("u2")
  t.expect(seen2.saved.p1.jobs_cursor == nil):eq(true)
  t.expect(seen2.saved.p1.jobs_watermark):eq(window.to)
end)

t.it("starts a printer's window again when its saved page cannot be read", function()
  local state = { p1 = { jobs_watermark = "2026-01-02T11:00:00Z",
    jobs_cursor = { from = "2026-01-02T10:30:00Z", to = "2026-01-02T12:00:00Z", after = "stale" } } }
  local sync, seen = sync_with({ printers = { printer("p1") }, state = state, raise_after = "stale" })

  local result = sync.fleet(base_config, { now_ms = NOW })

  t.expect(result.counts.failed):eq(1)
  t.expect(seen.saved.p1.jobs_cursor == nil):eq(true)
  t.expect(seen.saved.p1.jobs_watermark):eq("2026-01-02T11:00:00Z")
end)

t.it("returns where a one-printer range stopped, and carries on from there", function()
  local sync, seen = sync_with({ printers = { printer("p1") }, job_pages = two_pages(), budget = 2 })
  local first = sync.range(base_config, "2026-01-01", "2026-01-01", { write = true, printer = "p1" })
  t.expect(first.stopped):eq("request_budget")
  t.expect(first.next_after):eq("j2")
  t.expect(#seen.written):eq(1)

  local again, seen2 = sync_with({ printers = { printer("p1") }, job_pages = two_pages() })
  local second = again.range(base_config, "2026-01-01", "2026-01-01", { write = true, printer = "p1", after = "j2" })
  t.expect(seen2.job_pages[1].after):eq("j2")
  t.expect(seen2.written[1].series):eq("u2")
  t.expect(second.next_after == nil):eq(true)
end)
