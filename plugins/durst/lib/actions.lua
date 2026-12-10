-- CLI commands for the Durst Analytics integration's Actions.
-- Dependencies are injected so argument handling and failure reporting can be
-- tested without invoking live integration Actions.
return function(api, emit)
  local INTEGRATION_ID = "com.wearecococo.durst-analytics"
  local commands = {}

  local query = [[query DurstInstance($id: IntegrationInstanceID!) {
    getIntegrationInstance(id: $id) { id name integrationId version status }
  }]]
  local mutation = [[mutation DurstAction($input: RunIntegrationActionInput!) {
    runIntegrationAction(input: $input) { correlationId result errors { path message } }
  }]]
  -- Full platform Query.listIntegrationInstances; the IaC schema is a subset.
  local discovery = [[query DurstInstances($after: String) {
    listIntegrationInstances(first: 100, after: $after) {
      edges { node { id name integrationId version status } }
      pageInfo { hasNextPage endCursor }
    }
  }]]

  local function instances()
    local matches, seenIds, seenPages = {}, {}, {}
    local after = json.null()
    while true do
      local data = api(discovery, { after = after })
      local page = data.listIntegrationInstances
      if type(page) ~= "table" or type(page.edges) ~= "table" or type(page.pageInfo) ~= "table" then
        error("Instance discovery returned no valid page; supply an explicit igi_... ID")
      end
      for _, edge in ipairs(page.edges) do
        local node = edge.node
        if type(node) ~= "table" or type(node.id) ~= "string" then error("Invalid instance discovery entry") end
        if node.integrationId == INTEGRATION_ID and not seenIds[node.id] then
          seenIds[node.id] = true
          matches[#matches + 1] = node
        end
      end
      if page.pageInfo.hasNextPage == false then return matches end
      local nextPage = page.pageInfo.endCursor
      if page.pageInfo.hasNextPage ~= true or type(nextPage) ~= "string" or nextPage == "" or seenPages[nextPage] then
        error("Instance discovery pagination did not advance; supply an explicit igi_... ID")
      end
      seenPages[nextPage] = true
      after = nextPage
    end
  end

  local function instance(id)
    if id == nil then
      local matches = instances()
      if #matches == 0 then error("No Durst Analytics instance found in the selected environment") end
      if #matches > 1 then
        local choices = {}
        for _, value in ipairs(matches) do
          choices[#choices + 1] = tostring(value.name or "Durst Analytics") .. " (" .. value.id .. ", " .. tostring(value.status) .. ")"
        end
        error("Multiple Durst Analytics instances found; supply an instance ID as the first argument: " .. table.concat(choices, "; "))
      end
      return matches[1]
    end
    if type(id) ~= "string" or not string.match(id, "^igi_") then
      error("Supply an integration instance ID (igi_...) as the first argument")
    end
    local data = api(query, { id = id })
    local value = data.getIntegrationInstance
    if value == nil or json.isnull(value) then error("Integration instance not found: " .. id) end
    if value.integrationId ~= INTEGRATION_ID then
      error("Instance " .. id .. " is not a Durst Analytics integration")
    end
    return value
  end

  local function present(value)
    return value ~= nil and not json.isnull(value)
  end

  local function run(id, name, input, show)
    local selected = instance(id)
    if selected.status ~= "ACTIVE" then
      error("Integration instance must be ACTIVE; current status: " .. tostring(selected.status))
    end
    local data = api(mutation, { input = { instanceId = selected.id, name = name, input = input } })
    local payload = data.runIntegrationAction
    if not present(payload) then error("Action returned no payload") end
    if type(payload.errors) == "table" and #payload.errors > 0 then
      error("Action " .. name .. " failed: " .. json.encode(payload.errors))
    end
    local result = payload.result
    if result == nil then result = json.null() end
    if show ~= nil then show(result) else emit(json.encode(result)) end
    -- The result is printed first, so its problems list is visible when the
    -- command then exits with a failure.
    if type(result) == "table" and not json.isnull(result) then
      if present(result.stopped) then
        error("Action " .. name .. " stopped early (" .. tostring(result.stopped) ..
          "); its work is not finished. Running it again is safe.")
      end
      local counts = result.counts
      if type(counts) == "table" and type(counts.failed) == "number" and counts.failed > 0 then
        error("Action " .. name .. ": " .. tostring(counts.failed) .. " failed; see problems above")
      end
    end
  end

  -- Whole UTC days, as the Actions' input schemas require.
  local function day(value, label)
    if type(value) ~= "string" then error(label .. " is required: YYYY-MM-DD") end
    local y, m, d = string.match(value, "^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if y == nil then error(label .. " must be a day, YYYY-MM-DD: " .. value) end
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    local lengths = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0) then lengths[2] = 29 end
    if m < 1 or m > 12 or d < 1 or d > lengths[m] then
      error(label .. " is not a real date: " .. value)
    end
    return value
  end

  local function range_command(name, usage)
    return function(id, from_date, to_date, printer, option)
      if from_date == nil then error("Usage: " .. usage) end
      local input = { from_date = day(from_date, "FROM_DATE"), to_date = day(to_date, "TO_DATE") }
      if input.from_date > input.to_date then error("FROM_DATE must be on or before TO_DATE") end
      if printer ~= nil then
        printer = string.trim(printer)
        if printer == "" then error("PRINTER must be a Durst printer ID or system number") end
        input.printer = printer
      end
      -- after=CURSOR carries one printer's range on from an earlier
      -- result's next_after.
      if option ~= nil then
        local cursor = string.match(option, "^after=(.+)$")
        if cursor == nil or input.printer == nil then error("Usage: " .. usage) end
        input.after = cursor
      end
      run(id, name, input)
    end
  end

  commands.instances = function() emit(json.encode(json.array(instances()))) end
  commands.status = function(id) emit(json.encode(instance(id))) end

  commands["discover-printers"] = function(id, flag)
    local input = json.object()
    if flag ~= nil then
      if flag ~= "create" and flag ~= "--create" then
        error("Usage: durst discover-printers [INSTANCE_ID] [create]")
      end
      input.create = true
    end
    run(id, "discover_printers", input)
  end

  -- Prints Durst's body exactly as sent. Re-encoding it here would turn every
  -- printer into Lua tables, which exceeds the plugin runtime's work budget.
  commands["dump-printers"] = function(id, after)
    local input = json.object()
    if after ~= nil then
      after = string.trim(after)
      if after == "" then error("Usage: durst dump-printers [INSTANCE_ID] [AFTER_CURSOR]") end
      input.after = after
    end
    run(id, "dump_printers", input, function(result)
      if type(result) ~= "table" or type(result.body) ~= "string" then
        emit(json.encode(result))
        return
      end
      emit(result.body)
      if result.status ~= 200 then error("Durst answered HTTP " .. tostring(result.status)) end
    end)
  end

  -- dump-endpoint ENDPOINT [PRINTER] [name=value...]: one raw Durst request.
  local DUMP_OPTIONS = { from = "string", to = "string", after = "string", limit = "integer",
    rangeMode = "string", isDeleted = "boolean" }
  local DUMP_USAGE = "Usage: durst dump-endpoint [INSTANCE_ID] ENDPOINT [PRINTER] [from=ISO] [to=ISO] [after=CURSOR] [limit=N] [rangeMode=MODE] [isDeleted=true|false] [--meta]"
  -- --meta prints one JSON line of status and rate-limit headers before the
  -- body, for scripts. The body itself is never re-encoded: a large one
  -- exceeds the plugin runtime's work budget.
  commands["dump-endpoint"] = function(id, ...)
    local meta, args = false, {}
    for _, arg in ipairs({ ... }) do
      if arg == "--meta" then meta = true else args[#args + 1] = arg end
    end
    local endpoint = table.remove(args, 1)
    if type(endpoint) ~= "string" or endpoint == "" or string.find(endpoint, "=", 1, true) then error(DUMP_USAGE) end
    local input = { endpoint = endpoint }
    for _, arg in ipairs(args) do
      local name, value = string.match(arg, "^([%a]+)=(.*)$")
      if name == nil then
        if input.printer ~= nil then error(DUMP_USAGE) end
        input.printer = arg
      else
        local kind = DUMP_OPTIONS[name]
        if kind == nil then error("Unknown dump-endpoint option: " .. name) end
        if kind == "integer" then
          local number = tonumber(value)
          if number == nil or number ~= math.floor(number) then error(name .. " must be a whole number") end
          value = number
        elseif kind == "boolean" then
          if value ~= "true" and value ~= "false" then error(name .. " must be true or false") end
          value = value == "true"
        end
        input[name] = value
      end
    end
    run(id, "dump_endpoint", input, function(result)
      if type(result) ~= "table" or type(result.body) ~= "string" then
        emit(json.encode(result))
        return
      end
      if meta then emit(json.encode({ status = result.status, rate = result.rate or json.object() })) end
      emit(result.body)
      if result.status ~= 200 then error("Durst answered HTTP " .. tostring(result.status)) end
    end)
  end

  commands["preview-jobs"] = range_command("preview_jobs",
    "durst preview-jobs [INSTANCE_ID] FROM_DATE TO_DATE [PRINTER [after=CURSOR]]")
  commands["sync-jobs"] = range_command("sync_jobs",
    "durst sync-jobs [INSTANCE_ID] FROM_DATE TO_DATE [PRINTER [after=CURSOR]]")

  -- sync-status FROM_DATE TO_DATE PRINTER [after=CURSOR]: one printer's
  -- status backfill; after= carries on from an earlier result's next_after.
  local STATUS_USAGE = "Usage: durst sync-status [INSTANCE_ID] FROM_DATE TO_DATE PRINTER [after=CURSOR]"
  commands["sync-status"] = function(id, from_date, to_date, printer, option)
    if from_date == nil or printer == nil then error(STATUS_USAGE) end
    local input = { from_date = day(from_date, "FROM_DATE"), to_date = day(to_date, "TO_DATE") }
    if input.from_date > input.to_date then error("FROM_DATE must be on or before TO_DATE") end
    printer = string.trim(printer)
    if printer == "" then error("PRINTER must be a Durst printer ID or system number") end
    input.printer = printer
    if option ~= nil then
      local cursor = string.match(option, "^after=(.+)$")
      if cursor == nil then error(STATUS_USAGE) end
      input.after = cursor
    end
    run(id, "sync_status", input)
  end

  commands.run = function(id, name, raw)
    if type(name) ~= "string" or name == "" then error("Usage: durst run [INSTANCE_ID] ACTION [JSON_OBJECT]") end
    local input = json.object()
    if raw ~= nil then
      if not string.match(raw, "^%s*{") then error("Action input must be a JSON object") end
      input = json.decode(raw)
    end
    run(id, name, input)
  end

  -- The instance ID is optional: a leading igi_... argument selects one,
  -- otherwise the only Durst Analytics instance is used.
  local function optional_instance(command)
    return function(first, ...)
      if type(first) == "string" and string.match(first, "^igi_") then
        return command(first, ...)
      end
      return command(nil, first, ...)
    end
  end
  for _, name in ipairs({ "discover-printers", "dump-printers", "dump-endpoint", "preview-jobs", "sync-jobs", "sync-status", "run" }) do
    commands[name] = optional_instance(commands[name])
  end
  return commands
end
