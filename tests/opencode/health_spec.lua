local client = require("opencode.client")
local config = require("opencode.config")
local discovery = require("opencode.discovery")
local health = require("opencode.health")

describe("opencode.health", function()
  local real
  local messages

  before_each(function()
    real = {
      read_registration = discovery.read_registration,
      api = client.api,
      health = vim.health,
    }
    messages = {}
    vim.health = {
      start = function() end,
      ok = function(msg)
        messages[#messages + 1] = "OK " .. msg
      end,
      warn = function(msg)
        messages[#messages + 1] = "WARN " .. msg
      end,
      error = function(msg)
        messages[#messages + 1] = "ERR " .. msg
      end,
      info = function(msg)
        messages[#messages + 1] = "INFO " .. msg
      end,
    }
    config.opts = nil
    config.user = nil
    vim.g.opencode_opts = nil
    discovery.read_registration = function()
      return { url = "http://test", password = "p" }
    end
  end)

  after_each(function()
    discovery.read_registration = real.read_registration
    client.api = real.api
    vim.health = real.health
    config.opts = nil
    config.user = nil
    vim.g.opencode_opts = nil
  end)

  it("reports the API version and capabilities", function()
    local probed
    client.api = function(_, path, _, cb, server)
      assert.are.equal("/api/info", path)
      probed = server
      cb({ data = { version = "2.4.4", capabilities = { persistentPty = true } } })
    end

    health.check()

    assert.are.equal("http://test", probed.url)
    local text = table.concat(messages, "\n")
    assert.is_truthy(text:find("2.4.4", 1, true))
    assert.is_truthy(text:find("persistentPty", 1, true))
  end)

  it("reports an unreachable API", function()
    client.api = function(_, _, _, cb)
      cb({ err = "connection refused" })
    end

    health.check()

    assert.is_truthy(table.concat(messages, "\n"):find("connection refused", 1, true))
  end)
end)
