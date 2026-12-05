--- Server-Sent-Events pipeline.
---
--- Subscribes to the OpenCode `/api/event` stream, parses each event and
--- broadcasts it as an `OpencodeEvent:<type>` User autocmd while notifying an
--- optional in-process handler (used to redraw the panel live).
local client = require("opencode.client")

local M = {}

--- Whether the subscription is wanted (set by `subscribe`, cleared by
--- `unsubscribe`). Reconnection only happens while this is true.
M.subscribed = false
--- Whether a stream is currently open.
M.streaming = false
--- The running curl process, when a stream is open.
---@type vim.SystemObj?
M.stream = nil
--- Incremented on every connect/unsubscribe so stale callbacks are ignored.
M.generation = 0
--- Partial SSE bytes carried between chunks.
M.buffer = ""
--- Optional in-process handler.
M.on_event = nil
--- Optional predicate: when set, only events it accepts are dispatched.
---@type fun(ev: table): boolean?
M.filter = nil

--- Reconnection backoff, in milliseconds: the delay doubles on each failure up
--- to `retry_max_ms` and resets to `retry_initial_ms` as soon as data arrives.
M.retry_initial_ms = 1000
M.retry_max_ms = 30000
M.retry_ms = 1000
--- Pending reconnection timer, if any.
M.retry_timer = nil

--- Cancel a pending reconnection.
local function cancel_retry()
  if M.retry_timer and not M.retry_timer:is_closing() then
    M.retry_timer:stop()
    M.retry_timer:close()
  end
  M.retry_timer = nil
end

--- Open one SSE stream, re-arming on end while a subscription is still wanted.
local function connect()
  -- Every stream gets its own generation. `unsubscribe` and later reconnects
  -- bump it, so callbacks from a stream that was killed (or superseded) can
  -- never dispatch data or schedule an extra reconnection.
  local generation = M.generation + 1
  M.generation = generation
  M.streaming = true
  -- Drop any partial event left over from the previous (dead) connection.
  M.buffer = ""
  M.stream = client.stream("/api/event", {
    on_data = function(chunk)
      if generation ~= M.generation or not M.subscribed then
        return
      end
      -- Data flowing means the stream is healthy: reset the backoff.
      M.retry_ms = M.retry_initial_ms
      M.ingest(chunk)
    end,
    on_done = function()
      if generation ~= M.generation then
        return
      end
      M.streaming = false
      M.stream = nil
      if not M.subscribed then
        return
      end
      cancel_retry()
      local delay = M.retry_ms
      M.retry_ms = math.min(M.retry_ms * 2, M.retry_max_ms)
      M.retry_timer = vim.uv.new_timer()
      M.retry_timer:start(
        delay,
        0,
        vim.schedule_wrap(function()
          M.retry_timer = nil
          if generation == M.generation and M.subscribed and not M.streaming then
            connect()
          end
        end)
      )
    end,
  })
end

--- Begin (or re-arm) the SSE subscription.
---
--- Idempotent while a subscription is wanted, and automatically reconnects
--- (with exponential backoff) when the stream drops.
function M.subscribe()
  if M.subscribed then
    return
  end
  M.subscribed = true
  M.retry_ms = M.retry_initial_ms
  connect()
end

--- Stop the subscription, kill the stream and cancel any pending reconnection.
function M.unsubscribe()
  M.subscribed = false
  -- Bump the generation before killing: the exit callback of the stream we are
  -- stopping must be treated as stale and never re-arm a retry.
  M.generation = M.generation + 1
  cancel_retry()
  local stream = M.stream
  M.stream = nil
  M.streaming = false
  M.buffer = ""
  if stream then
    pcall(function()
      stream:kill(15)
    end)
  end
end

--- Dispatch a decoded event to Neovim and the in-process handler.
local function dispatch(ev)
  if type(ev) ~= "table" or type(ev.type) ~= "string" then
    return
  end
  if M.filter and not M.filter(ev) then
    return
  end
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = "OpencodeEvent:" .. ev.type,
    data = { event = ev },
  })
  if M.on_event then
    M.on_event(ev)
  end
end

--- Consume raw SSE bytes, extracting complete `data:` events.
---@param chunk string
function M.ingest(chunk)
  if type(chunk) ~= "string" or chunk == "" then
    return
  end
  M.buffer = M.buffer .. chunk
  -- SSE permits CRLF line endings. Normalise after concatenation so a CR at the
  -- end of one chunk and the LF at the start of the next are handled together.
  M.buffer = M.buffer:gsub("\r\n", "\n")
  local pending = {}
  while true do
    local tail = M.buffer:find("\n\n", 1, true)
    if not tail then
      break
    end
    local raw = M.buffer:sub(1, tail - 1)
    M.buffer = M.buffer:sub(tail + 2)
    local data = {}
    for line in raw:gmatch("[^\n]+") do
      -- `data:` may or may not be followed by a space.
      local body = line:match("^data:%s?(.*)$")
      if body then
        data[#data + 1] = body
      end
    end
    if #data > 0 then
      -- Multiple data lines are one event payload per the SSE spec.
      local ok, decoded = pcall(vim.json.decode, table.concat(data, "\n"))
      if ok and decoded then
        pending[#pending + 1] = decoded
      end
    end
  end
  if #pending > 0 then
    -- This callback arrives from the fast-event SSE stream; defer dispatch so
    -- autocmds and buffer updates run in the normal context.
    local queued = pending
    vim.schedule(function()
      for _, ev in ipairs(queued) do
        dispatch(ev)
      end
    end)
  end
end

return M
