--- Ghostty terminal provider (macOS): runs Claude Code in a Ghostty split beside the terminal that runs Neovim,
--- through Ghostty's AppleScript dictionary. Ghostty cannot take a split off screen, so hiding zooms Neovim's split
--- over Claude's, and Claude keeps running behind it.
---@module 'claudecode.terminal.ghostty'

local pane = require("claudecode.terminal.pane")

---@class ClaudeCodeGhosttyPane
---@field id string Claude's terminal
---@field tty string Claude's tty
---@field anchor string Neovim's terminal
---@field anchor_tty string Neovim's tty
---@field keep_open boolean Ghostty keeps the split after Claude exits
---@field region number? The columns Neovim filled before the split
---@field nvim_cols number? Neovim's columns at the last side-by-side reading
---@field claude_cols number? Claude's columns at the last side-by-side reading

---@type ClaudeCodePaneBackend
local backend = { name = "ghostty" }

local APP = 'application id "com.mitchellh.ghostty"'

-- The first AppleScript call can wait for the macOS "control Ghostty" consent dialog until the user answers it.
local SPAWN_TIMEOUT_MS = 60000

---Runs an AppleScript `on run argv` handler. Every value goes in as an argument: only the fixed body is quoted into the
---script.
---@param body string The handler's body, inside `tell` Ghostty
---@param args string[]
---@param timeout_ms number?
---@return boolean ok
---@return string stdout
---@return string stderr
local function osascript(body, args, timeout_ms)
  -- Compiling a script that tells Ghostty launches Ghostty when it is not running, as when Neovim exits because the
  -- user quit Ghostty. So the outer script checks first, and `run script` compiles the `tell` only after the check.
  local inner = "on run argv\ntell " .. APP .. "\n" .. body .. "\nend tell\nend run"
  local script = "on run argv\nif not ("
    .. APP
    .. ' is running) then error "Ghostty is not running"\nreturn run script "'
    .. inner:gsub('[\\"]', "\\%0")
    .. '" with parameters argv\nend run\n'
  local argv = { "osascript", "-" }
  vim.list_extend(argv, args)
  local code, stdout, stderr = pane.run(argv, script, timeout_ms)
  return code == 0, vim.trim(stdout), vim.trim(stderr)
end

---The tty of the terminal that runs Neovim: the first of Neovim and its ancestors that has one. The TUI of a Neovim
---that runs its UI in a separate process holds the tty, not the server.
---@return string?
local function nvim_tty()
  local pid = vim.fn.getpid()
  for _ = 1, 4 do
    local code, stdout = pane.run({ "ps", "-o", "tty=,ppid=", "-p", tostring(pid) })
    local tty, ppid = stdout:match("^%s*(%S+)%s+(%d+)")
    if code ~= 0 or tty == nil then
      return nil
    end
    if tty:match("^tty") then
      return "/dev/" .. tty
    end
    pid = tonumber(ppid)
  end
  return nil
end

---@param tty string
---@return number? columns
local function columns(tty)
  local code, stdout = pane.run({ "stty", "-f", tty, "size" })
  return code == 0 and tonumber(stdout:match("^%s*%d+%s+(%d+)")) or nil
end

---Whether Neovim's split is zoomed over Claude's. Ghostty's AppleScript does not report zoom, and a user can zoom with
---Ghostty's own key, so this reads it from the widths. Ghostty does not resize a split that a zoom hides, so while
---zoomed Claude keeps the width of the last side-by-side reading, and Neovim, which then fills the tab, grows by at
---least Claude's width. Side by side, a resized window or a moved divider changes Claude's width too, splitting
---Neovim's pane again narrows Neovim, and a nudged window moves it by a column or two. So Neovim counts as zoomed when
---Claude's width is unchanged and Neovim grew by more than half of it. A misreading takes one more toggle to correct: a
---split narrower than half of Claude's closing beside Neovim reads as side by side, a wider one as zoomed, and a window
---narrowed by more than that while Claude is hidden as side by side. Before the first side-by-side reading, Neovim
---counts as zoomed when it fills at least the columns it filled before the split, which Claude's split now shares.
---@param handle ClaudeCodeGhosttyPane
---@return boolean
local function zoomed(handle)
  local nvim_cols, claude_cols = columns(handle.anchor_tty), columns(handle.tty)
  if nvim_cols == nil or claude_cols == nil then
    return false
  end
  local is_zoomed
  if handle.claude_cols ~= nil then
    is_zoomed = claude_cols == handle.claude_cols and nvim_cols > handle.nvim_cols + handle.claude_cols / 2
  else
    is_zoomed = handle.region ~= nil and nvim_cols >= handle.region
  end
  if not is_zoomed then
    handle.nvim_cols, handle.claude_cols = nvim_cols, claude_cols
  end
  return is_zoomed
end

