--- Rex terminal provider: runs Claude Code in a Rex block beside the block that runs Neovim, through the `rex` CLI.
--- Hiding detaches the block, which keeps Claude running, and showing places it beside Neovim again.
---@module 'claudecode.terminal.rex'

local pane = require("claudecode.terminal.pane")

---@type ClaudeCodePaneBackend
local backend = { name = "rex" }

---The label marks the block as the one this Neovim started, so that a reloaded plugin finds it again.
local function label()
  return "claudecode:" .. tostring(vim.fn.getpid())
end

---Runs `rex` without letting it start a server: one that is missing is not the one Neovim runs in.
---@param args string[]
---@param input string?
local function rex(args, input)
  local argv = { "rex", "--autostart=false" }
  vim.list_extend(argv, args)
  return pane.run(argv, input)
end

---The session of each Neovim block, as Rex reported it. A block stays in its session, as REX_SESSION stayed set.
---@type table<string, string>
local sessions = {}

---Neovim's own session and block. Rex sets REX_BLOCK in every terminal it starts. Rex 1.0 no longer sets REX_SESSION
---(issue #620), so the session then comes from `rex block inspect`. When Rex cannot say, the session is nil and the
---caller asks Rex nothing more: a guessed session would make Rex answer "not found" about a block that still runs.
---@return string? session nil when Neovim does not run in Rex, or Rex could not name the session
---@return string? block nil when Neovim does not run in Rex
local function location()
  local block = vim.env.REX_BLOCK
  if block == nil or block == "" then
    return nil, nil
  end
  local session = vim.env.REX_SESSION
  if session ~= nil and session ~= "" then
    return session, block
  end
  if sessions[block] == nil then
    local code, stdout = rex({ "block", "inspect", block, "--json" })
    local ok, result = pcall(vim.json.decode, code == 0 and stdout or "")
    if ok and type(result) == "table" and type(result.session_id) == "string" and result.session_id ~= "" then
      sessions[block] = result.session_id
    end
  end
  return sessions[block], block
end

---@param session string
---@param method string
---@param params table
---@return boolean
local function api_call(session, method, params)
  return rex({ "api", "call", "-s", session, method, vim.json.encode(params) }) == 0
end

---Asks Rex nothing: every terminal call checks this, and REX_BLOCK says that Neovim runs in Rex.
function backend.available()
  local block = vim.env.REX_BLOCK
  return block ~= nil and block ~= "" and vim.fn.executable("rex") == 1
end

function backend.spawn(argv, opts)
  local session, anchor = location()
  if anchor == nil then
    return nil, "REX_BLOCK is not set: Neovim does not run in Rex"
  elseif session == nil then
    return nil, "Rex did not name the session of REX_BLOCK (`rex block inspect " .. anchor .. "` failed)"
  end
  local ratio = math.min(99, math.max(1, math.floor(opts.width * 100 + 0.5)))
  local args = {
    "split",
    "-s",
    session,
    "-b",
    anchor,
    "--split=" .. opts.side,
    "--ratio",
    tostring(ratio),
    "--focus=" .. tostring(opts.focus),
    "--label",
    label(),
    "--cwd",
    opts.cwd,
    "--json",
  }
  if opts.keep_open then
    args[#args + 1] = "--keep-open"
  end
  args[#args + 1] = "--"
  vim.list_extend(args, argv)

  local code, stdout, stderr = rex(args)
  if code ~= 0 then
    return nil, stderr ~= "" and stderr or ("rex split exited with " .. code)
  end
  local ok, result = pcall(vim.json.decode, stdout)
  local block = ok and type(result) == "table" and type(result.block_ids) == "table" and result.block_ids[1]
  if type(block) ~= "string" then
    return nil, "rex split did not return a block ID"
  end
  return block
end

function backend.find()
  local session = location()
  if session == nil then
    return nil
  end
  local code, stdout = rex({ "block", "ls", "-s", session, "--json" })
  local ok, result = pcall(vim.json.decode, stdout)
  if code ~= 0 or not ok or type(result) ~= "table" or type(result.blocks) ~= "table" then
    return nil
  end
  local wanted = label()
  for _, block in ipairs(result.blocks) do
    if type(block) == "table" and block.label == wanted and type(block.block_id) == "string" then
      return block.block_id
    end
  end
  return nil
end

---The block that a zoom shows over `block` in its window, as `rex window inspect` reports it, or nil.
---@param session string
---@param block string
---@param window any The block's window_id
---@return string?
local function zoomed_over(session, block, window)
  if type(window) ~= "string" then
    return nil
  end
  local code, stdout = rex({ "window", "inspect", "-s", session, window, "--json" })
  local ok, result = pcall(vim.json.decode, code == 0 and stdout or "")
  local zoomed = ok and type(result) == "table" and result.zoomed_block_id or nil
  if type(zoomed) == "string" and zoomed ~= block then
    return zoomed
  end
  return nil
end

---A detached block is hidden, and so is a placed one while another block of its window is zoomed.
function backend.status(block)
  local session = location()
  if session == nil then
    return "unknown"
  end
  local code, stdout, stderr = rex({ "block", "inspect", "-s", session, block, "--json" })
  if code ~= 0 then
    -- Rex says "not found" for a closed block or session. Any other failure (no server, a timeout) says nothing about
    -- the block.
    if stderr:find("not found", 1, true) then
      return nil
    end
    return "unknown"
  end
  local ok, result = pcall(vim.json.decode, stdout)
  if not ok or type(result) ~= "table" or type(result.block) ~= "table" then
    return "unknown"
  end
  if result.block.placement == "detached" or zoomed_over(session, block, result.block.window_id) then
    return "hidden"
  end
  return "visible"
end

function backend.hide(block)
  local session = location()
  return session ~= nil and api_call(session, "session.detach_block", { block_id = block })
end

---Only called on a hidden block: a placed one is under a zoom, which this undoes.
function backend.show(block, placement)
  local session, anchor = location()
  if session == nil then
    return false
  end
  local code, stdout = rex({ "block", "inspect", "-s", session, block, "--json" })
  local ok, result = pcall(vim.json.decode, code == 0 and stdout or "")
  if ok and type(result) == "table" and type(result.block) == "table" and result.block.placement ~= "detached" then
    local zoomed = zoomed_over(session, block, result.block.window_id)
    return zoomed == nil or api_call(session, "session.zoom_block", { block_id = zoomed, zoom = false })
  end
  local left = placement.side == "left"
  return api_call(session, "session.move_block", {
    block_id = block,
    anchor_block_id = anchor,
    direction = "horizontal",
    side = left and "before" or "after",
    -- The ratio is the share of the left part.
    ratio = left and placement.width or (1 - placement.width),
  })
end

function backend.focus(block)
  local session = location()
  return session ~= nil and rex({ "focus", "-s", session, block }) == 0
end

function backend.close(block)
  local session = location()
  if session == nil then
    return false
  end
  local code, _, stderr = rex({ "block", "close", "-s", session, block })
  return code == 0 or stderr:find("not found", 1, true) ~= nil
end

function backend.send(block, text, submit)
  local session = location()
  -- The same bytes the native terminal writes: a bracketed paste keeps line breaks from submitting early.
  local payload = text
  if text:find("\n", 1, true) then
    payload = "\27[200~" .. text .. "\27[201~"
  end
  if submit then
    payload = payload .. "\r"
  end
  return session ~= nil and rex({ "send", "-s", session, "-b", block }, payload) == 0
end

return pane.new(backend)
