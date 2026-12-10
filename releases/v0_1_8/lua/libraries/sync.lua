-- Reads Durst printers' jobs and events and writes them to Cococo.
--
-- fleet() is the scheduled run: it walks the printers in turn, starting
-- where the last run stopped, and keeps two watermarks per printer.
--   jobs    read again from the watermark minus overlap_minutes, because
--           Durst reports jobs late; resending a job is safe, as its report
--           carries the job's uuid as its source identity.
--   status  read up to now minus status_lag_minutes, strictly after the
--           watermark, because a resent event would be recorded twice.
-- Jobs are read and written a page at a time. A run that stops part-way
-- through a printer's jobs saves the window and the page it reached
-- (jobs_cursor), and the printer's next turn carries on from that page, so
-- a window with more pages than one run can read is still worked through.
-- Otherwise a printer's watermarks are saved only when its work is done.
--
-- range() is for the Actions: it reads jobs for whole UTC days and writes
-- reports (or only returns them), without touching watermarks or status.
--
-- status_range() backfills one printer's status for whole UTC days, up to
-- its status watermark: the live sync sends everything after that. It
-- merges Durst's events with the ones Cococo already has, in time order,
-- skipping any Cococo has (same millisecond) and repeats of the status in
-- force, so running it again or over history already there is safe. It
-- reads one page at a time and returns next_after when it stops early;
-- passing that back carries on from that page.

local M = {}

-- A run's wall-clock limit is the manifest's timeoutMs (60 s).
local BUDGET_MS = 40000
local MAX_PROBLEMS = 50

local DEFAULT_OVERLAP_MINUTES = 30
local DEFAULT_STATUS_LAG_MINUTES = 20
local FIRST_RUN_LOOKBACK_MS = 24 * 3600000
-- A run reads at most this much of a printer's jobs, so a long backlog is
-- worked through over several runs instead of never fitting in one.
local MAX_JOBS_WINDOW_MS = 6 * 3600000
local MINUTE_MS = 60000

local function text(value)
  if value == nil or json.isnull(value) then return nil end
  local trimmed = string.trim(tostring(value))
  if trimmed == "" then return nil end
  return trimmed
end

local function new_run(config, options)
  local clock = options.clock_ms or function() return time.now():epoch_millis() end
  local run = {
    clock = clock,
    config = config,
    write = options.write ~= false,
    now_ms = options.now_ms or time.now():epoch_millis(),
    started_ms = clock(),
    durst = ctx.script.load("durst"),
    cococo = ctx.script.load("cococo"),
    printers = ctx.script.load("printers"),
    job_mapping = ctx.script.load("job_mapping"),
    status_mapping = ctx.script.load("status_mapping"),
    mapper = ctx.script.load("customer_mapping").new(),
    jobs_by_number = {},
    -- Set by status_range: the start of its range, in epoch ms.
    lower_ms = nil,
    result = {
      -- folded: status events that repeat the status in force (status_range).
      counts = { rows = 0, skipped = 0, written = 0, conflicts = 0, failed = 0, events = 0, work_centers_created = 0, folded = 0 },
      problems = json.array({}),
      -- Set when a run stops early: time_budget, request_budget or rate_limited.
      stopped = nil,
      -- Set by range runs.
      from_date = nil,
      to_date = nil,
      -- Where a one-printer range run that stopped early carries on.
      next_after = nil,
      -- Set by status_range: the printer, its work centre, and where the
      -- range was cut short by the live sync's position.
      printer = nil,
      work_center_id = nil,
      to = nil,
    },
  }
  run.client = run.durst.client(config)
  if not run.write then run.result.reports = json.array({}) end
  return run
end

local function out_of_time(run)
  return run.clock() - run.started_ms > BUDGET_MS
end

local function note_problem(run, problem)
  if #run.result.problems < MAX_PROBLEMS then table.insert(run.result.problems, problem) end
end

local function count_failure(run, problem)
  run.result.counts.failed = run.result.counts.failed + 1
  note_problem(run, problem)
end

-- The Cococo job for a job number, looked up once per run.
local function find_job(run, number)
  if number == nil then return nil end
  if run.jobs_by_number[number] == nil then
    run.jobs_by_number[number] = { id = run.cococo.find_job(number) }
  end
  return run.jobs_by_number[number].id
