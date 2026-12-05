local client = require("opencode.client")
local events = require("opencode.event")

describe("event.ingest", function()
  local received

  before_each(function()
    received = {}
    events.buffer = ""
    events.on_event = function(ev)
      received[#received + 1] = ev
    end
  end)

  after_each(function()
    events.on_event = nil
    events.buffer = ""
    events.filter = nil
  end)

  it("dispatches a complete event", function()
    events.ingest('data: {"type":"a","value":1}\n\n')
    vim.wait(500, function()
      return #received == 1
    end)
    assert.are.equal(1, #received)
    assert.are.equal("a", received[1].type)
    assert.are.equal(1, received[1].value)
  end)

  it("handles CRLF event separators", function()
    events.ingest('data: {"type":"crlf"}\r\n\r\n')
    vim.wait(500, function()
      return #received == 1
    end)
    assert.are.equal("crlf", received[1].type)
  end)

  it("accepts data lines without a space", function()
    events.ingest('data:{"type":"tight"}\n\n')
    vim.wait(500, function()
      return #received == 1
    end)
    assert.are.equal("tight", received[1].type)
  end)

  it("joins multiple data lines into one payload", function()
    events.ingest('data: {"type":"multi",\ndata: "value":1}\n\n')
    vim.wait(500, function()
      return #received == 1
    end)
    assert.are.equal("multi", received[1].type)
    assert.are.equal(1, received[1].value)
  end)

  it("reassembles an event split across chunks", function()
    events.ingest('data: {"type":"b"')
    assert.are.equal(0, #received)
    events.ingest("}\n\n")
    vim.wait(500, function()
      return #received == 1
    end)
    assert.are.equal("b", received[1].type)
  end)

  it("dispatches multiple events from one chunk", function()
    events.ingest('data: {"type":"c"}\n\ndata: {"type":"d"}\n\n')
    vim.wait(500, function()
      return #received == 2
    end)
    assert.are.equal(2, #received)
    assert.are.equal("c", received[1].type)
    assert.are.equal("d", received[2].type)
  end)

  it("ignores heartbeat comments", function()
    events.ingest(": heartbeat\n\n")
    vim.wait(100)
    assert.are.equal(0, #received)
  end)

  it("ignores malformed JSON", function()
    events.ingest("data: not json\n\n")
    vim.wait(100)
    assert.are.equal(0, #received)
  end)

  it("ignores events without a type", function()
    events.ingest('data: {"value":1}\n\n')
    vim.wait(100)
    assert.are.equal(0, #received)
  end)

  it("skips events rejected by the filter", function()
    events.filter = function(ev)
      return ev.type ~= "skip"
    end
    events.ingest('data: {"type":"keep"}\n\ndata: {"type":"skip"}\n\n')
    vim.wait(500, function()
      return #received >= 1
    end)
    vim.wait(100)
    assert.are.equal(1, #received)
    assert.are.equal("keep", received[1].type)
  end)
end)

describe("event.subscribe lifecycle", function()
  local real_stream
  local streams

  before_each(function()
    real_stream = client.stream
    streams = {}
    -- Stop anything left by a previous test before installing the stub.
    events.unsubscribe()
    events.on_event = nil
    events.filter = nil
    events.buffer = ""
    events.retry_ms = events.retry_initial_ms
  end)

  after_each(function()
    events.unsubscribe()
    client.stream = real_stream
    events.on_event = nil
    events.filter = nil
    events.buffer = ""
  end)

  local function stub_stream()
    client.stream = function(_, opts)
      local stream = { killed = false }
      function stream:kill()
        self.killed = true
      end
      stream.opts = opts
      streams[#streams + 1] = stream
      return stream
    end
  end

  it("kills the stream and ignores late data on unsubscribe", function()
    stub_stream()
    local received = {}
    events.on_event = function(ev)
      received[#received + 1] = ev
    end

    events.subscribe()
    assert.are.equal(1, #streams)
    events.unsubscribe()
    assert.is_true(streams[1].killed)

    -- A chunk that was already in flight must not reach the dispatcher.
    streams[1].opts.on_data('data: {"type":"late"}\n\n')
    vim.wait(100)
    assert.are.equal(0, #received)
  end)

  it("does not let a stale stream re-arm a reconnect", function()
    stub_stream()
    events.subscribe()
    local first = streams[1]
    events.unsubscribe()
    events.subscribe()
    assert.are.equal(2, #streams)

    -- The killed stream's exit callback arrives late; it must not schedule a
    -- third connection.
    first.opts.on_done()
    assert.is_nil(events.retry_timer)
    assert.are.equal(2, #streams)
  end)
end)
