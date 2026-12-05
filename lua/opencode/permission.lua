--- Permission request handling.
---
--- When the OpenCode agent asks for a permission, the plugin surfaces it to the
--- user whose decision (`once`, `always` or `reject`) is sent back to the API.
local client = require("opencode.client")
local session = require("opencode.session")

local M = {}

--- List pending permission requests for the current location.
---
--- The location-wide route does not depend on the target session, so permissions
--- are still surfaced after the TUI moved to another discussion. Older servers
--- that do not expose it fall back to the target session's list.
---@param cb fun(result: { data?: table[], err?: string })
function M.list(cb)
  local path = "/api/permission/request?location[directory]=" .. vim.uri_encode(vim.fn.getcwd())
  client.api("GET", path, nil, function(res)
    if not res.err then
      cb({ data = (res.data and res.data.data) or {} })
      return
    end
    local target = session.get_target()
    if not target then
      cb({ err = res.err })
      return
    end
    client.api("GET", "/api/session/" .. target .. "/permission", nil, function(fallback)
      if fallback.err then
        cb({ err = fallback.err })
        return
      end
      cb({ data = (fallback.data and fallback.data.data) or {} })
    end)
  end)
end

--- Reply to a permission request.
---
--- `session_id` is the session that owns the request (taken from
--- `Permission.Request.sessionID`). It keeps the reply correct when the current
--- target is stale; it defaults to the target for compatibility.
---@param requestID string
---@param decision "once" | "always" | "reject"
---@param cb? fun(result: { err?: string })
---@param session_id? string
function M.reply(requestID, decision, cb, session_id)
  cb = cb or function() end
  local target = session_id or session.get_target()
  if not target then
    cb({ err = "no active session" })
    return
  end
  client.api(
    "POST",
    "/api/session/" .. target .. "/permission/" .. requestID .. "/reply",
    { decision = decision },
    function(res)
      if res.err then
        cb({ err = res.err })
        return
      end
      cb({})
    end
  )
end

--- Prompt the user to allow or deny a single request.
---@param request table
---@param cb? fun(replied: boolean) Called once the request is handled (or the
---  prompt is cancelled). `replied` is false when the user cancelled.
function M.ask(request, cb)
  cb = cb or function() end
  local action = request.action or "?"
  local resources = table.concat(request.resources or {}, ", ")
  local label = action .. (resources ~= "" and (": " .. resources) or "")
  vim.ui.select({ "once", "always", "reject" }, {
    prompt = "OpenCode permission: " .. label,
  }, function(choice)
    if not choice then
      cb(false)
      return
    end
    M.reply(request.id, choice, function(res)
      if res.err then
        vim.notify("opencode: " .. res.err, vim.log.levels.ERROR)
      end
      cb(true)
    end, request.sessionID)
  end)
end

--- Prompt for every currently pending permission request.
---
--- Requests are handled one at a time: `vim.ui.select` is modal, so asking them
--- all at once would stack the prompts and leave only the last one answerable.
--- Cancelling (Escape) stops the run.
function M.prompt_pending()
  M.list(function(res)
    if res.err then
      vim.notify("opencode: " .. res.err, vim.log.levels.ERROR)
      return
    end
    local items = res.data or {}
    if #items == 0 then
      vim.notify("opencode: no pending permissions", vim.log.levels.INFO)
      return
    end
    local function ask_next(index)
      local request = items[index]
      if not request then
        return
      end
      M.ask(request, function(replied)
        if replied then
          ask_next(index + 1)
        end
      end)
    end
    ask_next(1)
  end)
end

return M