end

local function report_job(run, job, printer, work_center_id)
  local counts = run.result.counts
  counts.rows = counts.rows + 1
  if not run.mapper.include_job(job, printer) then
    counts.skipped = counts.skipped + 1
    return
  end

  local problem = { printer = text(printer.id), uuid = text(job.uuid), jobId = text(job.jobId) }

  -- A job that cannot be mapped is a problem for that job, not the run.
  local mapped, input = pcall(function()
    local job_id = find_job(run, run.mapper.job_number(job, printer))
    local operation_id = nil
    if job_id ~= nil and work_center_id ~= nil then
      operation_id = run.mapper.select_operation(job, run.cococo.job_operations(job_id, work_center_id))
    end

    return run.mapper.map_report(job, printer, run.job_mapping.build(job, printer, {
      run_kind = run.mapper.run_kind(job, printer),
      capability_code = run.mapper.capability_code(job, printer),
      job_id = job_id,
      operation_id = operation_id,
      work_center_id = work_center_id,
    }))
  end)

  if not mapped then
    problem.outcome = "failed"
    problem.message = tostring(input)
    count_failure(run, problem)
    return
  end
  if not run.write then
    table.insert(run.result.reports, input)
    return
  end

  local outcome = run.cococo.create_report(input)
  if outcome.outcome == "written" then
    counts.written = counts.written + 1
  elseif outcome.outcome == "conflict" then
    counts.conflicts = counts.conflicts + 1
    problem.outcome = "conflict"
    problem.message = outcome.message
    note_problem(run, problem)
  else
    problem.outcome = "failed"
    problem.message = outcome.message
    count_failure(run, problem)
  end
end

-- Reports the printer's jobs in [from_iso, to_iso], a page at a time,
-- starting from the page `after` names (nil: the first). Returns nil when
-- done, or a stop reason and the cursor of the page to read next (nil: the
-- first). A page is written as it is read, and one cut short by time is
-- read again: resending a report is safe.
local function report_jobs(run, printer, work_center_id, from_iso, to_iso, after)
  while true do
    if out_of_time(run) then return "time_budget", after end
    local page, reason = run.client:jobs_page(printer.id, from_iso, to_iso, after)
    if page == nil then return reason, after end
    for _, job in ipairs(page.items or {}) do
      if out_of_time(run) then return "time_budget", after end
      report_job(run, job, printer, work_center_id)
    end
    local cursors = page.cursors
    local next_cursor = type(cursors) == "table" and text(cursors.after) or nil
    if next_cursor == nil then return nil end
    after = next_cursor
  end
end

-- Sends the printer's new events, updating `record`. Returns a stop reason
-- when Durst refuses.
local function sync_status(run, printer, work_center_id, record)
  local durst = run.durst
  local lag = (run.config.status_lag_minutes or DEFAULT_STATUS_LAG_MINUTES) * MINUTE_MS
  local to = durst.iso_minute(run.now_ms - lag)
  -- A printer's first run starts now: there is no history backfill.
  local watermark = record.status_watermark or to
  local watermark_ms = durst.epoch_ms(watermark)
  if durst.epoch_ms(to) <= watermark_ms then
    record.status_watermark = watermark
    return nil
  end

  -- Ask in whole minutes; events at or before the watermark are dropped below.
  local events, reason = run.client:events(printer.id, durst.iso_minute(watermark_ms), to)
  if events == nil then return reason end

  local timed = {}
  for _, event in ipairs(events) do
    local stamp = text(event.timestamp)
    if stamp ~= nil then
      local stamp_ms = durst.epoch_ms(stamp)
      if stamp_ms > watermark_ms then table.insert(timed, { ms = stamp_ms, event = event }) end
    end
  end
  table.sort(timed, function(a, b) return a.ms < b.ms end)

  for _, entry in ipairs(timed) do
    local event = entry.event
    local sent, outcome = pcall(function()
      local input = run.status_mapping.build(event, {
        work_center_id = work_center_id,
        from_phase = record.last_phase,
      })
      local mapped = input and run.mapper.map_status(event, printer, input)
      if not mapped then return { outcome = "skipped" } end
      local written = run.cococo.record_status(mapped)
      written.phase = mapped.toPhase
      return written
    end)
    if not sent then outcome = { outcome = "failed", message = tostring(outcome) } end

    if outcome.outcome ~= "written" and outcome.outcome ~= "skipped" then
      count_failure(run, {
        printer = text(printer.id),
        timestamp = text(event.timestamp),
        outcome = "failed",
        message = outcome.message,
      })
      -- Keep the watermark at the last event handled, so this one is tried
      -- again and none already recorded is sent twice.
      return nil
    end
    if outcome.outcome == "written" then
      run.result.counts.events = run.result.counts.events + 1
      record.last_phase = outcome.phase
    end
    record.status_watermark = event.timestamp
  end

  record.status_watermark = to
  return nil
