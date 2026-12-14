--- Claude Code in a pane of the terminal multiplexer that hosts Neovim, instead of a Neovim terminal buffer.
--- The `rex` and `ghostty` providers pass a backend to `M.new`, which builds the provider around it.
---@module 'claudecode.terminal.pane'

local M = {}

local logger = require("claudecode.logger")
local owned = require("claudecode.terminal.owned")
local utils = require("claudecode.utils")

---"unknown" when the multiplexer could not be asked: the pane may still run, so the provider keeps it and starts no other.
---@alias ClaudeCodePaneStatus "visible"|"hidden"|"unknown"

---@class ClaudeCodePanePlacement
---@field side "left"|"right" Where the pane goes beside Neovim's pane
---@field width number The pane's share of the width, between 0 and 1

---@class ClaudeCodePaneSpawnOpts: ClaudeCodePanePlacement
---@field cwd string
---@field focus boolean
---@field keep_open boolean Keep the pane open after Claude exits

---A backend speaks to one multiplexer. Each call runs synchronously.
---@class ClaudeCodePaneBackend
---@field name string The provider name, for messages
---@field available fun(): boolean Whether Neovim runs inside this multiplexer and its tool is installed
---@field spawn fun(argv: string[], opts: ClaudeCodePaneSpawnOpts): any, string? Run argv in a new pane; returns its handle, or nil and an error
---@field find? fun(): any The handle of a pane this Neovim started, found in the multiplexer, or nil
---@field status fun(handle: any): ClaudeCodePaneStatus? nil when the pane is gone
---@field hide fun(handle: any): boolean Take the pane off screen and keep Claude running
---@field show fun(handle: any, placement: ClaudeCodePanePlacement): boolean Put a hidden pane back beside Neovim
---@field focus fun(handle: any): boolean
---@field close fun(handle: any): boolean Whether the pane is gone
---@field send fun(handle: any, text: string, submit: boolean): boolean Type `text` at Claude's prompt, then Enter when `submit`

---Runs a program to completion, without a shell, and returns its exit code and output. stdout and stderr are kept
---apart so that a warning on stderr cannot spoil JSON on stdout. Works on Neovim 0.8, which has no `vim.system`.
---@param argv string[]
---@param input string? Written to the program's stdin
---@param timeout_ms number? Default 5000
---@return integer code -1 when the program did not start, timed out or was interrupted (Ctrl-C)
---@return string stdout
---@return string stderr
function M.run(argv, input, timeout_ms)
  local stdout, stderr = {}, {}
  local ok, job = pcall(vim.fn.jobstart, argv, {
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      stdout = data or {}
    end,
    on_stderr = function(_, data)
      stderr = data or {}
    end,
  })
  if not ok or type(job) ~= "number" or job <= 0 then
    return -1, "", "could not start " .. tostring(argv[1])
  end
  if input then
    vim.fn.chansend(job, input)
  end
  vim.fn.chanclose(job, "stdin")
  local code = vim.fn.jobwait({ job }, timeout_ms or 5000)[1]
  if code < 0 then
    -- -1 is the timeout, -2 a Ctrl-C during the wait. Either leaves the program running.
    pcall(vim.fn.jobstop, job)
    return -1, "", tostring(argv[1]) .. (code == -1 and " timed out" or " was interrupted")
  end
  return code, table.concat(stdout, "\n"), table.concat(stderr, "\n")
end

-- The pane providers, by name: rex and ghostty. Each loaded one registers in `closers` a close of its saved pane
-- that, unlike its `close`, stops no Claude of another provider.
local PANE_PROVIDERS = { "rex", "ghostty" }
---@type table<string, fun()>
local closers = {}