function backend.available()
  -- tmux, zellij, screen and a Neovim :terminal inside Ghostty can keep TERM_PROGRAM, but give Neovim a tty that no
  -- Ghostty terminal has.
  local nested = vim.env.TMUX or vim.env.ZELLIJ or vim.env.STY or vim.env.NVIM
  return vim.fn.has("mac") == 1
    and vim.env.TERM_PROGRAM == "ghostty"
    and not nested
    and vim.fn.executable("osascript") == 1
end

function backend.spawn(argv, opts)
  local anchor_tty = nvim_tty()
  if anchor_tty == nil then
    return nil, "could not find the tty that Neovim runs in"
  end
  -- Ghostty runs the command as `bash -c "exec -l <command>"`, so each argument goes in single quotes. Ghostty does not
  -- start a command that holds an apostrophe, quoted in any way, so such an argument is refused here.
  local quoted = {}
  for i, arg in ipairs(argv) do
    if arg:find("'", 1, true) then
      return nil, "Ghostty cannot start a command with an apostrophe (') in an argument: " .. arg
    end
    quoted[i] = "'" .. arg .. "'"
  end
  local command = table.concat(quoted, " ")
  -- The split divides the columns Neovim fills now.
  local region = columns(anchor_tty)
  local ok, stdout, stderr = osascript(
    [[
set anchorId to missing value
repeat with t in terminals
  if (tty of t) is (item 1 of argv) then
    set anchorId to id of t
    exit repeat
  end if
end repeat
if anchorId is missing value then error "no Ghostty terminal has the tty " & (item 1 of argv)
set cfg to new surface configuration
set command of cfg to item 2 of argv
set initial working directory of cfg to item 3 of argv
set wait after command of cfg to ((item 5 of argv) is "1")
if (item 4 of argv) is "left" then
  set newTerm to split terminal id anchorId direction left with configuration cfg
else
  set newTerm to split terminal id anchorId direction right with configuration cfg
end if
return (id of newTerm) & linefeed & (tty of newTerm) & linefeed & anchorId]],
    { anchor_tty, command, opts.cwd, opts.side, opts.keep_open and "1" or "0" },
    SPAWN_TIMEOUT_MS
  )
  local id, tty, anchor = stdout:match("^(%S+)\n(%S+)\n(%S+)$")
  if not ok or id == nil then
    if stderr:match("timed out") then
      stderr = stderr
        .. ". If macOS asks whether Neovim's terminal may control Ghostty, allow it (System Settings > Privacy & "
        .. "Security > Automation) and try again"
    end
    return nil, stderr ~= "" and stderr or "Ghostty did not return the new terminal"
  end
  if opts.focus == false then
    osascript("focus terminal id (item 1 of argv)", { anchor })
  end
  return { id = id, tty = tty, anchor = anchor, anchor_tty = anchor_tty, keep_open = opts.keep_open, region = region }
end

---A split whose program exited or failed to start stays open with no process. With `keep_open` it is still Claude's
---split, which close removes. Without it Claude is gone, and a split that failed to start shows the error to the user.
---@param handle ClaudeCodeGhosttyPane
function backend.status(handle)
  local ok, stdout = osascript(
    "if exists terminal id (item 1 of argv) then\nreturn pid of terminal id (item 1 of argv)\nend if\nreturn -1",
    { handle.id }
  )
  local pid = tonumber(stdout)
  if not ok or pid == nil then
    -- Ghostty did not answer (Automation refused, a timeout): the split may still run.
    return "unknown"
  end
  if pid < 0 or (pid == 0 and not handle.keep_open) then
    return nil
  end
  return zoomed(handle) and "hidden" or "visible"
end

---@param handle ClaudeCodeGhosttyPane
local function toggle_zoom(handle)
  return (osascript('perform action "toggle_split_zoom" on terminal id (item 1 of argv)', { handle.anchor }))
end

---Only called on a visible split (`status` said so), so the toggle zooms.
---@param handle ClaudeCodeGhosttyPane
function backend.hide(handle)
  return toggle_zoom(handle)
end

---Only called on a hidden split. Ghostty keeps the split where it was, so the placement does not apply.
---@param handle ClaudeCodeGhosttyPane
function backend.show(handle)
  return toggle_zoom(handle)
end

---@param handle ClaudeCodeGhosttyPane
function backend.focus(handle)
  return (osascript("focus terminal id (item 1 of argv)", { handle.id }))
end

---@param handle ClaudeCodeGhosttyPane
function backend.close(handle)
  if zoomed(handle) then
    toggle_zoom(handle)
  end
  return (osascript("if exists terminal id (item 1 of argv) then close terminal id (item 1 of argv)", { handle.id }))
end

---@param handle ClaudeCodeGhosttyPane
function backend.send(handle, text, submit)
  -- `input text` pastes, so Ghostty brackets it when Claude asks for bracketed paste.
  local body = "input text (item 2 of argv) to terminal id (item 1 of argv)"
  if submit then
    body = body .. '\nsend key "enter" to terminal id (item 1 of argv)'
  end
  return (osascript(body, { handle.id, text }))
end

return pane.new(backend)