end

local function jobs_start(run, record)
  if record.jobs_watermark ~= nil then return run.durst.epoch_ms(record.jobs_watermark) end
  local start_from = text(run.config.start_from)
  if start_from ~= nil then return run.durst.epoch_ms(start_from .. "T00:00:00Z") end
  return run.now_ms - FIRST_RUN_LOOKBACK_MS
end

-- One printer's scheduled work. Returns a stop reason, or nil when done.
local function sync_printer(run, printer, state)
  local config = run.config
  local work_center_id, created = run.printers.work_center(printer, run.mapper, config.create_work_centers == true)
  if created then
    run.result.counts.work_centers_created = run.result.counts.work_centers_created + 1
  end

  local record = state.printer(printer.id)
  local durst = run.durst

  -- Carry on with a window a run stopped part-way through, else the next.
  local from, to, after
  local cursor = record.jobs_cursor
  if type(cursor) == "table" and text(cursor.from) and text(cursor.to) and text(cursor.after) then
    from, to, after = cursor.from, cursor.to, cursor.after
  else
    local overlap = (config.overlap_minutes or DEFAULT_OVERLAP_MINUTES) * MINUTE_MS
    local from_ms = jobs_start(run, record) - overlap
    from = durst.iso_minute(from_ms)
    to = durst.iso_minute(math.min(run.now_ms, from_ms + MAX_JOBS_WINDOW_MS))
  end

  local ok, reason, resume = pcall(report_jobs, run, printer, work_center_id, from, to, after)
  if not ok then
    -- A saved page that cannot be read (its cursor may have expired) must
    -- not stop the printer for good: start the window again next time.
    if after ~= nil then
      record.jobs_cursor = nil
      state.save_printer(printer.id, record)
    end
    error(reason, 0)
  end
  if reason ~= nil then
    if resume ~= nil then
      record.jobs_cursor = { from = from, to = to, after = resume }
      state.save_printer(printer.id, record)
    end
    return reason
  end
  record.jobs_cursor = nil
  record.jobs_watermark = to

  if config.sync_status ~= false and work_center_id ~= nil then
    reason = sync_status(run, printer, work_center_id, record)
    if reason ~= nil then return reason end
  end

  state.save_printer(printer.id, record)
  return nil
end

