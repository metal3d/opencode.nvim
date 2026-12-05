--- opencode.nvim — Neovim + OpenCode v2 integration.
---
--- The plugin opens the real `opencode` application in a side terminal and, on
--- top of that, can drive sessions through the OpenCode HTTP API (REST + SSE):
--- prompts, context injection, reviews, permissions and diffs. This module is
--- the public entry point.
local M = {}

local config = require("opencode.config")
local discovery = require("opencode.discovery")
local client = require("opencode.client")
local session = require("opencode.session")
local context = require("opencode.context")
local input = require("opencode.input")
local panel = require("opencode.panel")
local events = require("opencode.event")
local permission = require("opencode.permission")
local diff = require("opencode.diff")
local bindings = require("opencode.bindings")

local state = { connected = false, connecting = false, pending = {} }
M.state = state

local function notify(msg, level)
  vim.notify("opencode: " .. msg, level or vim.log.levels.ERROR)
end

--- Connect to an OpenCode server (discovery, auth and event subscription).
---
--- Concurrent calls are queued: while a connection attempt is in flight, extra
--- callbacks are held and invoked with the same result once it resolves, so no
--- caller is ever silently dropped. A failed attempt always clears the server,
--- and a watchdog bounds the whole attempt.
---@param cb? fun(err?: string)
function M.connect(cb)
  cb = cb or function() end
  if client.connected() and state.connected then
    cb(nil)
    return
  end
  if state.connecting then
    state.pending[#state.pending + 1] = cb
    return
  end
  state.connecting = true

  local opts = config.get()
  local finished = false
  local watchdog

  local function flush(err)
    if finished then
      return
    end
    finished = true
    if watchdog and not watchdog:is_closing() then
      watchdog:stop()
      watchdog:close()
    end
    state.connecting = false
    if err then
      -- Never keep a half-validated (or dead) server around.
      client.set_server(nil)
      state.connected = false
      events.unsubscribe()
    end
    local waiters = state.pending
    state.pending = {}
    cb(err)
    for _, waiter in ipairs(waiters) do
      waiter(err)
    end
  end

  -- Bound the attempt so a hung discovery/curl can never lock out future calls.
  watchdog = vim.uv.new_timer()
  if watchdog then
    watchdog:start(
      30000,
      0,
      vim.schedule_wrap(function()
        flush("connection to OpenCode timed out")
      end)
    )
  end

  local function validate(server)
    if finished then
      return
    end
    -- Probe the candidate explicitly: the shared client must stay unset until
    -- the server has actually answered.
    client.api("GET", "/api/info", nil, function(res)
      -- The watchdog (or another failure) may already have flushed this
      -- attempt. A late answer must not resurrect a server the caller was told
      -- had timed out.
      if finished then
        return
      end
      if res.err then
        flush(res.err)
        return
      end
      client.set_server(server)
      state.connected = true
      if opts.server.connect then
        -- The service is shared, and its event feed is global: only react to
        -- events belonging to this instance's directory.
        events.filter = function(ev)
          local loc = ev.location and ev.location.directory
          return loc == nil or session.same_directory(loc, vim.fn.getcwd())
        end
        -- Keep the target on the discussion the TUI is actually viewing.
        events.on_event = session.track
        events.subscribe()
      end
      -- The server is validated: the watchdog has done its job.
      if watchdog and not watchdog:is_closing() then
        watchdog:stop()
        watchdog:close()
      end
      flush(nil)
    end, server)
  end

  local function try_disco()
    local reg = discovery.read_registration()
    if reg then
      validate({ url = reg.url, password = reg.password, username = opts.server.username })
      return
    end
    discovery.start(function(start_err)
      -- The attempt may have timed out while the service was starting.
      if finished then
        return
      end
      if start_err then
        flush(start_err)
        return
      end
      local r2 = discovery.read_registration()
      if r2 then
        validate({ url = r2.url, password = r2.password, username = opts.server.username })
      else
        flush("could not start the opencode service")
      end
    end)
  end

  if opts.server.url then
    if opts.server.password then
      validate({ url = opts.server.url, password = opts.server.password, username = opts.server.username })
    else
      flush("server.url is set but server.password is missing")
    end
  else
    try_disco()
  end
end

--- Ensure a connected server and a targeted session, then run `cb`.
---@param cb fun(err?: string)
function M.ensure(cb)
  local cwd = vim.fn.getcwd()
  if client.connected() and session.matches(cwd) then
    cb(nil)
    return
  end
  M.connect(function(err)
    if err then
      cb(err)
      return
    end
    session.ensure(cwd, function(res)
      if res.err then
        cb(res.err)
        return
      end
      cb(nil)
    end)
  end)
end

--- Ensure a connection, then run `cb`.
---@param cb fun(err?: string)
local function with_target(cb)
  M.ensure(cb)
end

--- Ensure a connection and point the target at the session the TUI is viewing.
---
--- A refresh failure is not fatal: the target `ensure` resolved is kept, so an
--- API action still has a session to work with.
---@param cb fun(err?: string)
local function with_live_session(cb)
  M.ensure(function(err)
    if err then
      cb(err)
      return
    end
    session.refresh(vim.fn.getcwd(), function()
      cb(nil)
    end)
  end)
end

--- Toggle the side terminal running the OpenCode application. When possible,
--- the app opens directly in the active session (see `panel.open`).
function M.toggle()
  if panel.is_open() then
    panel.close()
    return
  end
  -- Resolve the active session first so the app can open into it. Always open,
  -- even if connecting fails (the app manages its own service discovery).
  M.ensure(function()
    panel.open()
  end)
end

--- Kill and respawn the OpenCode terminal (apply `panel.open` changes).
function M.restart()
  panel.restart()
end

--- Open a floating input popup to ask about the current context (selection or
--- cursor line).
---
--- The popup is prefilled with the context reference so you can see exactly what
--- is about to be sent: keep it to ask about the current context, clear it for an
--- open question, or replace it with something else. The caret lands after the
--- trailing space, ready for the question.
---
--- What you see is what is sent: the text is *not* re-rendered on submit, so a
--- placeholder typed by hand here goes out literally.
function M.ask()
  -- Capture the context now (we may be in visual mode and lose it in the popup).
  local ref = context.render("@this")
  -- The space after the colon matters: it keeps the question readable and stops
  -- the caret from butting against the line number.
  local prefix = ref ~= "" and (ref .. ": ") or ""
  input.input(prefix, function(text)
    M.prompt(text)
  end)
end

--- Add the current context to the running TUI prompt, without submitting it.
---
--- This is the "prefill" gesture: it types the rendered context at the prompt's
--- cursor and stops there, leaving you free to finish the sentence before
--- sending. It only makes sense with a live TUI (the v2 API has no equivalent
--- for filling a prompt without processing it), so nothing is sent when the
--- panel is not running.
---@param placeholders? string Context template to render (default `@this`).
---@return boolean added
function M.append(placeholders)
  if not panel.is_open() and not panel.has_job() then
    notify("no running opencode panel to add context to", vim.log.levels.WARN)
    return false
  end
  -- Capture the context first: opening (or focusing) the panel moves the cursor
  -- and can lose a visual selection, exactly like `ask` guards against.
  local text = context.render(placeholders or "@this")
  if text == "" then
    notify("nothing to add: empty context", vim.log.levels.WARN)
    return false
  end
  -- Reopen the split when the job is alive but hidden.
  local spawned = panel.open()
  ---@param via_pty boolean
  local function go(via_pty)
    if via_pty and panel.append(text) then
      return
    end
    notify("could not add context: the opencode panel is not accepting input", vim.log.levels.WARN)
  end
  if spawned then
    -- Same reasoning as `deliver`: do not type into a TUI that is still drawing.
    panel.wait_ready(function(ready)
      if ready then
        vim.defer_fn(function()
          go(true)
        end, 200)
      else
        go(false)
      end
    end)
  else
    go(true)
  end
  return true
end

--- Deliver a prompt to OpenCode.
---
--- Prefers injecting into the running TUI terminal, so the text lands in the tab
--- the user is looking at. OpenCode v2 removed the `/tui/*` control endpoints, so
--- there is no server-side composer API to fall back to: when pty injection is
--- not possible, send through the v2 API to the session the TUI is viewing.
---@param text string
---@param cb fun(result: { err?: string })
local function deliver(text, cb)
  local spawned = panel.open()
  ---@param via_pty boolean Whether injecting into the TUI terminal is allowed.
  local function go(via_pty)
    if via_pty and panel.send(text) then
      cb({})
      return
    end
    session.refresh(vim.fn.getcwd(), function()
      session.prompt(text, {}, function(res)
        cb(res.err and { err = res.err } or {})
      end)
    end)
  end
  if spawned then
    -- Only inject into the terminal once we trust it is ready; otherwise fall
    -- back to the API rather than typing into a half-drawn (or dead) TUI.
    panel.wait_ready(function(ready)
      if ready then
        -- Give the freshly spawned TUI a moment to accept input.
        vim.defer_fn(function()
          go(true)
        end, 200)
      else
        go(false)
      end
    end)
  else
    go(true)
  end
end

--- Send a prompt, expanding any context placeholders.
---@param text string
---@param cb? fun(result: { err?: string })
function M.prompt(text, cb)
  cb = cb or function() end
  if type(text) ~= "string" then
    cb({})
    return
  end
  -- Render before connecting: captures the visual selection immediately and
  -- catches placeholders that expand to nothing (`@selection` without a range),
  -- which must never turn into an empty submission.
  local rendered = context.render(text)
  if rendered == "" then
    cb({})
    return
  end
  ---@type fun(result: { err?: string })
  local done = cb
  with_target(function(err)
    if err then
      notify(err)
      done({ err = err })
      return
    end
    deliver(rendered, function(res)
      if res.err then
        notify(res.err)
      end
      ---@diagnostic disable-next-line: param-type-mismatch
      done(res)
    end)
  end)
end

--- Send the current line to OpenCode.
function M.send()
  local line = vim.fn.getline(".")
  if line == "" then
    return
  end
  M.prompt(line)
end

--- Run one of the built-in named prompts (review, fix, explain, …).
---@param name string
local function run_prompt(name)
  local templates = config.get().prompts
  local text = context.render(templates[name] or "@this")
  if text == "" then
    notify("nothing to send: empty context", vim.log.levels.WARN)
    return
  end
  with_target(function(err)
    if err then
      notify(err)
      return
    end
    deliver(text, function(res)
      if res.err then
        notify(res.err)
      end
    end)
  end)
end

function M.review()
  run_prompt("review")
end

function M.fix()
  run_prompt("fix")
end

--- Fix only the diagnostic under the cursor.
function M.fix_this()
  run_prompt("fix_this")
end

function M.explain()
  run_prompt("explain")
end

--- Document the referenced lines.
function M.document()
  run_prompt("document")
end

--- Add tests for the referenced lines.
function M.test()
  run_prompt("test")
end

--- Audit the referenced lines (bugs, edge cases, security).
function M.audit()
  run_prompt("audit")
end

--- Propose a commit plan and wait for confirmation.
function M.commit()
  run_prompt("commit")
end

--- Action/command palette. With no argument it opens a picker; with an action
--- id it runs that action directly.
---@param action string?
function M.command(action)
  local actions = {
    { id = "toggle", label = "Open OpenCode" },
    { id = "ask", label = "Ask OpenCode…" },
    { id = "review", label = "Review @this" },
    { id = "audit", label = "Audit @this" },
    { id = "fix", label = "Fix @diagnostics" },
    { id = "fix_this", label = "Fix the diagnostic under the cursor" },
    { id = "explain", label = "Explain @this" },
    { id = "document", label = "Document @this" },
    { id = "test", label = "Add tests for @this" },
    { id = "commit", label = "Propose a commit plan" },
    { id = "session", label = "Switch session" },
    { id = "diff", label = "View session diff" },
    { id = "permissions", label = "Pending permissions" },
    { id = "compact", label = "Compact session" },
    { id = "interrupt", label = "Interrupt session" },
  }
  if not action then
    vim.ui.select(actions, {
      prompt = "opencode:",
      format_item = function(i)
        return i.label
      end,
    }, function(choice)
      if choice then
        M.command(choice.id)
      end
    end)
    return
  end
  if action == "toggle" then
    return M.toggle()
  elseif action == "ask" then
    return M.ask()
  elseif action == "review" then
    return M.review()
  elseif action == "audit" then
    return M.audit()
  elseif action == "fix" then
    return M.fix()
  elseif action == "fix_this" then
    return M.fix_this()
  elseif action == "explain" then
    return M.explain()
  elseif action == "document" then
    return M.document()
  elseif action == "test" then
    return M.test()
  elseif action == "commit" then
    return M.commit()
  elseif action == "session" then
    return M.session()
  elseif action == "diff" then
    return M.diff()
  elseif action == "permissions" then
    return M.permissions()
  elseif action == "compact" then
    return M.compact()
  elseif action == "interrupt" then
    return M.interrupt()
  end
end

--- List sessions and switch the target (or create a new one).
function M.session()
  M.ensure(function(err)
    if err then
      notify(err)
      return
    end
    session.list_all(function(res)
      if res.err then
        notify(res.err)
        return
      end
      local items = { { id = "__new__", title = "+ New session" } }
      for _, s in ipairs(res.data or {}) do
        items[#items + 1] = s
      end
      vim.ui.select(items, {
        prompt = "opencode: session",
        format_item = function(s)
          if s.id == "__new__" then
            return s.title
          end
          local title = (s.title ~= nil and s.title ~= "") and s.title or s.id
          local dir = (s.location or {}).directory or "?"
          return title .. "  [" .. dir .. "]"
        end,
      }, function(choice)
        if not choice then
          return
        end
        if choice.id == "__new__" then
          session.create(vim.fn.getcwd(), function(r)
            if r.err then
              notify(r.err)
              return
            end
            panel.restart()
            notify("new session: " .. tostring(session.get_target()), vim.log.levels.INFO)
          end)
        else
          session.set_target(choice.id, (choice.location or {}).directory)
          panel.restart()
          notify("switched to " .. choice.id, vim.log.levels.INFO)
        end
      end)
    end)
  end)
end

--- Inspect the current session's file changes.
function M.diff()
  with_live_session(function(err)
    if err then
      notify(err)
      return
    end
    diff.preview()
  end)
end

--- Surface pending permission requests.
function M.permissions()
  M.ensure(function(err)
    if err then
      notify(err)
      return
    end
    permission.prompt_pending()
  end)
end

--- Compact the target session.
function M.compact()
  with_live_session(function(err)
    if err then
      notify(err)
      return
    end
    session.compact(function(res)
      if res.err then
        notify(res.err)
      end
    end)
  end)
end

--- Interrupt the target session.
function M.interrupt()
  with_live_session(function(err)
    if err then
      notify(err)
      return
    end
    session.interrupt(function(res)
      if res.err then
        notify(res.err)
      end
    end)
  end)
end

--- A short status string for statuslines.
---@return string
function M.statusline()
  if not state.connected or not client.connected() then
    return ""
  end
  if not session.matches(vim.fn.getcwd()) then
    return "opencode:no-session"
  end
  return "opencode"
end

--- Format an editor location as an OpenCode reference.
---@param entry { path?: string, buf?: integer, from?: integer[], to?: integer[] }
---@return string
function M.format(entry)
  return require("opencode.context").format(entry) or ""
end

--- Operator-style prompt over a motion/selection.
---@param text string
---@return string # The `g@` operator invocation.
function M.operator(text)
  local previous = vim.go.operatorfunc
  local function run()
    local ok, err = pcall(function()
      local a = vim.fn.getpos("'[")
      local b = vim.fn.getpos("']")
      local lines = vim.api.nvim_buf_get_lines(0, a[2] - 1, b[2], false)
      local sel = table.concat(lines, "\n")
      if sel ~= "" then
        M.prompt((text or "") .. sel)
      end
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
    end)
    -- Do not leak our operator into the user's global state.
    vim.go.operatorfunc = previous or ""
    if not ok then
      error(err)
    end
  end
  vim.go.operatorfunc = run
  return "g@"
end

--- Apply the `events.reload` option, restoring the user's previous value when
--- it is disabled after the plugin changed it at load time.
local function apply_autoread()
  local cfg = config.get()
  if cfg.events.reload then
    if config.autoread_original == nil then
      config.autoread_original = vim.o.autoread
    end
    vim.opt.autoread = true
  elseif config.autoread_original ~= nil then
    vim.opt.autoread = config.autoread_original
    config.autoread_original = nil
  end
end

--- Configure the plugin. Intended to receive the lazy.nvim `opts` table, but
--- works just as well when called directly. Idempotent.
---@param opts? opencode.Opts
function M.setup(opts)
  config.setup(opts)
  apply_autoread()
  bindings.apply()
end

-- Alias kept for discoverability; config still lives in `vim.g.opencode_opts`.
M.config = config

return M