---Closes a pane that the `rex` or `ghostty` provider started before a reload changed the provider to `in_use`. Its
---handle stays in `_G.claudecode_pane_handles`, which a reload keeps. Nothing else controls that Claude, and it would
---stay connected beside the one that `in_use` starts. Each close waits on the multiplexer, which runs scheduled callbacks.
---@param in_use string The provider now in use
---@return boolean waited Whether a saved pane was there, so the call waited on the multiplexer and ran callbacks, closed
---or not. A failed close warns, and keeps the handle for the next try.
function M.stop_saved(in_use)
  local handles = _G.claudecode_pane_handles or {}
  local waited = false
  for _, name in ipairs(PANE_PROVIDERS) do
    if name ~= in_use and handles[name] ~= nil then
      waited = true
      -- Loading the provider registers its closer.
      require("claudecode.terminal." .. name)
      closers[name]()
      if handles[name] == nil then
        vim.notify(
          string.format(
            "Stopped the Claude that the %s provider started, because the %s provider is in use.",
            name,
            in_use
          ),
          vim.log.levels.WARN
        )
      end
    end
  end
  return waited
end

-- Sources the env file named by $0, deletes it, and runs the command. No apostrophe: Ghostty cannot start one.
local ENV_LOADER = 'set -a; . "$0"; set +a; rm -f -- "$0"; exec "$@"'

