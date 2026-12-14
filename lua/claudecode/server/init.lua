---@brief WebSocket server for Claude Code Neovim integration
local claudecode_main = require("claudecode") -- Added for version access
local logger = require("claudecode.logger")
local tcp_server = require("claudecode.server.tcp")
local tools = require("claudecode.tools.init") -- Added: Require the tools module
local utils = require("claudecode.utils")

local MCP_PROTOCOL_VERSION = "2024-11-05"

-- Neovim 0.10 renamed vim.tbl_islist to vim.islist.
local islist = vim.islist or vim.tbl_islist

local M = {}

---@class ServerState
---@field server table|nil The TCP server instance
---@field port number|nil The port server is running on
---@field auth_token string|nil The authentication token for validating connections
---@field handlers table Message handlers by method name
---@field ping_timer table|nil Timer for sending pings
---@field in_flight table<table, boolean> The requests whose handler is running, each as `{ client, id }`
M.state = {
  server = nil,
  port = nil,
  auth_token = nil,
  handlers = {},
  ping_timer = nil,
  in_flight = {},
}

---Initialize the WebSocket server
---@param config ClaudeCodeConfig Configuration options
---@param auth_token string|nil The authentication token for validating connections
---@return boolean success Whether server started successfully
---@return number|string port_or_error Port number or error message
function M.start(config, auth_token)
  if M.state.server then
    return false, "Server already running"
  end

  M.state.auth_token = auth_token

  -- Log authentication state
  if auth_token then
    logger.debug("server", "Starting WebSocket server with authentication enabled")
    logger.debug("server", "Auth token length:", #auth_token)
  else
    logger.debug("server", "Starting WebSocket server WITHOUT authentication (insecure)")
  end

  M.register_handlers()

  tools.setup(M)

  local callbacks = {
    on_message = function(client, message)
      M._handle_message(client, message)
    end,
    on_connect = function(client)
      -- This runs at the TCP accept, before the handshake, so the token has not been checked yet.
      if M.state.auth_token then
        logger.debug("server", "WebSocket client connected, awaiting authentication:", client.id)
      else
        logger.debug("server", "WebSocket client connected (no auth):", client.id)
      end
    end,
    on_open = function(client)
      -- With a token, the handshake has passed the token check by now, so the client is authenticated.
      if M.state.auth_token then
        logger.debug("server", "Authenticated WebSocket client connected:", client.id)
      end

      -- The client completed its WebSocket handshake, so it can take the queued @ mentions now.
      local main_module = require("claudecode")
      if main_module.process_mention_queue then
        vim.schedule(function()
          main_module.process_mention_queue(true)
        end)
      end
    end,
    on_disconnect = function(client, code, reason)
      logger.debug(
        "server",
        "WebSocket client disconnected:",
        client.id,
        "(code:",
        code,
        ", reason:",
        (reason or "N/A") .. ")"
      )

      -- Close diffs this client opened but never resolved (issue #248) -- only if
      -- the diff module is in use. Scheduled, because this runs in a libuv callback. A client without a completed
      -- handshake ran no tool, so it owns no diff.
      local diff = package.loaded["claudecode.diff"]
      if diff and client.handshake_complete then
        local client_id = client.id
        vim.schedule(function()
          utils.when_windows_allowed(function()
            diff.close_diffs_for_client(client_id, "client disconnected")
          end)
        end)
      end
    end,
    on_error = function(error_msg)
      logger.one_line("error", "server", error_msg)
    end,
  }

  local server, error_msg = tcp_server.create_server(config, callbacks, M.state.auth_token)
  if not server then
    return false, error_msg or "Unknown server creation error"
  end

  M.state.server = server
  M.state.port = server.port

  M.state.ping_timer = tcp_server.start_ping_timer(server, 30000) -- Start ping timer to keep connections alive

  return true, server.port
end

---Stop the WebSocket server
---@return boolean success Whether server stopped successfully
---@return string|nil error_message Error message if any
function M.stop()
  if not M.state.server then
    return false, "Server not running"
  end

  if M.state.ping_timer then
    M.state.ping_timer:stop()
    M.state.ping_timer:close()
    M.state.ping_timer = nil
  end

  -- Reject any still-pending diffs before teardown -- stop_server bypasses
  -- on_disconnect (#248). Pending only, so saved-but-unflushed edits survive;
  -- only if the diff module is in use, and while clients can still receive
  -- DIFF_REJECTED.
  local diff = package.loaded["claudecode.diff"]
  if diff then
    diff.close_pending_diffs("server stopping")
  end

  -- A request whose handler is still running has no sender yet, so nothing above can answer it.
  for in_flight in pairs(M.state.in_flight) do
    M.state.in_flight[in_flight] = nil
    M.send_response(in_flight.client, in_flight.id, nil, {
      code = -32603,
      message = "Internal error",
      data = "The server stopped before the call finished",
    })
  end

  tcp_server.stop_server(M.state.server)

  -- CRITICAL: Clear global deferred responses to prevent memory leaks and hanging
  if _G.claude_deferred_responses then
    _G.claude_deferred_responses = {}
  end

  M.state.server = nil
  M.state.port = nil
  M.state.auth_token = nil
  return true
end

---Handle incoming WebSocket message
---@param client table The client that sent the message
---@param message string The JSON-RPC message
function M._handle_message(client, message)
  local success, parsed = pcall(vim.json.decode, message)
  if not success then
    M.send_response(client, nil, nil, {
      code = -32700,
      message = "Parse error",
      data = "Invalid JSON",
    })
    return
  end

  if type(parsed) ~= "table" or parsed.jsonrpc ~= "2.0" then
    local request_id = type(parsed) == "table" and parsed.id or nil
    M.send_response(client, request_id, nil, {
      code = -32600,
      message = "Invalid Request",
      data = "Not a valid JSON-RPC 2.0 request",
    })
    return
  end

  if parsed.id then
    M._handle_request(client, parsed)
  else
    M._handle_notification(client, parsed)
  end
end

---Handle JSON-RPC request (requires response)
---@param client table The client that sent the request
---@param request table The parsed JSON-RPC request
function M._handle_request(client, request)
  local method = request.method
  local params = request.params or {}
  local id = request.id

  local handler = M.state.handlers[method]
  if not handler then
    M.send_response(client, id, nil, {
      code = -32601,
      message = "Method not found",
      data = "Unknown method: " .. tostring(method),
    })
    return
  end

  -- A request has no answer until its handler returns, and a blocking tool has no sender before that. When Neovim
  -- exits inside the handler (a `nested = true` ClaudeCodeDiffOpened handler that runs :qa!), the handler never
  -- returns, so `stop` answers the request, and this function sends nothing after it.
  local in_flight = { client = client, id = id }
  M.state.in_flight[in_flight] = true
  local success, result, error_data = pcall(handler, client, params)
  if not M.state.in_flight[in_flight] then
    return
  end
  M.state.in_flight[in_flight] = nil
  if success then
    -- Check if this is a deferred response (blocking tool)
    if result and result._deferred then
      logger.debug("server", "Handler returned deferred response - storing for later")
      -- Store the request info for later response
      local deferred_info = {
        client = result.client,
        id = id,
        coroutine = result.coroutine,
        method = method,
        params = result.params,
      }
      -- Set up the completion callback
      M._setup_deferred_response(deferred_info)
      return -- Don't send response now
    end

    if error_data then
      M.send_response(client, id, nil, error_data)
    else
      M.send_response(client, id, result, nil)
    end
  else
    M.send_response(client, id, nil, {
      code = -32603,
      message = "Internal error",
      data = tostring(result), -- result contains error message when pcall fails
    })
  end
end

-- Add a unique module ID to detect reloading
local module_instance_id = math.random(10000, 99999)
logger.debug("server", "Server module loaded with instance ID:", module_instance_id)

function M._setup_deferred_response(deferred_info)
  local co = deferred_info.coroutine

  logger.debug("server", "Setting up deferred response for coroutine:", tostring(co))
  logger.debug("server", "Storage happening in module instance:", module_instance_id)

  -- Create a response sender function that captures the current server instance
  local response_sender = function(result)
    logger.debug("server", "Deferred response triggered for coroutine:", tostring(co))

    if result and result.content then
      -- MCP-compliant response
      M.send_response(deferred_info.client, deferred_info.id, result, nil)
    elseif result and result.error then
      -- Error response
      M.send_response(deferred_info.client, deferred_info.id, nil, result.error)
    else
      -- Fallback error
      M.send_response(deferred_info.client, deferred_info.id, nil, {
        code = -32603,
        message = "Internal error",
        data = "Deferred response completed with unexpected format",
      })
    end
  end

  -- Store the response sender in a global location that won't be affected by module reloading
  if not _G.claude_deferred_responses then
    _G.claude_deferred_responses = {}
  end
  _G.claude_deferred_responses[tostring(co)] = response_sender

  logger.debug("server", "Stored response sender in global table for coroutine:", tostring(co))
end

---Handle JSON-RPC notification (no response)
---@param client table The client that sent the notification
---@param notification table The parsed JSON-RPC notification
function M._handle_notification(client, notification)
  local method = notification.method
  local params = notification.params or {}

  local handler = M.state.handlers[method]
  if handler then
    pcall(handler, client, params)
  end
end

---@param value any
---@return string size Byte length of a string, entry count of a table, otherwise the type name
local function describe_size(value)
  if type(value) == "string" then
    return #value .. " bytes"
  elseif type(value) ~= "table" then
    return type(value)
  end
  local count = 0
  for _ in pairs(value) do
    count = count + 1
  end
  return count .. " entries"
end

---Summarize tool arguments or a tool result for debug logs. Values can hold file contents (openDiff's
---new_file_contents) or selected text, and debug logs reach :messages, so only key names and sizes are kept.
---@param value any
---@return string summary For example `{new_file_contents=120 bytes, tab_name=18 bytes}`
local function describe_fields(value)
  if type(value) ~= "table" then
    return describe_size(value)
  end
  local fields = {}
  for key, field in pairs(value) do
    table.insert(fields, tostring(key) .. "=" .. describe_size(field))
  end
  table.sort(fields)
  return "{" .. table.concat(fields, ", ") .. "}"
end

---Register message handlers for the server
function M.register_handlers()
  M.state.handlers = {
    ["initialize"] = function(client, params)
      return {
        protocolVersion = MCP_PROTOCOL_VERSION,
        capabilities = {
          logging = vim.empty_dict(), -- Ensure this is an object {} not an array []
          prompts = { listChanged = true },
          tools = { listChanged = true },
        },
        serverInfo = {
          name = "claudecode-neovim",
          version = claudecode_main.version:string(),
        },
      }
    end,

    ["notifications/initialized"] = function(client, params) -- Added handler for initialized notification
    end,

    ["ide_connected"] = function(client, params)
      if type(params) == "table" and type(params.pid) == "number" then
        client.pid = params.pid
        logger.debug("server", "Client", client.id, "reported PID:", params.pid)
      end
    end,

    ["prompts/list"] = function(client, params) -- Added handler for prompts/list
      return {
        prompts = {}, -- This will be encoded as an empty JSON array
      }
    end,

    ["tools/list"] = function(client, params)
      return {
        tools = tools.get_tool_list(),
      }
    end,

    ["tools/call"] = function(client, params)
      local invalid
      -- A request without params arrives as a plain {}, which islist counts as a list, like []. A JSON {} carries the
      -- empty-dict mark and passes.
      if type(params) ~= "table" or islist(params) then
        invalid = "params (an object is required)"
      elseif type(params.name) ~= "string" then
        invalid = "name (a string is required)"
      elseif params.arguments ~= nil and (type(params.arguments) ~= "table" or islist(params.arguments)) then
        invalid = "arguments (an object is required)"
      end
      if invalid then
        logger.debug("server", "Rejected tools/call:", invalid)
        return nil,
          {
            code = tools.ERROR_CODES.INVALID_PARAMS,
            message = "Invalid params",
            data = "Missing or invalid parameter: " .. invalid,
          }
      end

      logger.debug("server", "Received tools/call:", params.name, "arguments:", describe_fields(params.arguments))
      local result_or_error_table = tools.handle_invoke(client, params)

      -- Check if this is a deferred response (blocking tool)
      if result_or_error_table and result_or_error_table._deferred then
        logger.debug("server", "Tool is blocking - setting up deferred response")
        -- Return the deferred response directly - _handle_request will process it
        return result_or_error_table
      end

      local err = result_or_error_table.error
      local outcome = err and ("error " .. tostring(err.code) .. " " .. tostring(err.message))
        or ("result " .. describe_fields(result_or_error_table.result))
      logger.debug("server", "Response - tools/call", params.name .. ":", outcome)

      if result_or_error_table.error then
        return nil, result_or_error_table.error
      elseif result_or_error_table.result then
        return result_or_error_table.result, nil
      else
        -- Should not happen if tools.handle_invoke behaves correctly
        return nil,
          {
            code = -32603,
            message = "Internal error",
            data = "Tool handler returned unexpected format",
          }
      end
    end,
  }
end

---Send a message to a client
---@param client table The client to send to
---@param method string The method name
---@param params table|nil The parameters to send
---@return boolean success Whether message was sent successfully
function M.send(client, method, params)
  if not M.state.server then
    return false
  end

  local message = {
    jsonrpc = "2.0",
    method = method,
    params = params or vim.empty_dict(),
  }

  local json_message = vim.json.encode(message)
  tcp_server.send_to_client(M.state.server, client.id, json_message)
  return true
end

---Send a response to a client
---@param client WebSocketClient The client to send to
---@param id number|string|nil The request ID to respond to
---@param result any|nil The result data if successful
---@param error_data table|nil The error data if failed
---@return boolean success Whether response was sent successfully
function M.send_response(client, id, result, error_data)
  if not M.state.server then
    return false
  end

  local response = {
    jsonrpc = "2.0",
    -- JSON-RPC requires "id": null when the request id is unknown. A Lua nil would drop the field.
    id = id == nil and vim.NIL or id,
  }

  if error_data then
    response.error = error_data
  else
    response.result = result
  end

  local json_response = vim.json.encode(response)
  tcp_server.send_to_client(M.state.server, client.id, json_response)
  return true
end

---Send a JSON-RPC notification to a specific connected client by ID.
---@param client_id string Target client ID
---@param method string The method name
---@param params table|nil The parameters to send
---@param on_written fun(written: integer)|nil Optional completion callback called with 1 on success or 0 on error
---@return boolean dispatched Whether the connected client took the message
function M.send_to_client_id(client_id, method, params, on_written)
  if not M.state.server or type(client_id) ~= "string" then
    return false
  end
  local client = M.state.server.clients and M.state.server.clients[client_id]
  if not client or client.state ~= "connected" then
    return false
  end

  local message = {
    jsonrpc = "2.0",
    method = method,
    params = params or vim.empty_dict(),
  }
  local json_message = vim.json.encode(message)
  local cb = nil
  if on_written then
    cb = function(err)
      on_written(err and 0 or 1)
    end
  end
  tcp_server.send_to_client(M.state.server, client_id, json_message, cb)
  return true
end

---Broadcast a message to all connected clients
---@param method string The method name
---@param params table|nil The parameters to send
---@param on_written fun(written: integer)|nil When a connected client took the message: called once after the writes
---  finished, with how many succeeded (see tcp.lua broadcast)
---@return boolean success Whether a connected client took the message
function M.broadcast(method, params, on_written)
  if not M.state.server then
    return false
  end

  local message = {
    jsonrpc = "2.0",
    method = method,
    params = params or vim.empty_dict(),
  }

  local json_message = vim.json.encode(message)
  return tcp_server.broadcast(M.state.server, json_message, on_written) > 0
end

---Get server status information
---@return table status Server status information
function M.get_status()
  if not M.state.server then
    return {
      running = false,
      port = nil,
      client_count = 0,
    }
  end

  return {
    running = true,
    port = M.state.port,
    client_count = tcp_server.get_client_count(M.state.server),
    clients = tcp_server.get_clients_info(M.state.server),
  }
end

return M
