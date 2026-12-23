local H = require("tests.helpers")
local check = H.check
require("straps").setup({})
local registry = require("straps.registry")
local transport
local root, old_path, original_system
local key = 'secret-"\\token'

local function write(path, text) vim.fn.writefile(vim.split(text, "\n", { plain = true }), root .. "/" .. path) end
local function read(path) return table.concat(vim.fn.readfile(root .. "/" .. path), "\n") end
local function response(n, message, extra)
  write("response." .. n, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" .. (extra or "") .. "\r\n" .. vim.json.encode(message))
end
local function prepare(session)
  response(1, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } },
    session and "Mcp-Session-Id: session-test\r\n" or nil)
  write("response.2", "HTTP/1.1 202 Accepted\r\n\r\n")
  response(3, { jsonrpc = "2.0", id = 2, result = { content = { { type = "text", text = "Title\nhttps://example.com\n# Markdown" } } } })
  write("response.4", "HTTP/1.1 204 No Content\r\n\r\n")
end
local function run(options, cancel_at, context)
  options = vim.tbl_extend("force", { api_key = function() return key end, timeout_ms = 1500 }, options or {})
  local handlers, cancelled, done, ok, result = {}, false, false, nil, nil
  local ctx = { bufnr = 0, cancelled = function() return cancelled end }
  ctx.on_cancel = function(fn) handlers[#handlers + 1] = fn end
  ctx.await = function(start)
    local co = coroutine.running()
    local resolved = false
    start(function(value)
      if resolved then return end
      resolved = true
      vim.schedule(function() assert(coroutine.resume(co, value)) end)
    end)
    local value = coroutine.yield()
    handlers = {}
    return value
  end
  if context then context(ctx) end
  if cancel_at then
    local function cancel_when_ready()
      if done then return end
      if type(cancel_at) == "function" and not cancel_at() then vim.defer_fn(cancel_when_ready, 5); return end
      cancelled = true
      for _, fn in ipairs(handlers) do fn() end
    end
    vim.defer_fn(cancel_when_ready, type(cancel_at) == "number" and cancel_at or 5)
  end
  local co = coroutine.create(function()
    ok, result = pcall(transport.call, "kagi_search_fetch", { query = "hello" }, options, ctx)
    done = true
  end)
  assert(coroutine.resume(co))
  assert(vim.wait(math.max(4000, options.timeout_ms + 2500), function() return done end, 5), "transport test did not finish")
  return ok, result
end
local function failed(fragment, options, cancel_at)
  local ok, text = run(options, cancel_at)
  check(not ok and text:find(fragment, 1, true) ~= nil, "error contains " .. fragment .. ": " .. tostring(text))
  return text
end
local function idle()
  check(registry.subprocess_state().in_flight == 0, "all subprocess slots released")
  check(#registry.subprocess_state().waiters == 0, "all queued subprocess waiters removed")
end

describe("Kagi transport", function()
  before_each(function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    local fixture = vim.fn.getcwd() .. "/tests/transport_curl.sh"
    local source = table.concat(vim.fn.readfile(fixture), "\n"):gsub("#!/usr/bin/env bash", "#!" .. vim.fn.exepath("bash"), 1)
    write("curl", source)
    vim.fn.setfperm(root .. "/curl", "rwx------")
    old_path = vim.env.PATH
    vim.env.PATH = root .. ":" .. old_path
    vim.env.STRAPS_KAGI_TRANSPORT_FIXTURE = root
    original_system = vim.system
    package.loaded["straps_kagi.transport"] = nil
    transport = require("straps_kagi.transport")
    prepare()
  end)
  after_each(function()
    vim.system = original_system
    vim.env.PATH = old_path
    vim.env.STRAPS_KAGI_TRANSPORT_FIXTURE = nil
    vim.fn.delete(root, "rf")
  end)

  it("preserves text and supplies auth and request only through stdin", function()
    local ok, text = run()
    check(ok and text == "Title\nhttps://example.com\n# Markdown", "tool text preserved")
    check(read("argv.1"):find(key, 1, true) == nil, "credential absent from argv")
    check(read("argv.1"):find("--config\n-", 1, true) ~= nil, "curl reads stdin configuration")
    check(read("stdin.1"):find('Authorization: Bearer secret-\\"\\\\token', 1, true) ~= nil, "credential config escaped")
    check(read("stdin.3"):find("tools/call", 1, true) ~= nil, "tool call sent")
    check(read("count") == "3", "one initialization and one tool call")
    idle()
  end)

  local function tool_response(n, id, text)
    response(n, { jsonrpc = "2.0", id = id, result = { content = { { type = "text", text = text } } } })
  end

  it("keeps the session after success and sends one request for the next call", function()
    prepare(true)
    check(run(), "session call succeeds")
    check(read("stdin.3"):find("Mcp-Session-Id: session-test", 1, true) ~= nil, "session propagated")
    check(read("count") == "3", "successful session kept")
    tool_response(4, 3, "second")
    local ok, text = run()
    check(ok and text == "second", "reused session call succeeds")
    check(read("count") == "4", "second call sends one request")
    check(read("stdin.4"):find("tools/call", 1, true) ~= nil, "second request calls the tool")
    check(read("stdin.4"):find('\\"id\\":3', 1, true) ~= nil, "request ID unused in this session")
    check(read("stdin.4"):find("Mcp-Session-Id: session-test", 1, true) ~= nil, "second request carries the session")
    idle()
  end)

  it("skips initialization on the next call when the server assigns no session", function()
    check(run(), "first call succeeds")
    tool_response(4, 3, "second")
    local ok, text = run()
    check(ok and text == "second" and read("count") == "4", "second call sends one request")
    check(read("stdin.4"):find("Mcp-Session-Id", 1, true) == nil, "no session header invented")
    idle()
  end)

  it("starts a new session once when the server ended the kept one", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("response.4", "HTTP/1.1 404 Not Found\r\n\r\ngone")
    response(5, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } }, "Mcp-Session-Id: session-new\r\n")
    write("response.6", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(7, 2, "renewed")
    local ok, text = run()
    check(ok and text == "renewed", "call succeeds in the new session: " .. tostring(text))
    check(read("count") == "7", "one new initialization and one new tool call")
    check(read("stdin.7"):find("Mcp-Session-Id: session-new", 1, true) ~= nil, "new session used")
    tool_response(8, 3, "kept")
    ok, text = run()
    check(ok and text == "kept" and read("stdin.8"):find("session-new", 1, true) ~= nil, "new session kept")
    idle()
  end)

  it("does not retry a 404 in a new session", function()
    prepare(true)
    write("response.3", "HTTP/1.1 404 Not Found\r\n\r\ngone")
    failed("HTTP 404")
    check(read("count") == "4", "tool call sent once, then the session is deleted")
    idle()
  end)

  it("does not repeat the tool call when the reply to a server request gets a 404", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("response.4", 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'
      .. 'data: {"jsonrpc":"2.0","id":99,"method":"ping"}\n\n')
    write("response.5", "HTTP/1.1 404 Not Found\r\n\r\ngone")
    write("response.6", "HTTP/1.1 404 Not Found\r\n\r\ngone")
    local text = failed("HTTP 404")
    check(text:find("session cleanup failed: HTTP 404", 1, true) ~= nil, "cleanup status reported")
    check(read("count") == "6" and read("stdin.6"):find('request = "DELETE"', 1, true) ~= nil, "no new session started")
    idle()
  end)

  it("does not repeat a 404 on a kept connection without a session", function()
    check(run(), "first call succeeds")
    write("response.4", "HTTP/1.1 404 Not Found\r\n\r\ngone")
    failed("HTTP 404")
    check(read("count") == "4", "tool call sent once")
    idle()
  end)

  it("forgets the kept session when a call that uses it is cancelled", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("wait.4", "")
    failed("cancelled", nil, function() return read("count") == "4" end)
    response(5, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } })
    write("response.6", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(7, 2, "fresh")
    local ok, text = run()
    check(ok and text == "fresh" and read("stdin.5"):find("initialize", 1, true) ~= nil, "next call initializes")
    idle()
  end)

  local function call_that_never_resumes()
    local handlers = {}
    local co = coroutine.create(function()
      transport.call("kagi_search_fetch", { query = "q" }, { api_key = function() return key end, timeout_ms = 3000 }, {
        bufnr = 0, cancelled = function() return false end, on_cancel = function(fn) handlers[#handlers + 1] = fn end,
        await = function(begin) begin(function() end); return coroutine.yield() end,
      })
    end)
    assert(coroutine.resume(co))
    return handlers
  end

  it("keeps the session when a finished call's cancel handlers run", function()
    prepare(true)
    local handlers = {}
    check(run(nil, nil, function(ctx)
      local on_cancel = ctx.on_cancel
      ctx.on_cancel = function(fn) handlers[#handlers + 1] = fn; on_cancel(fn) end
    end), "first call succeeds")
    for _, fn in ipairs(handlers) do fn() end
    tool_response(4, 3, "second")
    local ok, text = run()
    check(ok and text == "second" and read("count") == "4", "next call reuses the session")
    idle()
  end)

  it("releases the kept session when a cancelled call never resumes", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("wait.4", "")
    local handlers = call_that_never_resumes()
    assert(vim.wait(2000, function() return read("count") == "4" end, 5), "request did not start")
    for _, fn in ipairs(handlers) do fn() end
    response(5, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } })
    write("response.6", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(7, 2, "fresh")
    local ok, text = run()
    check(ok and text == "fresh" and read("stdin.5"):find("initialize", 1, true) ~= nil, "next call initializes")
    idle()
  end)

  it("does not retry other failures and forgets the kept session", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("response.4", "HTTP/1.1 503 Unavailable\r\n\r\nbusy")
    write("response.5", "HTTP/1.1 204 No Content\r\n\r\n")
    failed("HTTP 503")
    check(read("count") == "5", "failed call not repeated")
    check(read("stdin.5"):find('request = "DELETE"', 1, true) ~= nil, "failed session deleted")
    response(6, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } })
    write("response.7", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(8, 2, "fresh")
    local ok, text = run()
    check(ok and text == "fresh" and read("stdin.6"):find("initialize", 1, true) ~= nil, "next call initializes")
    idle()
  end)

  it("does not send one key's session with another key", function()
    prepare(true)
    check(run(), "first call succeeds")
    response(4, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } })
    write("response.5", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(6, 2, "other")
    local ok, text = run({ api_key = function() return "other-key" end })
    check(ok and text == "other", "other key call succeeds")
    check(read("stdin.4"):find("initialize", 1, true) ~= nil, "other key initializes")
    check(read("stdin.6"):find("session-test", 1, true) == nil, "session stays with its key")
    tool_response(7, 3, "again")
    ok, text = run({ api_key = function() return "other-key" end })
    check(ok and text == "again" and read("count") == "7", "the latest key's connection is kept")
    idle()
  end)

  local function overlapping_calls()
    local held, results = {}, {}
    local real = vim.system
    vim.system = function(argv, opts, on_exit)
      return real(argv, opts, function(out) held[#held + 1] = function() on_exit(out) end end)
    end
    local function start(i)
      local co = coroutine.create(function()
        local self = coroutine.running()
        local ctx = { bufnr = 0, cancelled = function() return false end, on_cancel = function() end }
        ctx.await = function(begin)
          begin(function(value) vim.schedule(function() assert(coroutine.resume(self, value)) end) end)
          return coroutine.yield()
        end
        results[i] = { pcall(transport.call, "kagi_search_fetch", { query = "q" },
          { api_key = function() return key end, timeout_ms = 3000 }, ctx) }
      end)
      assert(coroutine.resume(co))
    end
    local function wait_for(count)
      assert(vim.wait(2000, function() return #held == count end, 5), "expected " .. count .. " finished requests, got " .. #held)
    end
    local function wait_result(i)
      assert(vim.wait(2000, function() return results[i] ~= nil end, 5), "call " .. i .. " did not finish")
      return unpack(results[i])
    end
    return start, held, wait_for, wait_result
  end

  it("keeps a session alive while another call uses it", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("response.4", "HTTP/1.1 503 Unavailable\r\n\r\nbusy")
    tool_response(5, 4, "slow")
    local start, held, wait_for, wait_result = overlapping_calls()
    start(1); wait_for(1)
    start(2); wait_for(2)
    held[1]()
    check(not wait_result(1) and read("count") == "5", "failing call leaves the session in use alone")
    held[2]()
    local ok, text = wait_result(2)
    check(ok and text == "slow", "concurrent call succeeds: " .. tostring(text))
    check(read("count") == "5", "session that still answers is kept")
    idle()
  end)

  it("deletes a failed session after another call on it was cancelled and never resumed", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("wait.4", "")
    write("response.5", "HTTP/1.1 503 Unavailable\r\n\r\nbusy")
    write("response.6", "HTTP/1.1 204 No Content\r\n\r\n")
    local start, held, wait_for, wait_result = overlapping_calls()
    local handlers = call_that_never_resumes()
    assert(vim.wait(2000, function() return read("count") == "4" end, 5), "request did not start")
    start(1); wait_for(1)
    for _, fn in ipairs(handlers) do fn() end
    wait_for(2)
    held[1](); wait_for(3); held[3]()
    check(not wait_result(1), "second call fails")
    check(read("stdin.6"):find('request = "DELETE"', 1, true) ~= nil, "failed session deleted")
    idle()
  end)

  it("does not restore a session that another call found ended", function()
    prepare(true)
    check(run(), "first call succeeds")
    write("response.4", "HTTP/1.1 404 Not Found\r\n\r\ngone")
    tool_response(5, 4, "late")
    response(6, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } }, "Mcp-Session-Id: session-new\r\n")
    write("response.7", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(8, 2, "renewed")
    local start, held, wait_for, wait_result = overlapping_calls()
    start(1); wait_for(1)
    start(2); wait_for(2)
    held[1](); wait_for(3)
    held[2]()
    local ok, text = wait_result(2)
    check(ok and text == "late", "call on the ended session keeps its result: " .. tostring(text))
    held[3](); wait_for(4); held[4](); wait_for(5); held[5]()
    ok, text = wait_result(1)
    check(ok and text == "renewed" and read("count") == "8", "new session kept without a DELETE: " .. tostring(text))
    idle()
  end)

  it("deletes the extra session when two first calls overlap", function()
    local start, held, wait_for, wait_result = overlapping_calls()
    for n, name in ipairs({ "one", "two" }) do
      response(n, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "2025-06-18" } }, "Mcp-Session-Id: session-" .. name .. "\r\n")
      start(n); wait_for(n)
    end
    write("response.3", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(4, 2, "first")
    held[1](); wait_for(3); held[3](); wait_for(4); held[4]()
    check(wait_result(1), "first call succeeds")
    write("response.5", "HTTP/1.1 202 Accepted\r\n\r\n")
    tool_response(6, 2, "second")
    write("response.7", "HTTP/1.1 500 Failure\r\n\r\nfailed " .. key)
    held[2](); wait_for(5); held[5](); wait_for(6); held[6](); wait_for(7); held[7]()
    local ok, text = wait_result(2)
    check(ok and text == "second\n[session cleanup failed: HTTP 500: failed [REDACTED]\n]", "result kept with cleanup note: " .. tostring(text))
    check(read("stdin.7"):find('request = "DELETE"', 1, true) ~= nil, "extra session deleted")
    check(read("stdin.7"):find("session-two", 1, true) ~= nil, "kept session not deleted")
    idle()
  end)

  it("reports cleanup failures without retrying the tool", function()
    prepare(true)
    response(3, { jsonrpc = "2.0", id = 2, error = { code = -32001, message = "failure" } })
    write("response.4", "HTTP/1.1 500 Failure\r\n\r\nfailed")
    local text = failed("JSON-RPC error -32001")
    check(text:find("session cleanup failed: HTTP 500", 1, true) ~= nil, "cleanup failure reported")
    check(read("count") == "4", "tool not retried for cleanup failure")
    idle()
  end)

  it("accepts SSE notifications, correlated responses and rejects server requests", function()
    write("response.3", 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'
      .. ': ping\n\ndata: {"jsonrpc":"2.0","method":"notifications/message"}\n\n'
      .. 'data: {"jsonrpc":"2.0","id":99,"method":"sampling/createMessage"}\n\n'
      .. 'event: message\ndata: {"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"SSE"}]}}\n\n')
    local ok, text = run()
    check(ok and text == "SSE", "SSE tool content returned")
    check(read("stdin.4"):find("-32601", 1, true) ~= nil, "unsupported request receives protocol error")
    check(read("stdin.4"):find('\\"id\\":99', 1, true) ~= nil, "protocol error correlates server request")
    idle()
  end)

  it("finishes SSE after the correlated response without awaiting EOF", function()
    write("response.3", 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'
      .. 'data: {"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"stream done"}]}}\n\n')
    write("waitafter.3", "")
    local ok, text = run({ timeout_ms = 500 })
    check(ok and text == "stream done", "correlated SSE response completes an open stream")
    idle()
  end)

  it("scans split long SSE lines without blocking or completing before the delimiter", function()
    local text = string.rep("x", 32768)
    local data = 'data: ' .. vim.json.encode({ jsonrpc = "2.0", id = 2, result = { content = { { type = "text", text = text } } } })
    local kills, boundaries, elapsed = 0, {}, nil
    vim.system = function(command, options, on_exit)
      if not options.stdin:find("tools/call", 1, true) then return original_system(command, options, on_exit) end
      vim.schedule(function()
        local chunks = { "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n", data:sub(1, 32768),
          data:sub(32769), "\r", "\n", "\r", "\n" }
        for i, chunk in ipairs(chunks) do
          local start = vim.uv.hrtime()
          options.stdout(nil, chunk)
          if i == 2 then elapsed = (vim.uv.hrtime() - start) / 1e6 end
          boundaries[#boundaries + 1] = kills
        end
      end)
      return { kill = function() kills = kills + 1 end }
    end
    local ok, result = run({ timeout_ms = 20000, max_output_bytes = 40000 })
    print("INCOMPLETE_CALLBACK_MS=" .. tostring(elapsed))
    check(elapsed ~= nil and elapsed < 500, "incomplete long SSE callback stays below 500ms")
    check(vim.deep_equal(boundaries, { 0, 0, 0, 0, 0, 0, 1 }), "SSE waits for the complete split CRLF blank delimiter")
    check(ok and result == text, "split long SSE content preserved without awaiting EOF")
    idle()
  end)

  it("parses SSE headers and events delivered one byte at a time", function()
    local kills, decodes = 0, 0
    local original_decode = vim.json.decode
    vim.system = function(command, options, on_exit)
      if not options.stdin:find("tools/call", 1, true) then return original_system(command, options, on_exit) end
      vim.schedule(function()
        local raw = 'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'
          .. 'data: {"jsonrpc":"2.0","method":"notifications/message"}\r\n\r\n'
          .. ': ping\r\n\r\ndata: {"jsonrpc":"2.0","id":2,\r\ndata: "result":{"content":[{"type":"text","text":"bytewise"}]}}\r\n\r\n'
        vim.json.decode = function(text, ...)
          decodes = decodes + 1
          return original_decode(text, ...)
        end
        for i = 1, #raw do options.stdout(nil, raw:sub(i, i)) end
        vim.json.decode = original_decode
      end)
      return { kill = function() kills = kills + 1 end }
    end
    local ok, text = run()
    vim.json.decode = original_decode
    check(ok and text == "bytewise", "bytewise headers and multiline event preserve content")
    check(kills == 1, "bytewise correlated response stops the open stream once")
    check(decodes == 2, "stream scanner decodes each completed event once")
    idle()
  end)

  it("joins multiline SSE data and decodes the final unterminated event at EOF", function()
    local kills = 0
    vim.system = function(command, options, on_exit)
      if not options.stdin:find("tools/call", 1, true) then return original_system(command, options, on_exit) end
      vim.schedule(function()
        options.stdout(nil, 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'
          .. 'data: {"jsonrpc":"2.0","id":2,\r\ndata: "result":{"content":[{"type":"text","text":"EOF joined"}]}}')
        on_exit({ code = 0 })
      end)
      return { kill = function() kills = kills + 1 end }
    end
    local ok, text = run()
    check(kills == 0, "unterminated SSE event waits for EOF")
    check(ok and text == "EOF joined", "multiline unterminated SSE data decoded at EOF")
    idle()
  end)

  it("finishes an open SSE stream after informational HTTP headers", function()
    write("response.3", 'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'
      .. 'data: {"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"continued stream"}]}}\n\n')
    write("waitafter.3", "")
    local ok, text = run({ timeout_ms = 150 })
    check(ok and text == "continued stream", "informational headers allow open SSE completion")
    idle()
  end)

  for _, kind in ipairs({ "HTTP", "tool", "JSON-RPC", "failed cleanup" }) do
    it("bounds sanitized " .. kind .. " failures including their prefix", function()
      local message = key .. string.rep("é", 80)
      if kind == "HTTP" then write("response.3", "HTTP/1.1 500 Failure\r\n\r\n" .. message)
      elseif kind == "tool" then
        response(3, { jsonrpc = "2.0", id = 2, result = { isError = true, content = { { type = "text", text = message } } } })
      elseif kind == "JSON-RPC" then
        response(3, { jsonrpc = "2.0", id = 2, error = { code = -32000, message = message } })
      else
        prepare(true)
        response(3, { jsonrpc = "2.0", id = 2, error = { code = -32000, message = message } })
        write("response.4", "HTTP/1.1 500 Failure\r\n\r\n" .. message)
      end
      local ok, text = run({ max_output_bytes = 74 })
      check(not ok, kind .. " preserves failure")
      check(#text <= 74, kind .. " failure obeys output cap")
      check(text:sub(-19) == "\n[output truncated]", kind .. " failure retains full marker")
      check(text:find(key, 1, true) == nil, kind .. " failure redacts credential")
      check(text:find("[REDACTED]", 1, true) ~= nil, kind .. " failure sanitizes before truncation")
      check(pcall(vim.str_utfindex, text, "utf-32", #text, true), kind .. " failure remains UTF-8")
      check(text:sub(1, 6) == "kagi: ", kind .. " failure includes prefix within cap")
      idle()
    end)
  end

  it("rejects output caps too small for a complete marker", function()
    failed("invalid max_output_bytes", { max_output_bytes = 1 })
    check(vim.fn.filereadable(root .. "/count") == 0, "invalid output cap prevents spawn")
    idle()
  end)

  for _, content in ipairs({ { type = "text", text = "not a list" }, vim.empty_dict() }) do
    it("rejects object-shaped tool content " .. vim.json.encode(content), function()
      response(3, { jsonrpc = "2.0", id = 2, result = { content = content } })
      failed("invalid tool content")
      idle()
    end)
  end

  for _, stage in ipairs({ "encoding", "guard", "await", "start" }) do
    it("releases admission when " .. stage .. " raises before spawning", function()
      local original_encode, original_try = vim.json.encode, registry.try_call
      local release, held_checks = nil, 0
      registry.try_call = function(name, ...)
        local value = original_try(name, ...)
        if name == "fn.subprocess_acquire" then release = value end
        return value
      end
      if stage == "encoding" then vim.json.encode = function() error("encoding failure", 0) end end
      local ok, text = run(nil, nil, function(ctx)
        if stage == "guard" then
          ctx.cancelled = function()
            if registry.subprocess_state().in_flight > 0 then held_checks = held_checks + 1 end
            return held_checks >= 2
          end
        elseif stage == "await" then ctx.await = function() error("await failure", 0) end
        elseif stage == "start" then ctx.on_cancel = function() error("start failure", 0) end end
      end)
      vim.json.encode, registry.try_call = original_encode, original_try
      local held = registry.subprocess_state().in_flight
      if release then release() end
      check(not ok and text:find(stage == "guard" and "cancelled" or stage .. " failure", 1, true) ~= nil,
        stage .. " failure reported")
      check(held == 0, stage .. " failure releases acquired slot")
      check(vim.fn.filereadable(root .. "/count") == 0, stage .. " failure prevents spawn")
      idle()
    end)
  end

  it("rejects malformed JSON", function()
    write("response.3", "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{")
    failed("malformed JSON response")
    idle()
  end)

  it("rejects response ID mismatches", function()
    response(3, { jsonrpc = "2.0", id = 44, result = {} })
    failed("ID mismatch")
    idle()
  end)

  it("rejects unsupported protocols before tool invocation", function()
    response(1, { jsonrpc = "2.0", id = 1, result = { protocolVersion = "1999-01-01" } })
    failed("unsupported MCP protocol")
    check(read("count") == "1", "no tool call after failed negotiation")
    idle()
  end)

  it("preserves explicit tool errors and redacts echoed credentials", function()
    response(3, { jsonrpc = "2.0", id = 2, result = { isError = true, content = { { type = "text", text = "denied " .. key } } } })
    local text = failed("tool error: denied [REDACTED]")
    check(text:find(key, 1, true) == nil, "credential removed from tool error")
    idle()
  end)

  it("redacts HTTP errors", function()
    write("response.3", "HTTP/1.1 401 Denied\r\n\r\n" .. key)
    failed("HTTP 401: [REDACTED]")
    idle()
  end)

  it("reports JSON-RPC error codes and messages", function()
    response(3, { jsonrpc = "2.0", id = 2, error = { code = -32000, message = "server " .. key } })
    failed("JSON-RPC error -32000: server [REDACTED]")
    idle()
  end)

  it("rejects non-text content", function()
    response(3, { jsonrpc = "2.0", id = 2, result = { content = { { type = "image", data = "x" } } } })
    failed("unsupported non-text")
    idle()
  end)

  it("bounds wire bytes during streaming", function()
    write("response.3", string.rep("x", 50000))
    failed("wire byte limit", { max_response_bytes = 1024 })
    idle()
  end)

  it("bounds UTF-8 output and marks truncation", function()
    response(3, { jsonrpc = "2.0", id = 2, result = { content = { { type = "text", text = string.rep("é", 80) } } } })
    local ok, text = run({ max_output_bytes = 42 })
    check(ok and #text <= 42 and text:find("[output truncated]", 1, true) ~= nil, "output byte cap and marker")
    check(pcall(vim.str_utfindex, text, "utf-32", #text, true), "truncated output remains UTF-8")
    idle()
  end)

  for _, stage in ipairs({ 1, 2, 3, 4 }) do
    it("cancels transport at lifecycle stage " .. stage, function()
      prepare(true)
      if stage == 4 then response(3, { jsonrpc = "2.0", id = 2, error = { code = -32001, message = "failure" } }) end
      write("wait." .. stage, "")
      failed("cancelled", nil, function()
        return vim.fn.filereadable(root .. "/count") == 1 and tonumber(read("count")) == stage
      end)
      check(tonumber(read("count")) == stage, "cancellation starts no further request at stage " .. stage)
      idle()
    end)
  end

  it("enforces a total process deadline", function()
    write("wait.1", "")
    failed("total deadline exceeded", { timeout_ms = 60 })
    idle()
  end)

  it("removes a timed-out admission waiter and never spawns it", function()
    registry.define({ name = "fn.subprocess_limit", kind = "fn", source = "return function() return 1 end" })
    local release = registry.call("fn.subprocess_acquire", {})
    failed("total deadline exceeded", { timeout_ms = 60 })
    check(vim.fn.filereadable(root .. "/count") == 0, "queued deadline prevents spawn")
    release()
    idle()
  end)

  it("removes a cancelled admission waiter", function()
    local release = registry.call("fn.subprocess_acquire", {})
    failed("cancelled", nil, 40)
    check(vim.fn.filereadable(root .. "/count") == 0, "queued cancellation prevents spawn")
    release()
    idle()
  end)

  it("deletes sessions after a tool error", function()
    prepare(true)
    response(3, { jsonrpc = "2.0", id = 2, error = { code = -32001, message = "failure" } })
    failed("JSON-RPC error -32001")
    check(read("stdin.4"):find('request = "DELETE"', 1, true) ~= nil, "failed tool session deleted")
    idle()
  end)

  it("uses stored defaults and validates explicit callback overrides without fallback", function()
    local credentials = require("straps_kagi.credentials")
    credentials.store("fixture-stored-key")
    local ok = run({ api_key = credentials.resolve })
    check(ok, "default resolver failed with stored fixture")
    check(read("stdin.1"):find("fixture-stored-key", 1, true) ~= nil, "stored key did not reach transport")
    credentials.store(false)
    for _, value in ipairs({ "has space", "nonascii-é", false, string.rep("x", 4097) }) do
      local before = read("count")
      local accepted = run({ api_key = function() return value end })
      check(not accepted, "invalid callback credential accepted")
      check(read("count") == before, "invalid callback spawned transport")
    end
    local accepted, failure = run({ api_key = function() error("fixture-private-callback") end })
    check(not accepted and not failure:find("fixture-private-callback", 1, true), "callback error leaked secret")
  end)

  it("rejects missing credentials before spawning", function()
    failed("KAGI_API_KEY is missing", { api_key = function() return nil end })
    check(vim.fn.filereadable(root .. "/count") == 0, "missing credential prevents spawn")
    idle()
  end)

  it("releases admission on spawn failure without leaking error details", function()
    vim.system = function() error("spawn " .. key) end
    local text = failed("could not spawn curl")
    check(text:find(key, 1, true) == nil, "spawn details cannot expose credentials")
    idle()
  end)
end)