function M.fleet(config, options)
  local run = new_run(config, options or {})
  local state = ctx.script.load("state")

  local printers, reason = run.client:printers()
  if printers == nil then
    run.result.stopped = reason
    return run.result
  end
  if #printers == 0 then return run.result end

  local start = state.next_index() % #printers
  for offset = 0, #printers - 1 do
    local index = (start + offset) % #printers
    local printer = printers[index + 1]

    if out_of_time(run) then
      run.result.stopped = "time_budget"
      state.save_next_index(index)
      break
    end

    -- One printer failing does not stop the others; its watermarks stay
    -- where they were.
    local before = run.client.requests or 0
    local ok, stopped = pcall(sync_printer, run, printer, state)
    if not ok then
      count_failure(run, { printer = text(printer.id), outcome = "failed", message = tostring(stopped) })
    elseif stopped ~= nil then
      run.result.stopped = stopped
      if (run.client.requests or 0) == before then
        -- Stopped before asking Durst anything for this printer: the next
        -- run starts with it, or it would be skipped for a whole lap.
        state.save_next_index(index)
      else
        -- It used some of the budget and could not finish. The next run
        -- starts after it, so one printer that cannot finish never holds up
        -- the others; it is retried on its turn.
        state.save_next_index((index + 1) % #printers)
      end
      break
    end
    state.save_next_index((index + 1) % #printers)
  end

  return run.result
end

local function parse_day(value, name)
  if type(value) ~= "string" or string.match(value, "^%d%d%d%d%-%d%d%-%d%d$") == nil then
    error("durst: " .. name .. " must be YYYY-MM-DD")
  end
  return value
end

-- options: write (false only previews), printer (Durst ID or system number).
function M.range(config, from_date, to_date, options)
  options = options or {}
  local from_iso = parse_day(from_date, "from_date") .. "T00:00:00Z"
  parse_day(to_date, "to_date")
  if from_date > to_date then error("durst: from_date must not be after to_date") end

  local run = new_run(config, options)
  -- Through the end of to_date: Durst's range is inclusive, so the next
  -- midnight; a job reported twice is recognised by its source identity.
  local to_iso = run.durst.iso_minute(run.durst.epoch_ms(to_date .. "T00:00:00Z") + 24 * 3600000)
  run.result.from_date = from_date
  run.result.to_date = to_date

  local printers, reason = run.client:printers()
  if printers == nil then
    run.result.stopped = reason
    return run.result
  end

  local selected = {}
  for _, printer in ipairs(printers) do
    if options.printer == nil or options.printer == printer.id or options.printer == text(printer.systemNumber) then
      table.insert(selected, printer)
    end
  end
  if options.printer ~= nil and #selected == 0 then
    error("durst: no printer " .. tostring(options.printer))
  end

  for _, printer in ipairs(selected) do
    if out_of_time(run) then
      run.result.stopped = "time_budget"
      break
    end
    local work_center_id = run.printers.work_center(printer, run.mapper, false)
    local stopped, resume = report_jobs(run, printer, work_center_id, from_iso, to_iso, options.after)
    if stopped ~= nil then
      run.result.stopped = stopped
      -- With one printer, where to carry on: pass it back as after.
      if options.printer ~= nil then run.result.next_after = resume or options.after end
      break
    end
  end

  return run.result
end

local DAY_MS = 24 * 3600000

-- The status key that decides whether an event changes anything.
local function status_key(event)
  return tostring(event.status) .. "|" .. tostring(text(event.customStatus) or "")
end

-- Sends one page of events in time order. Returns a stop reason when out of
-- time part-way (the page is then read again: nothing it sent is resent).
local function backfill_page(run, printer, work_center_id, items, upper_ms, state_in_force)
  local durst = run.durst
  local counts = run.result.counts

  local timed = {}
  for _, event in ipairs(items) do
    local stamp = text(event.timestamp)
    if stamp ~= nil then
      local ms = durst.epoch_ms(stamp)
      if ms <= upper_ms and ms >= run.lower_ms then table.insert(timed, { ms = ms, event = event }) end
    end
  end
  table.sort(timed, function(a, b) return a.ms < b.ms end)
  counts.rows = counts.rows + #timed
  if #timed == 0 then return nil end

  -- What Cococo has across the page, and what was in force before it.
  local first_iso, last_iso = text(timed[1].event.timestamp), text(timed[#timed].event.timestamp)
  local current = state_in_force.current
  if current == nil and not state_in_force.looked then
    local before = run.cococo.status_before(work_center_id, first_iso)
    if before ~= nil then current = { key = status_key(before), phase = before.toPhase } end
    state_in_force.looked = true
  end
  local existing = run.cococo.status_events(work_center_id, first_iso, last_iso)
  local next_existing = 1

  for _, entry in ipairs(timed) do
    if out_of_time(run) then
      state_in_force.current = current
      return "time_budget"
    end
    -- Cococo's own events up to this moment set what is in force.
    local held = nil
    while next_existing <= #existing and durst.epoch_ms(existing[next_existing].timestamp) <= entry.ms do
      local e = existing[next_existing]
      current = { key = status_key(e), phase = e.toPhase }
      if durst.epoch_ms(e.timestamp) == entry.ms then held = e end
      next_existing = next_existing + 1
    end

    if held ~= nil then
      counts.skipped = counts.skipped + 1
    else
      local event = entry.event
      local sent, outcome = pcall(function()
        local input = run.status_mapping.build(event, {
          work_center_id = work_center_id,
          from_phase = current and current.phase or nil,
        })
        local mapped = input and run.mapper.map_status(event, printer, input)
        if not mapped then return { outcome = "skipped" } end
        if current ~= nil and status_key(mapped) == current.key then return { outcome = "folded" } end
        local written = run.cococo.record_status(mapped)
        written.key = status_key(mapped)
        written.phase = mapped.toPhase
        return written
      end)
      if not sent then outcome = { outcome = "failed", message = tostring(outcome) } end

      if outcome.outcome == "written" then
        counts.events = counts.events + 1
        current = { key = outcome.key, phase = outcome.phase }
      elseif outcome.outcome == "folded" then
        counts.folded = counts.folded + 1
      elseif outcome.outcome == "skipped" then
        counts.skipped = counts.skipped + 1
      else
        count_failure(run, {
          printer = text(printer.id),
          timestamp = text(event.timestamp),
          outcome = "failed",
          message = outcome.message,
        })
      end
    end
  end
  state_in_force.current = current
  return nil
end

-- options: printer (required: Durst ID or system number), after (a cursor
-- from an earlier result's next_after), now_ms, clock_ms.
function M.status_range(config, from_date, to_date, options)
  options = options or {}
  parse_day(from_date, "from_date")
  parse_day(to_date, "to_date")
  if from_date > to_date then error("durst: from_date must not be after to_date") end
  if text(options.printer) == nil then error("durst: a status backfill needs one printer") end

  local run = new_run(config, options)
  local durst = run.durst
  run.result.from_date = from_date
  run.result.to_date = to_date

  local printers, reason = run.client:printers()
  if printers == nil then
    run.result.stopped = reason
    run.result.next_after = options.after
    return run.result
  end
  local printer = nil
  for _, p in ipairs(printers) do
    if options.printer == p.id or options.printer == text(p.systemNumber) then printer = p end
  end
  if printer == nil then error("durst: no printer " .. tostring(options.printer)) end
  run.result.printer = text(printer.id)

  local work_center_id = run.printers.work_center(printer, run.mapper, false)
  if work_center_id == nil then error("durst: printer " .. tostring(printer.id) .. " has no work centre") end
  run.result.work_center_id = work_center_id

  -- Whole UTC days, and never past the live sync's position: it sends what
  -- is after its watermark, and the first run's watermark is where it began.
  local record = ctx.script.load("state").printer(printer.id)
  local lag = (config.status_lag_minutes or DEFAULT_STATUS_LAG_MINUTES) * MINUTE_MS
  local live_ms = record.status_watermark and durst.epoch_ms(record.status_watermark) or (run.now_ms - lag)
  run.lower_ms = durst.epoch_ms(from_date .. "T00:00:00Z")
  local upper_ms = math.min(durst.epoch_ms(to_date .. "T00:00:00Z") + DAY_MS - 1, live_ms)
  run.result.to = record.status_watermark and upper_ms == live_ms and record.status_watermark or nil
  if upper_ms < run.lower_ms then return run.result end

  -- Durst's range is inclusive and in whole minutes; events past upper_ms
  -- are dropped.
  local from_iso = durst.iso_minute(run.lower_ms)
  local to_iso = durst.iso_minute(upper_ms + MINUTE_MS - 1)
  local in_force = {}
  local after = options.after
  while true do
    if out_of_time(run) then
      run.result.stopped = "time_budget"
      run.result.next_after = after
      break
    end
    local page, stop = run.client:events_page(printer.id, from_iso, to_iso, after)
    if page == nil then
      run.result.stopped = stop
      run.result.next_after = after
      break
    end
    stop = backfill_page(run, printer, work_center_id, page.items or {}, upper_ms, in_force)
    if stop ~= nil then
      run.result.stopped = stop
      run.result.next_after = after
      break
    end
    local cursors = page.cursors
    local next_cursor = type(cursors) == "table" and text(cursors.after) or nil
    if next_cursor == nil then break end
    after = next_cursor
  end
  return run.result
end

return M
