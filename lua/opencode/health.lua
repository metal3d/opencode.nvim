--- Health check for `:checkhealth opencode`.
local M = {}

---@param name string
---@return string?
local function exepath(name)
  local ok, path = pcall(vim.fn.exepath, name)
  if ok and path ~= "" then
    return path
  end
  return nil
end

--- Report the live API version and capabilities when the service is reachable.
---@param server { url: string, username?: string, password: string }
local function check_api(server)
  local client = require("opencode.client")
  local done = false
  local info = nil
  local err = nil
  client.api("GET", "/api/info", nil, function(res)
    done = true
    if res.err then
      err = res.err
    else
      info = res.data
    end
  end, server)

  vim.wait(2000, function()
    return done
  end)

  if err then
    vim.health.error("cannot reach the OpenCode API: " .. err)
    return
  end
  if not info then
    vim.health.warn("OpenCode API did not answer within 2 seconds")
    return
  end

  local version = type(info.version) == "string" and info.version or "unknown"
  vim.health.ok("OpenCode API reachable (version " .. version .. ")")
  local capabilities = info.capabilities
  if type(capabilities) == "table" then
    local names = {}
    for name, enabled in pairs(capabilities) do
      if enabled then
        names[#names + 1] = name
      end
    end
    table.sort(names)
    if #names > 0 then
      vim.health.info("API capabilities: " .. table.concat(names, ", "))
    end
  end
end

--- Run the health checks.
function M.check()
  vim.health.start("opencode")

  local config = require("opencode.config")
  local opts = config.get()

  local curl = exepath("curl")
  if curl then
    vim.health.ok("curl found: " .. curl)
  else
    vim.health.error("curl is required but was not found")
  end

  local opencode = exepath("opencode")
  if opencode then
    vim.health.ok("opencode CLI found: " .. opencode)
  else
    vim.health.error("the opencode CLI is required but was not found")
  end

  local discovery = require("opencode.discovery")
  local reg = discovery.read_registration()
  if reg then
    vim.health.ok("background service registered at " .. reg.url)
  else
    vim.health.warn("no service.json registration found; the plugin can start one via `opencode service start`")
  end

  local server
  if opts.server.url then
    if opts.server.password then
      server = { url = opts.server.url, username = opts.server.username, password = opts.server.password }
    else
      vim.health.error("server.url is set but server.password is missing")
    end
  elseif reg then
    server = { url = reg.url, username = opts.server.username, password = reg.password }
  end
  if server then
    check_api(server)
  end

  vim.health.info("panel: " .. tostring(opts.panel.position) .. "," .. tostring(opts.panel.size))
  vim.health.info("server connect: " .. tostring(opts.server.connect))
end

return M
