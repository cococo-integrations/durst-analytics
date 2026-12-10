local t = require("test")
local subject = require("cococo.subject")

local config = { api_key = "sample-key" }

local function respond(status, body)
  return true, { status = status, body = body, headers = {} }
end

local function page(items, after)
  return json.encode({ items = items, cursors = { after = after or json.null() } })
end

t.it("sends the bearer key and follows cursors", function()
  local requests = {}
  t.mock.host("ctx.device.http"):using(function(device, request)
    t.expect(device):eq("durst")
    table.insert(requests, request)
    if #requests == 1 then return respond(200, page({ { id = "p1" } }, "c2")) end
    return respond(200, page({ { id = "p2" } }))
  end)

  local client = subject.load().client(config)
  local printers = client:printers()

  t.expect(#printers):eq(2)
  t.expect(printers[2].id):eq("p2")
  t.expect(client.requests):eq(2)
  t.expect(requests[1].method):eq("GET")
  t.expect(requests[1].path):eq("/api/v1/printers")
  t.expect(requests[1].headers.Authorization):eq("Bearer sample-key")
  t.expect(requests[1].query.limit):eq(100)
  t.expect(requests[1].query.after == nil):eq(true)
  t.expect(requests[2].query.after):eq("c2")
end)

t.it("asks for overlapping jobs in the given range", function()
  local seen
  t.mock.host("ctx.device.http"):using(function(_, request)
    seen = request
    return respond(200, page({}))
  end)

  local jobs = subject.load().client(config):jobs("p1", "2026-01-01T00:00:00Z", "2026-01-01T01:00:00Z")

  t.expect(#jobs):eq(0)
  t.expect(seen.path):eq("/api/v1/printers/p1/jobs")
  t.expect(seen.query.from):eq("2026-01-01T00:00:00Z")
  t.expect(seen.query.to):eq("2026-01-01T01:00:00Z")
  t.expect(seen.query.rangeMode):eq("overlap")
end)

t.it("reads printer events in the given range", function()
  local seen
  t.mock.host("ctx.device.http"):using(function(_, request)
    seen = request
    return respond(200, page({ { timestamp = "2026-01-01T00:10:00Z" } }))
  end)

  local events = subject.load().client(config):events("p1", "2026-01-01T00:00:00Z", "2026-01-01T01:00:00Z")

  t.expect(#events):eq(1)
  t.expect(seen.path):eq("/api/v1/printers/p1/events")
  t.expect(seen.query.from):eq("2026-01-01T00:00:00Z")
  t.expect(seen.query.rangeMode == nil):eq(true)
end)

t.it("stops on 429 without raising", function()
  t.mock.host("ctx.device.http"):using(function() return respond(429, "") end)

  local printers, reason = subject.load().client(config):printers()

  t.expect(printers == nil):eq(true)
  t.expect(reason):eq("rate_limited")
end)

local function endless()
  t.mock.host("ctx.device.http"):using(function() return respond(200, page({ { id = "p" } }, "more")) end)
end

t.it("stops at requests_per_minute: one run a minute makes at most that many", function()
  endless()
  local client = subject.load().client({ api_key = "sample-key", requests_per_minute = 12 })
  local printers, reason = client:printers()

  t.expect(printers == nil):eq(true)
  t.expect(reason):eq("request_budget")
  t.expect(client.requests):eq(12)
end)

t.it("makes 30 requests a run when requests_per_minute is unset, half Durst's 60", function()
  endless()
  local client = subject.load().client(config)
  local _, reason = client:printers()
  t.expect(reason):eq("request_budget")
  t.expect(client.requests):eq(30)
end)

t.it("refuses a requests_per_minute outside 1 to 60", function()
  local durst = subject.load()
  t.expect(pcall(durst.client, { api_key = "k", requests_per_minute = 0 })):eq(false)
  t.expect(pcall(durst.client, { api_key = "k", requests_per_minute = 61 })):eq(false)
  t.expect(pcall(durst.client, { api_key = "k", requests_per_minute = 2.5 })):eq(false)
  t.expect(pcall(durst.client, { api_key = "k", requests_per_minute = 60 })):eq(true)
end)

t.it("raises on other failures", function()
  t.mock.host("ctx.device.http"):using(function() return respond(401, "{}") end)
  local client = subject.load().client(config)
  t.expect(pcall(client.printers, client)):eq(false)

  t.mock.host("ctx.device.http"):using(function() return respond(200, "not json") end)
  client = subject.load().client(config)
  t.expect(pcall(client.printers, client)):eq(false)
end)

t.it("refuses to run without an API key", function()
  t.expect(pcall(subject.load().client, {})):eq(false)
end)

t.it("formats whole minutes in UTC", function()
  local durst = subject.load()
  t.expect(durst.iso_minute(durst.epoch_ms("2026-03-01T10:22:47Z"))):eq("2026-03-01T10:22:00Z")
  t.expect(durst.epoch_ms("2026-03-01T10:22:00Z") - durst.epoch_ms("2026-03-01T10:21:00Z")):eq(60000)
end)

t.it("stops when Durst says no requests remain", function()
  t.mock.host("ctx.device.http"):using(function()
    return true, { status = 200, body = page({ { id = "p" } }, "more"), headers = { ["RateLimit-Remaining"] = "0" } }
  end)

  local client = subject.load().client(config)
  local printers, reason = client:printers()

  t.expect(printers == nil):eq(true)
  t.expect(reason):eq("rate_limited")
  t.expect(client.requests):eq(1)
end)

t.it("returns one page's body undecoded", function()
  local seen
  t.mock.host("ctx.device.http"):using(function(_, request)
    seen = request
    return respond(200, '{"items":[{"id":"p1","odd":1}],"cursors":{}}')
  end)
  local page = subject.load().client(config):raw("/api/v1/printers", { limit = 100, after = "c2" })
  t.expect(page.status):eq(200)
  t.expect(page.body):eq('{"items":[{"id":"p1","odd":1}],"cursors":{}}')
  t.expect(seen.query.after):eq("c2")
  t.expect(seen.headers.Authorization):eq("Bearer sample-key")
end)

t.it("returns an error body undecoded instead of raising", function()
  t.mock.host("ctx.device.http"):using(function() return respond(401, "not json") end)
  local page = subject.load().client(config):raw("/api/v1/printers")
  t.expect(page.status):eq(401)
  t.expect(page.body):eq("not json")
end)

t.it("stops a raw read when rate limited", function()
  t.mock.host("ctx.device.http"):using(function() return respond(429, "") end)
  local page, reason = subject.load().client(config):raw("/api/v1/printers")
  t.expect(page == nil):eq(true)
  t.expect(reason):eq("rate_limited")
end)

t.it("returns Durst's rate-limit headers with a raw read", function()
  t.mock.host("ctx.device.http"):using(function()
    return true, { status = 200, body = "{}", headers = {
      ["RateLimit-Remaining"] = "3", ["ratelimit-policy"] = "5;w=1, 60;w=60", ["Content-Type"] = "application/json" } }
  end)
  local page = subject.load().client(config):raw("/api/v1/printers")
  t.expect(page.rate["ratelimit-remaining"]):eq("3")
  t.expect(page.rate["ratelimit-policy"]):eq("5;w=1, 60;w=60")
  t.expect(page.rate["content-type"] == nil):eq(true)
end)