---Builds a terminal provider that runs Claude in a pane that `backend` manages.
---@param backend ClaudeCodePaneBackend
---@return ClaudeCodeTerminalProvider
function M.new(backend)
  ---@type ClaudeCodeTerminalProvider
  local provider = {}
  -- A reload of the plugin builds a new provider, so the handle also lives in a global that the reload keeps. Without it
  -- a backend with no `find` would start a second Claude, and the first would stay open after Neovim exits.
  _G.claudecode_pane_handles = _G.claudecode_pane_handles or {}
  local saved = _G.claudecode_pane_handles
  local handle = saved[backend.name]
  -- An open, close or toggle is under way (see `exclusive`).
  local busy = false
  -- A close that came while another operation waited. That operation closes the pane when it is done.
  local close_requested = false

  local function set_handle(new_handle)
    handle = new_handle
    saved[backend.name] = new_handle
  end
  ---@type ClaudeCodeTerminalConfig
  local term_config = {}

  -- The status until the next turn of the event loop. A tree add sends each file in one loop, and each send opens
  -- Claude without focus: one query to the multiplexer serves them all.
  ---@type { status: ClaudeCodePaneStatus?, warned: boolean? }?
  local cached

  ---@param status ClaudeCodePaneStatus?
  local function remember(status)
    local entry = { status = status }
    cached = entry
    vim.schedule(function()
      if cached == entry then
        cached = nil
      end
    end)
  end

  ---The status of our pane. Forgets a pane that is gone, and adopts one this Neovim started before a plugin reload.
  ---@return ClaudeCodePaneStatus?
  local function current_status()
    if cached then
      return cached.status
    end
    if handle == nil and backend.find then
      set_handle(backend.find())
    end
    local status = handle ~= nil and backend.status(handle) or nil
    if status == nil then
      set_handle(nil)
    end
    remember(status)
    return status
  end

  local function warn_unknown()
    if cached and cached.warned then
      return
    end
    if cached then
      cached.warned = true
    end
    vim.notify(
      string.format("ClaudeCode: could not ask %s about Claude's pane. Try again.", backend.name),
      vim.log.levels.WARN
    )
  end

  ---Stops a Claude that another provider started before a reload changed the provider: native or snacks in a Neovim
  ---terminal, or the other pane provider. Nothing controls that Claude any more, and it would stay connected beside
  ---the one in this pane.
  local function stop_other_claude()
    M.stop_saved(backend.name)
    for _, other in ipairs({ { owned.NATIVE_MARK, "native" }, { owned.SNACKS_MARK, "snacks" } }) do
      if owned.stop_other(other[1], other[2]) then
        vim.notify(
          string.format(
            "Stopped the Claude that the %s provider started, because the %s provider is in use.",
            other[2],
            backend.name
          ),
          vim.log.levels.WARN
        )
      end
    end
  end

  ---Closes our pane, and keeps its handle when the multiplexer did not close it, so that a later close can.
  local function close_pane()
    if backend.close(handle) then
      set_handle(nil)
      remember(nil)
    else
      cached = nil
      vim.notify(
        string.format("ClaudeCode: could not close Claude's %s pane. Try again.", backend.name),
        vim.log.levels.WARN
      )
    end
  end

  ---@param config table
  ---@return ClaudeCodePanePlacement
  local function placement(config)
    return {
      side = config.split_side == "left" and "left" or "right",
      width = config.split_width_percentage or 0.30,
    }
  end

  local function close_on_exit()
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = vim.api.nvim_create_augroup("ClaudeCodePane_" .. backend.name, { clear = true }),
      callback = function()
        -- Claude would stay connected to a server that is about to stop, as the native terminal does not. No status
        -- query first: closing a pane that is gone does no harm, and each query can wait on the multiplexer.
        if handle ~= nil then
          backend.close(handle)
        end
        set_handle(nil)
      end,
    })
  end

  function provider.setup(config)
    term_config = config or {}
    if handle ~= nil then
      -- A pane adopted across a reload still closes with Neovim.
      close_on_exit()
    end
  end

  ---Runs `fn` as the only operation on the pane. Each backend call waits on the multiplexer (a spawn up to a minute, for
  ---Ghostty's consent dialog), and while it waits Neovim can run a callback that opens or closes Claude. Such an open
  ---returns at once, so it cannot start a second pane or have its handle dropped by a close, and such a close runs
  ---once `fn` is done.
  ---@param fn function
  ---@return any result What `fn` returned, or nil when another operation is under way
  local function exclusive(fn, ...)
    if busy then
      return nil
    end
    busy = true
    close_requested = false
    -- pcall: a backend can raise on the multiplexer's output, and `busy` must not stay set.
    local ok, err = pcall(fn, ...)
    local result = ok and err or nil
    if ok and close_requested then
      ok, err = pcall(function()
        if current_status() ~= nil then
          close_pane()
        end
      end)
    end
    busy = false
    close_requested = false
    if not ok then
      error(err, 0)
    end
    return result
  end

  closers[backend.name] = function()
    exclusive(function()
      if current_status() ~= nil then
        close_pane()
      end
    end)
  end

  ---@param cmd_string string
  ---@param env_table table
  ---@param config table
  ---@param focus boolean?
  local function open(cmd_string, env_table, config, focus)
    focus = focus ~= false
    config = config or term_config
    local status = current_status()
    if status == "unknown" then
      warn_unknown()
      return
    elseif status ~= nil then
      if status == "hidden" then
        -- Later sends in this turn of the loop must not show it again: for Ghostty, showing toggles a zoom.
        if backend.show(handle, placement(config)) then
          remember("visible")
        else
          cached = nil
        end
      end
      if focus then
        backend.focus(handle)
      end
      return
    end

    local argv = utils.parse_command(cmd_string)
    if #argv == 0 then
      vim.notify("ClaudeCode: the Claude command is empty", vim.log.levels.ERROR)
      return
    end
    -- The pane starts from the multiplexer's environment, not Neovim's. Run the `claude` that Neovim would run, with
    -- Neovim's PATH, as the native terminal does.
    local exe = vim.fn.exepath(argv[1])
    if exe ~= "" then
      argv[1] = exe
    end
    local env = {}
    for key, value in pairs(env_table or {}) do
      env[key] = value
    end
    if env.PATH == nil and vim.env.PATH then
      env.PATH = vim.env.PATH
    end
    -- The lock file that tells Claude the port and token is under Neovim's CLAUDE_CONFIG_DIR (lockfile.lua).
    if env.CLAUDE_CONFIG_DIR == nil and vim.env.CLAUDE_CONFIG_DIR then
      env.CLAUDE_CONFIG_DIR = vim.env.CLAUDE_CONFIG_DIR
    end

    -- The env goes to a file in Neovim's private temp directory (mode 0700), not into the pane's arguments, where another
    -- user could list it with `ps`. The shell of ENV_LOADER sources the file, deletes it and runs Claude.
    local lines = {}
    local keys = vim.tbl_keys(env)
    table.sort(keys)
    for _, key in ipairs(keys) do
      if type(key) ~= "string" or not key:match("^[%a_][%w_]*$") then
        vim.notify("ClaudeCode: not a valid environment variable name: " .. tostring(key), vim.log.levels.ERROR)
        return
      end
      lines[#lines + 1] = key .. "='" .. tostring(env[key]):gsub("'", "'\\''") .. "'"
    end
    local env_file = vim.fn.tempname()
    local file, file_err = io.open(env_file, "w")
    if not file then
      vim.notify("ClaudeCode: could not write the environment file: " .. tostring(file_err), vim.log.levels.ERROR)
      return
    end
    file:write(table.concat(lines, "\n") .. "\n")
    file:close()
    local wrapped = { "/bin/sh", "-c", ENV_LOADER, env_file }
    vim.list_extend(wrapped, argv)

    local spawn_opts = placement(config) --[[@as ClaudeCodePaneSpawnOpts]]
    spawn_opts.cwd = config.cwd or vim.fn.getcwd()
    spawn_opts.focus = focus
    spawn_opts.keep_open = config.auto_close == false
    stop_other_claude()
    local spawned, new_handle, err = pcall(backend.spawn, wrapped, spawn_opts)
    if not spawned then
      new_handle, err = nil, new_handle
    end
    if new_handle == nil then
      os.remove(env_file)
      vim.notify(
        string.format(
          'ClaudeCode: could not open a %s pane: %s. Set terminal.provider = "snacks" or "native" to run Claude in Neovim instead.',
          backend.name,
          tostring(err)
        ),
        vim.log.levels.ERROR
      )
      return
    end
    set_handle(new_handle)
    remember("visible")
    close_on_exit()
    logger.debug("terminal", "Opened a " .. backend.name .. " pane for Claude")
  end

  function provider.open(cmd_string, env_table, config, focus)
    exclusive(open, cmd_string, env_table, config, focus)
  end

  function provider.close()
    if busy then
      close_requested = true
      return
    end
    exclusive(function()
      if current_status() ~= nil then
        close_pane()
      else
        stop_other_claude()
      end
    end)
  end

  ---Shows a hidden pane with focus, hides a visible one, and opens one when there is none.
  local function toggle(cmd_string, env_table, config)
    local status = current_status()
    if status == "visible" then
      if backend.hide(handle) then
        remember("hidden")
      else
        cached = nil
      end
    elseif status == "unknown" then
      warn_unknown()
    else
      open(cmd_string, env_table, config, true)
    end
  end

  function provider.simple_toggle(cmd_string, env_table, config)
    exclusive(toggle, cmd_string, env_table, config)
  end

  ---Neovim has the focus whenever this runs from one of its keys, so it always moves focus to the pane.
  function provider.focus_toggle(cmd_string, env_table, config)
    provider.open(cmd_string, env_table, config, true)
  end

  function provider.toggle(cmd_string, env_table, config)
    provider.simple_toggle(cmd_string, env_table, config)
  end

  -- No `ensure_visible`: without it the dispatcher calls `open` without focus, which shows a hidden pane and starts one
  -- when none runs, as `ensure_visible` and `toggle_open_no_focus` promise.

  ---Claude does not run in a Neovim buffer.
  function provider.get_active_bufnr()
    return nil
  end

  function provider.is_available()
    return backend.available()
  end

  ---@param text string Text with "\n" line breaks only
  ---@param submit boolean
  ---@return boolean
  function provider.send_text(text, submit)
    -- Under the same guard as open and close: a close from a callback during the status query must not leave the
    -- send with a pane that is gone.
    if busy then
      logger.warn("terminal", "Cannot send text: the Claude " .. backend.name .. " pane is being opened or closed.")
      return false
    end
    return exclusive(function()
      if current_status() == nil then
        logger.warn("terminal", "Cannot send text: no Claude " .. backend.name .. " pane is running.")
        return false
      end
      if not backend.send(handle, text, submit) then
        logger.warn("terminal", "Cannot send text: the " .. backend.name .. " pane did not take it.")
        return false
      end
      return true
    end) == true
  end

  return provider
end

return M
