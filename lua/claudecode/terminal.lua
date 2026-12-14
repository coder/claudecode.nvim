--- Module to manage a dedicated vertical split terminal for Claude Code.
--- Supports Snacks.nvim or a native Neovim terminal fallback.
--- @module 'claudecode.terminal'

local M = {}

local claudecode_server_module = require("claudecode.server.init")
local tabs_module = require("claudecode.terminal.tabs")

---@type ClaudeCodeTerminalConfig
local defaults = {
  split_side = "right",
  split_width_percentage = 0.30,
  diff_split_width_percentage = nil, -- optional terminal width while a diff is active; defaults to split_width_percentage
  provider = "auto",
  show_native_term_exit_tip = true,
  terminal_cmd = nil,
  provider_opts = {
    external_terminal_cmd = nil,
  },
  auto_close = true,
  auto_insert = true,
  env = {},
  snacks_win_opts = {},
  fix_streamed_paste = "auto", -- work around Neovim <0.12.2 paste fragmentation (#161): true|false|"auto"
  -- Working directory control
  cwd = nil, -- static cwd override
  git_repo_cwd = false, -- resolve to git root when spawning
  cwd_provider = nil, -- function(ctx) -> cwd string
  tabs = tabs_module.merge_config(nil),
}

M.defaults = defaults

-- Lazy load providers
local providers = {}
-- The pane providers (rex, ghostty) that were configured but are not available, so the fallback is reported once.
local warned_unavailable = {}
-- Whether each pane provider (rex, ghostty) is available, as "auto" first found it.
local auto_pane_available = {}

---Loads a terminal provider module
---@param provider_name string The name of the provider to load
---@return ClaudeCodeTerminalProvider? provider The provider module, or nil if loading failed
local function load_provider(provider_name)
  if not providers[provider_name] then
    local ok, provider = pcall(require, "claudecode.terminal." .. provider_name)
    if ok then
      providers[provider_name] = provider
    else
      return nil
    end
  end
  return providers[provider_name]
end

---Validates and enhances a custom table provider with smart defaults
---@param provider ClaudeCodeTerminalProvider The custom provider table to validate
---@return ClaudeCodeTerminalProvider? provider The enhanced provider, or nil if invalid
---@return string? error Error message if validation failed
local function validate_and_enhance_provider(provider)
  if type(provider) ~= "table" then
    return nil, "Custom provider must be a table"
  end

  -- Required functions that must be implemented
  local required_functions = {
    "setup",
    "open",
    "close",
    "simple_toggle",
    "focus_toggle",
    "get_active_bufnr",
    "is_available",
  }

  -- Validate all required functions exist and are callable
  for _, func_name in ipairs(required_functions) do
    local func = provider[func_name]
    if not func then
      return nil, "Custom provider missing required function: " .. func_name
    end
    -- Check if it's callable (function or table with __call metamethod)
    local is_callable = type(func) == "function"
      or (type(func) == "table" and getmetatable(func) and getmetatable(func).__call)
    if not is_callable then
      return nil, "Custom provider field '" .. func_name .. "' must be callable, got: " .. type(func)
    end
  end

  -- Create enhanced provider with defaults for optional functions
  -- Note: Don't deep copy to preserve spy functions in tests
  local enhanced_provider = provider

  -- Add default toggle function if not provided (calls simple_toggle for backward compatibility)
  if not enhanced_provider.toggle then
    enhanced_provider.toggle = function(cmd_string, env_table, effective_config)
      return enhanced_provider.simple_toggle(cmd_string, env_table, effective_config)
    end
  end

  -- Add default test function if not provided
  if not enhanced_provider._get_terminal_for_test then
    enhanced_provider._get_terminal_for_test = function()
      return nil
    end
  end

  return enhanced_provider, nil
end

---Gets the effective terminal provider, guaranteed to return a valid provider
---Falls back to native provider if configured provider is unavailable
---@return ClaudeCodeTerminalProvider provider The terminal provider module (never nil)
local function get_provider()
  local logger = require("claudecode.logger")

  -- Handle custom table provider
  if type(defaults.provider) == "table" then
    local custom_provider = defaults.provider --[[@as ClaudeCodeTerminalProvider]]
    local enhanced_provider, error_msg = validate_and_enhance_provider(custom_provider)
    if enhanced_provider then
      -- Check if custom provider is available
      local is_available_ok, is_available = pcall(enhanced_provider.is_available)
      if is_available_ok and is_available then
        logger.debug("terminal", "Using custom table provider")
        return enhanced_provider
      else
        local availability_msg = is_available_ok and "provider reports not available" or "error checking availability"
        logger.warn(
          "terminal",
          "Custom table provider configured but " .. availability_msg .. ". Falling back to 'native'."
        )
      end
    else
      logger.warn("terminal", "Invalid custom table provider: " .. error_msg .. ". Falling back to 'native'.")
    end
    -- Fall through to native provider
  elseif defaults.provider == "auto" then
    -- Rex, then Ghostty, then snacks, silently. Native is always available, so "auto" never picks external or none.
    -- A pane provider is checked once per module load, as snacks.lua checks Snacks: its check reads the environment and
    -- PATH, which a direnv hook can change mid-session, and a switch away from it would close the running pane.
    for _, name in ipairs({ "rex", "ghostty" }) do
      if auto_pane_available[name] == nil then
        local candidate = load_provider(name)
        auto_pane_available[name] = candidate ~= nil and candidate.is_available()
      end
      if auto_pane_available[name] then
        return load_provider(name)
      end
    end
    local snacks_provider = load_provider("snacks")
    if snacks_provider and snacks_provider.is_available() then
      return snacks_provider
    end
    -- Fall through to native provider
  elseif defaults.provider == "snacks" then
    local snacks_provider = load_provider("snacks")
    if snacks_provider and snacks_provider.is_available() then
      return snacks_provider
    else
      logger.warn("terminal", "'snacks' provider configured, but Snacks.nvim not available. Falling back to 'native'.")
    end
  elseif defaults.provider == "external" then
    local external_provider = load_provider("external")
    if external_provider then
      -- Check availability based on our config instead of provider's internal state
      local external_cmd = defaults.provider_opts and defaults.provider_opts.external_terminal_cmd

      local has_external_cmd = false
      if type(external_cmd) == "function" then
        has_external_cmd = true
      elseif type(external_cmd) == "string" and external_cmd ~= "" and external_cmd:find("%%s") then
        has_external_cmd = true
      end

      if has_external_cmd then
        return external_provider
      else
        logger.warn(
          "terminal",
          "'external' provider configured, but provider_opts.external_terminal_cmd not properly set. Falling back to 'native'."
        )
      end
    end
  elseif defaults.provider == "rex" or defaults.provider == "ghostty" then
    local pane_provider = load_provider(defaults.provider)
    if pane_provider and pane_provider.is_available() then
      return pane_provider
    end
    -- Every terminal call looks the provider up, so say it once: Neovim does not move into Rex or Ghostty later.
    if not warned_unavailable[defaults.provider] then
      warned_unavailable[defaults.provider] = true
      local where = defaults.provider == "rex"
          and "Neovim does not run in Rex (REX_BLOCK unset) or `rex` is not on PATH"
        or "Neovim does not run directly in Ghostty on macOS (TERM_PROGRAM is not 'ghostty', or Neovim runs inside tmux, zellij, screen or another Neovim)"
      logger.warn(
        "terminal",
        "'" .. defaults.provider .. "' provider configured, but " .. where .. ". Falling back to 'native'."
      )
    end
  elseif defaults.provider == "native" then
    -- noop, will use native provider as default below
    logger.debug("terminal", "Using native terminal provider")
  elseif defaults.provider == "none" then
    local none_provider = load_provider("none")
    if none_provider then
      logger.debug("terminal", "Using no-op terminal provider ('none')")
      return none_provider
    else
      logger.warn("terminal", "'none' provider configured but failed to load. Falling back to 'native'.")
    end
  elseif type(defaults.provider) == "string" then
    logger.warn(
      "terminal",
      "Invalid provider configured: " .. tostring(defaults.provider) .. ". Defaulting to 'native'."
    )
  else
    logger.warn(
      "terminal",
      "Invalid provider type: " .. type(defaults.provider) .. ". Must be string or table. Defaulting to 'native'."
    )
  end

  local native_provider = load_provider("native")
  if not native_provider then
    error("ClaudeCode: Critical error - native terminal provider failed to load")
  end
  return native_provider
end

---Builds the effective terminal configuration by merging defaults with overrides
---@param opts_override table? Optional overrides for terminal appearance
---@return table config The effective terminal configuration
local function build_config(opts_override)
  local effective_config = vim.deepcopy(defaults)
  if type(opts_override) == "table" then
    local validators = {
      split_side = function(val)
        return val == "left" or val == "right"
      end,
      split_width_percentage = function(val)
        return type(val) == "number" and val > 0 and val < 1
      end,
      snacks_win_opts = function(val)
        return type(val) == "table"
      end,
      tabs = function(val)
        return type(val) == "table"
      end,
      cwd = function(val)
        return val == nil or type(val) == "string"
      end,
      git_repo_cwd = function(val)
        return type(val) == "boolean"
      end,
      cwd_provider = function(val)
        local t = type(val)
        if t == "function" then
          return true
        end
        if t == "table" then
          local mt = getmetatable(val)
          return mt and mt.__call ~= nil
        end
        return false
      end,
    }
    for key, val in pairs(opts_override) do
      if effective_config[key] ~= nil and validators[key] and validators[key](val) then
        effective_config[key] = val
      end
    end
  end
  -- Resolve cwd at config-build time so providers receive it directly
  local cwd_ctx = {
    file = (function()
      local path = vim.fn.expand("%:p")
      if type(path) == "string" and path ~= "" then
        return path
      end
      return nil
    end)(),
    cwd = vim.fn.getcwd(),
  }
  cwd_ctx.file_dir = cwd_ctx.file and vim.fn.fnamemodify(cwd_ctx.file, ":h") or nil

  local resolved_cwd = nil
  -- Prefer provider function, then static cwd, then git root via resolver
  local requested_cwd = nil
  if effective_config.cwd_provider then
    local ok_p, res = pcall(effective_config.cwd_provider, cwd_ctx)
    if ok_p and type(res) == "string" and res ~= "" then
      requested_cwd = res
    end
  end
  if not requested_cwd and type(effective_config.cwd) == "string" and effective_config.cwd ~= "" then
    requested_cwd = effective_config.cwd
  end
  if requested_cwd then
    -- Only a leading `~` or `$VAR` is expanded, without a shell; the rest is taken as written. `vim.fn.expand` would
    -- run text between backticks as a shell command, and a `cwd_provider` result can come from the buffer name.
    resolved_cwd = require("claudecode.cwd").expand_leading(requested_cwd)
  end
  if not resolved_cwd and effective_config.git_repo_cwd then
    local ok_r, cwd_mod = pcall(require, "claudecode.cwd")
    if ok_r and cwd_mod and type(cwd_mod.git_root) == "function" then
      resolved_cwd = cwd_mod.git_root(cwd_ctx.file_dir or cwd_ctx.cwd)
    end
  end

  return {
    split_side = effective_config.split_side,
    split_width_percentage = effective_config.split_width_percentage,
    auto_close = effective_config.auto_close,
    auto_insert = effective_config.auto_insert,
    snacks_win_opts = effective_config.snacks_win_opts,
    cwd = resolved_cwd,
    tabs = tabs_module.merge_config(effective_config.tabs, defaults.tabs),
  }
end

---Checks if a terminal buffer is currently visible in any window
---@param bufnr number? The buffer number to check
---@return boolean True if the buffer is visible in any window, false otherwise
local function is_terminal_visible(bufnr)
  if not bufnr then
    return false
  end

  local bufinfo = vim.fn.getbufinfo(bufnr)
  if not (bufinfo and #bufinfo > 0) then
    return false
  end
  -- A config-hidden window (e.g. a Snacks float parked via
  -- nvim_win_set_config({hide=true}) to dodge the climbing-cursor bug #240/#183)
  -- still lists the buffer but is not actually on screen; don't count it.
  for _, win in ipairs(bufinfo[1].windows or {}) do
    if vim.api.nvim_win_is_valid(win) then
      local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
      if not (ok and cfg and cfg.hide == true) then
        return true
      end
    end
  end
  return false
end

---Builds a no_proxy value that is guaranteed to exclude the loopback hosts
---(localhost, 127.0.0.1, ::1) from any proxy, merging the given existing values
---(each a comma-separated list, nils allowed) order-preserving and de-duplicated.
---See issue #70: Claude must never proxy its loopback IDE WebSocket connection.
---@param ... string? Existing no_proxy/NO_PROXY values to merge ahead of the loopback hosts
---@return string combined The merged no_proxy value with loopback hosts guaranteed present
local function no_proxy_with_loopback(...)
  local entries = {}
  local seen = {}

  local function add_entry(entry)
    entry = entry:gsub("^%s+", ""):gsub("%s+$", "")
    if entry ~= "" and not seen[entry] then
      seen[entry] = true
      entries[#entries + 1] = entry
    end
  end

  -- select() (not ipairs over {...}) so a nil source does not truncate the rest.
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" then
      for entry in value:gmatch("[^,]+") do
        add_entry(entry)
      end
    end
  end

  for _, host in ipairs({ "localhost", "127.0.0.1", "::1" }) do
    add_entry(host)
  end

  return table.concat(entries, ",")
end

---Gets the claude command string and necessary environment variables
---@param cmd_args string? Optional arguments to append to the command
---@return string cmd_string The command string
---@return table env_table The environment variables table
local function get_claude_command_and_env(cmd_args)
  -- Inline get_claude_command logic
  local cmd_from_config = defaults.terminal_cmd
  local base_cmd
  if not cmd_from_config or cmd_from_config == "" then
    base_cmd = "claude" -- Default if not configured
  else
    base_cmd = cmd_from_config
  end

  local cmd_string
  if cmd_args and cmd_args ~= "" then
    cmd_string = base_cmd .. " " .. cmd_args
  else
    cmd_string = base_cmd
  end

  local sse_port_value = claudecode_server_module.state.port
  local env_table = {
    ENABLE_IDE_INTEGRATION = "true",
    FORCE_CODE_TERMINAL = "true",
  }

  if sse_port_value then
    env_table["CLAUDE_CODE_SSE_PORT"] = tostring(sse_port_value)
  end

  -- Merge custom environment variables from config
  for key, value in pairs(defaults.env) do
    env_table[key] = value
  end

  -- Issue #70: Claude honors http_proxy/all_proxy (proxy-from-env semantics) and, without a
  -- localhost exclusion, tunnels even its ws://127.0.0.1:<port> IDE connection through the
  -- proxy, so the handshake never reaches our server and queued @ mentions time out. Guarantee
  -- the loopback hosts bypass the proxy. This runs LAST -- after the config merge above and
  -- regardless of the inherited env (termopen layers env_table over the parent env) -- so the
  -- loopback exclusion always holds. We merge, rather than clobber, every existing source: the
  -- inherited shell no_proxy/NO_PROXY and any value the user set via the `env` config option.
  local combined_no_proxy =
    no_proxy_with_loopback(os.getenv("no_proxy"), os.getenv("NO_PROXY"), env_table["no_proxy"], env_table["NO_PROXY"])
  env_table["no_proxy"] = combined_no_proxy
  env_table["NO_PROXY"] = combined_no_proxy

  return cmd_string, env_table
end

---Common helper to open terminal without focus if not already visible
---@param opts_override table? Optional config overrides
---@param cmd_args string? Optional command arguments
---@return boolean visible True if terminal was opened or already visible
local function ensure_terminal_visible_no_focus(opts_override, cmd_args)
  local provider = get_provider()

  -- Check if provider has an ensure_visible method
  if provider.ensure_visible then
    provider.ensure_visible()
    return true
  end

  local active_bufnr = provider.get_active_bufnr()

  if is_terminal_visible(active_bufnr) then
    -- Terminal is already visible, do nothing
    return true
  end

  -- Terminal is not visible, open it without focus
  local effective_config = build_config(opts_override)
  local cmd_string, claude_env_table = get_claude_command_and_env(cmd_args)

  provider.open(cmd_string, claude_env_table, effective_config, false) -- false = don't focus
  return true
end

---Configures the terminal module.
---Merges user-provided terminal configuration with defaults and sets the terminal command.
---@param user_term_config ClaudeCodeTerminalConfig? Configuration options for the terminal.
---@param p_terminal_cmd string? The command to run in the terminal (from main config).
---@param p_env table? Custom environment variables to pass to the terminal (from main config).
function M.setup(user_term_config, p_terminal_cmd, p_env)
  if user_term_config == nil then -- Allow nil, default to empty table silently
    user_term_config = {}
  elseif type(user_term_config) ~= "table" then -- Warn if it's not nil AND not a table
    vim.notify("claudecode.terminal.setup expects a table or nil for user_term_config", vim.log.levels.WARN)
    user_term_config = {}
  end

  if p_terminal_cmd == nil or type(p_terminal_cmd) == "string" then
    defaults.terminal_cmd = p_terminal_cmd
  else
    vim.notify(
      "claudecode.terminal.setup: Invalid terminal_cmd provided: " .. tostring(p_terminal_cmd) .. ". Using default.",
      vim.log.levels.WARN
    )
    defaults.terminal_cmd = nil -- Fallback to default behavior
  end

  if p_env == nil or type(p_env) == "table" then
    defaults.env = p_env or {}
  else
    vim.notify(
      "claudecode.terminal.setup: Invalid env provided: " .. tostring(p_env) .. ". Using empty table.",
      vim.log.levels.WARN
    )
    defaults.env = {}
  end

  for k, v in pairs(user_term_config) do
    if k == "split_side" then
      if v == "left" or v == "right" then
        defaults.split_side = v
      else
        vim.notify("claudecode.terminal.setup: Invalid value for split_side: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "split_width_percentage" then
      if type(v) == "number" and v > 0 and v < 1 then
        defaults.split_width_percentage = v
      else
        vim.notify(
          "claudecode.terminal.setup: Invalid value for split_width_percentage: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "diff_split_width_percentage" then
      if v == nil or (type(v) == "number" and v > 0 and v < 1) then
        defaults.diff_split_width_percentage = v
      else
        vim.notify(
          "claudecode.terminal.setup: Invalid value for diff_split_width_percentage: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "provider" then
      if
        type(v) == "table"
        or v == "snacks"
        or v == "native"
        or v == "external"
        or v == "auto"
        or v == "none"
        or v == "rex"
        or v == "ghostty"
      then
        defaults.provider = v
      else
        -- A rejected value leaves `defaults.provider` as it was: "auto" until a valid value is set. Say so.
        local kept = type(defaults.provider) == "table" and "the custom provider table"
          or ("'" .. tostring(defaults.provider) .. "'")
        vim.notify(
          "claudecode.terminal.setup: Invalid value for provider: " .. tostring(v) .. ". Keeping " .. kept .. ".",
          vim.log.levels.WARN
        )
      end
    elseif k == "provider_opts" then
      -- Handle nested provider options
      if type(v) == "table" then
        defaults[k] = defaults[k] or {}
        for opt_k, opt_v in pairs(v) do
          if opt_k == "external_terminal_cmd" then
            if opt_v == nil or type(opt_v) == "string" or type(opt_v) == "function" then
              defaults[k][opt_k] = opt_v
            else
              vim.notify(
                "claudecode.terminal.setup: Invalid value for provider_opts.external_terminal_cmd: " .. tostring(opt_v),
                vim.log.levels.WARN
              )
            end
          else
            -- For other provider options, just copy them
            defaults[k][opt_k] = opt_v
          end
        end
      else
        vim.notify("claudecode.terminal.setup: Invalid value for provider_opts: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "show_native_term_exit_tip" then
      if type(v) == "boolean" then
        defaults.show_native_term_exit_tip = v
      else
        vim.notify(
          "claudecode.terminal.setup: Invalid value for show_native_term_exit_tip: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "auto_close" then
      if type(v) == "boolean" then
        defaults.auto_close = v
      else
        vim.notify("claudecode.terminal.setup: Invalid value for auto_close: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "auto_insert" then
      if type(v) == "boolean" then
        defaults.auto_insert = v
      else
        vim.notify("claudecode.terminal.setup: Invalid value for auto_insert: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "snacks_win_opts" then
      if type(v) == "table" then
        defaults.snacks_win_opts = v
      else
        vim.notify("claudecode.terminal.setup: Invalid value for snacks_win_opts", vim.log.levels.WARN)
      end
    elseif k == "fix_streamed_paste" then
      if type(v) == "boolean" or v == "auto" then
        defaults.fix_streamed_paste = v
      else
        vim.notify(
          "claudecode.terminal.setup: Invalid value for fix_streamed_paste: "
            .. tostring(v)
            .. " (expected true, false, or 'auto')",
          vim.log.levels.WARN
        )
      end
    elseif k == "cwd" then
      if v == nil or type(v) == "string" then
        defaults.cwd = v
      else
        vim.notify("claudecode.terminal.setup: Invalid value for cwd: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "git_repo_cwd" then
      if type(v) == "boolean" then
        defaults.git_repo_cwd = v
      else
        vim.notify("claudecode.terminal.setup: Invalid value for git_repo_cwd: " .. tostring(v), vim.log.levels.WARN)
      end
    elseif k == "cwd_provider" then
      local t = type(v)
      if t == "function" then
        defaults.cwd_provider = v
      elseif t == "table" then
        local mt = getmetatable(v)
        if mt and mt.__call then
          defaults.cwd_provider = v
        else
          vim.notify(
            "claudecode.terminal.setup: cwd_provider table is not callable (missing __call)",
            vim.log.levels.WARN
          )
        end
      else
        vim.notify("claudecode.terminal.setup: Invalid cwd_provider type: " .. tostring(t), vim.log.levels.WARN)
      end
    elseif k == "tabs" then
      defaults.tabs = tabs_module.merge_config(v, defaults.tabs)
    else
      if k ~= "terminal_cmd" then
        vim.notify("claudecode.terminal.setup: Unknown configuration key: " .. k, vim.log.levels.WARN)
      end
    end
  end

  tabs_module.setup_highlights()

  -- Setup providers with config
  get_provider().setup(defaults)

  -- Streamed-paste compatibility shim for #161 (no-op on Neovim >= 0.12.2).
  require("claudecode.terminal.paste_fix").apply(defaults.fix_streamed_paste)
end

---Opens or focuses the Claude terminal.
---@param opts_override table? Overrides for terminal appearance (split_side, split_width_percentage).
---@param cmd_args string? Arguments to append to the claude command.
function M.open(opts_override, cmd_args)
  local effective_config = build_config(opts_override)
  local cmd_string, claude_env_table = get_claude_command_and_env(cmd_args)

  get_provider().open(cmd_string, claude_env_table, effective_config)
end

---Closes the managed Claude terminal if it's open and valid.
function M.close()
  get_provider().close()
end

---Simple toggle: always show/hide the Claude terminal regardless of focus.
---@param opts_override table? Overrides for terminal appearance (split_side, split_width_percentage).
---@param cmd_args string? Arguments to append to the claude command.
function M.simple_toggle(opts_override, cmd_args)
  local effective_config = build_config(opts_override)
  local cmd_string, claude_env_table = get_claude_command_and_env(cmd_args)

  get_provider().simple_toggle(cmd_string, claude_env_table, effective_config)
end

---Smart focus toggle: switches to terminal if not focused, hides if currently focused.
---@param opts_override table (optional) Overrides for terminal appearance (split_side, split_width_percentage).
---@param cmd_args string|nil (optional) Arguments to append to the claude command.
function M.focus_toggle(opts_override, cmd_args)
  local effective_config = build_config(opts_override)
  local cmd_string, claude_env_table = get_claude_command_and_env(cmd_args)

  get_provider().focus_toggle(cmd_string, claude_env_table, effective_config)
end

---Toggle open terminal without focus if not already visible, otherwise do nothing.
---@param opts_override table? Overrides for terminal appearance (split_side, split_width_percentage).
---@param cmd_args string? Arguments to append to the claude command.
function M.toggle_open_no_focus(opts_override, cmd_args)
  ensure_terminal_visible_no_focus(opts_override, cmd_args)
end

---Ensures terminal is visible without changing focus. Creates if necessary, shows if hidden.
---@param opts_override table? Overrides for terminal appearance (split_side, split_width_percentage).
---@param cmd_args string? Arguments to append to the claude command.
function M.ensure_visible(opts_override, cmd_args)
  ensure_terminal_visible_no_focus(opts_override, cmd_args)
end

---Hides the Claude terminal when it is a floating window, so that it does not cover a diff. Only a provider that
---implements `hide_float` has a float to hide.
---@param tab number? Passed to the provider, which hides only a float in this tab (a float in any tab when nil).
---@return boolean hidden True when a visible float was hidden
function M.hide_float(tab)
  local provider = get_provider()
  if not provider.hide_float then
    return false
  end
  return provider.hide_float(tab) == true
end

---Toggles the Claude terminal open or closed (legacy function - use simple_toggle or focus_toggle).
---@param opts_override table? Overrides for terminal appearance (split_side, split_width_percentage).
---@param cmd_args string? Arguments to append to the claude command.
function M.toggle(opts_override, cmd_args)
  -- Default to simple toggle for backward compatibility
  M.simple_toggle(opts_override, cmd_args)
end

---Gets the buffer number of the currently active Claude Code terminal.
---This checks both Snacks and native fallback terminals.
---@return number|nil The buffer number if an active terminal is found, otherwise nil.
function M.get_active_terminal_bufnr()
  return get_provider().get_active_bufnr()
end

---Gets all live Claude Code terminal buffer numbers across open session tabs.
---@return number[]
function M.get_all_terminal_bufnrs()
  local provider = get_provider()
  if type(provider.get_all_bufnrs) == "function" then
    return provider.get_all_bufnrs()
  end
  local active = provider.get_active_bufnr()
  return active and { active } or {}
end

---Spawns a brand-new Claude Code session in a new tab inside the shared Claude window.
---@param opts_override table? Optional overrides (split_side, split_width_percentage, focus, name, tabs, ...).
---@param cmd_args string? Optional arguments to append to the claude command.
---@return ClaudeCodeSessionInfo|nil
function M.new_session(opts_override, cmd_args)
  local logger = require("claudecode.logger")
  local effective_config = build_config(opts_override)
  local cmd_string, claude_env_table = get_claude_command_and_env(cmd_args)
  local provider = get_provider()

  if type(provider.new_session) == "function" then
    return provider.new_session(cmd_string, claude_env_table, effective_config, {
      focus = opts_override and opts_override.focus,
      name = opts_override and opts_override.name,
      cmd_args = cmd_args,
    })
  end

  logger.warn("terminal", "Configured terminal provider does not support multiple session tabs; falling back to open.")
  provider.open(cmd_string, claude_env_table, effective_config)
  return nil
end

---Lists all open Claude Code sessions in tab order.
---@return ClaudeCodeSessionInfo[]
function M.list_sessions()
  local provider = get_provider()
  if type(provider.list_sessions) == "function" then
    return provider.list_sessions()
  end
  local active = provider.get_active_bufnr()
  if active then
    return {
      {
        index = 1,
        id = 1,
        bufnr = active,
        name = "Claude",
        active = true,
        alive = true,
        created_at = os.time(),
        cmd_args = nil,
      },
    }
  end
  return {}
end

---Gets metadata for the currently active Claude session tab.
---@return ClaudeCodeSessionInfo|nil
function M.get_active_session()
  local provider = get_provider()
  if type(provider.get_active_session) == "function" then
    return provider.get_active_session()
  end
  local sessions = M.list_sessions()
  return sessions[1]
end

---Switches to the 1-based Claude session tab `index`.
---@param index integer
---@param opts table? { focus?: boolean, preserve_mode?: boolean, enter_insert?: boolean }
---@return boolean
function M.select_session(index, opts)
  local logger = require("claudecode.logger")
  local provider = get_provider()
  if type(provider.switch_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  local sessions = M.list_sessions()
  if #sessions == 0 then
    logger.info("terminal", "No Claude Code sessions running")
    return false
  end
  if type(index) ~= "number" or index < 1 or index > #sessions then
    logger.warn("terminal", string.format("Claude session %s does not exist (%d open)", tostring(index), #sessions))
    return false
  end
  return provider.switch_session(index, build_config(), opts)
end

---Switches to the Claude session tab matching stable session `id`.
---@param id integer
---@param opts table?
---@return boolean
function M.select_session_by_id(id, opts)
  local provider = get_provider()
  if type(provider.switch_session_by_id) ~= "function" then
    return false
  end
  return provider.switch_session_by_id(id, build_config(), opts)
end

---Cycles to the next Claude session tab (wrapping around).
---@param opts table?
---@return boolean
function M.next_session(opts)
  local logger = require("claudecode.logger")
  local provider = get_provider()
  if type(provider.next_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  if not provider.next_session(build_config(), opts) then
    logger.info("terminal", "No Claude Code sessions running")
    return false
  end
  return true
end

---Cycles to the previous Claude session tab (wrapping around).
---@param opts table?
---@return boolean
function M.prev_session(opts)
  local logger = require("claudecode.logger")
  local provider = get_provider()
  if type(provider.prev_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  if not provider.prev_session(build_config(), opts) then
    logger.info("terminal", "No Claude Code sessions running")
    return false
  end
  return true
end

---Closes the specified session tab (or the active session when `index` is nil).
---@param index integer|nil
---@return boolean
function M.close_session(index)
  local provider = get_provider()
  if type(provider.close_session) == "function" then
    return provider.close_session(index)
  end
  provider.close()
  return true
end

---Closes the session tab matching stable session `id`.
---@param id integer
---@return boolean
function M.close_session_by_id(id)
  local provider = get_provider()
  if type(provider.close_session_by_id) == "function" then
    return provider.close_session_by_id(id)
  end
  return false
end

---Closes all open Claude Code session tabs and closes the Claude pane.
function M.close_all()
  local provider = get_provider()
  if type(provider.close_all) == "function" then
    provider.close_all()
  else
    provider.close()
  end
end

---Renames a Claude session tab (defaults to the active session).
---@param name string|nil
---@param index integer|nil
---@return boolean
function M.rename_session(name, index)
  local logger = require("claudecode.logger")
  local provider = get_provider()
  if type(provider.rename_session) ~= "function" then
    logger.warn("terminal", "Configured terminal provider does not support session tabs.")
    return false
  end
  if not provider.rename_session(index, name) then
    logger.warn("terminal", "No active Claude Code session to rename.")
    return false
  end
  return true
end

---Opens an interactive picker (`vim.ui.select`) listing all open Claude sessions plus "+ New Claude session".
function M.pick_session()
  local sessions = M.list_sessions()
  local items = {}
  for _, sess in ipairs(sessions) do
    table.insert(items, sess)
  end
  table.insert(items, { is_new = true })

  vim.ui.select(items, {
    prompt = "Claude Code Sessions:",
    format_item = function(item)
      if item.is_new then
        return "+ New Claude session"
      end
      return tabs_module.format_session_label(item)
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.is_new then
      M.new_session()
    else
      M.select_session_by_id(choice.id, { focus = true })
    end
  end)
end

---Sends raw text to the running Claude Code terminal's job channel, as if it were
---typed at the prompt. By default a trailing carriage return submits the line.
---
---Works for the in-editor providers ("native"/"snacks") and for the providers that run
---Claude in a multiplexer pane ("rex"/"ghostty"), which type into that pane. The
---"external" and "none" providers have no handle on Claude, so this warns and returns false. This function is synchronous and does NOT open the terminal: it
---requires one to already be running, otherwise it warns and returns false. The
---`:ClaudeCodeSendText` command is a thin wrapper around this.
---
---Multi-line text is wrapped in bracketed-paste markers (ESC[200~ ... ESC[201~) so
---embedded newlines arrive as one literal pasted block rather than several premature
---submits; the submit carriage return is sent after the closing marker so it still
---triggers submission. `chansend` writes straight to the PTY and bypasses `vim.paste`,
---so the `fix_streamed_paste` shim is irrelevant here.
---@param text string The text to send. Must be a non-empty string.
---@param opts { submit?: boolean, focus?: boolean }? `submit` (default true) appends a carriage return so Claude submits the line; `focus` (default false) focuses the terminal after a successful send.
---@return boolean success Whether the text was written to a terminal channel or pane.
function M.send_to_terminal(text, opts)
  local logger = require("claudecode.logger")

  if type(text) ~= "string" or text == "" then
    logger.warn("terminal", "send_to_terminal: no text provided")
    return false
  end

  opts = opts or {}
  local submit = opts.submit ~= false

  -- Normalize line endings so the ONLY submit byte is the trailing CR added below.
  -- A bare "\r" is Enter at Claude's prompt, so any interior CR (e.g. CRLF or old-Mac
  -- text from a programmatic caller) would otherwise fire one or more premature submits
  -- -- the exact failure mode the bracketed-paste wrapping exists to prevent.
  local normalized = (text:gsub("\r\n", "\n"):gsub("\r", "\n"))

  -- A provider that runs Claude in a multiplexer pane (rex, ghostty) types into that pane itself.
  local provider = get_provider()
  if provider.send_text then
    local sent = provider.send_text(normalized, submit) == true
    if sent and opts.focus then
      M.open()
    end
    return sent
  end

  local bufnr = provider.get_active_bufnr()
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    local provider_name = type(defaults.provider) == "string" and defaults.provider or "custom"
    if provider_name == "none" or provider_name == "external" then
      logger.warn(
        "terminal",
        string.format(
          "Cannot send text: terminal.provider=%q runs Claude outside Neovim, so there is no pane to "
            .. "write to. Use the 'native', 'snacks', 'rex' or 'ghostty' provider to send text programmatically.",
          provider_name
        )
      )
    else
      logger.warn("terminal", "Cannot send text: no Claude terminal is currently running.")
    end
    return false
  end

  -- termopen() sets both b:terminal_job_id and the 'channel' option to the job id. The 'channel'
  -- fallback covers a Neovim that stops setting b:terminal_job_id, which is deprecated.
  local chan = vim.b[bufnr] and vim.b[bufnr].terminal_job_id
  if not chan or chan == 0 then
    chan = vim.bo[bufnr].channel
  end
  if not chan or chan == 0 then
    logger.warn("terminal", "Cannot send text: no terminal job channel for buffer " .. tostring(bufnr))
    return false
  end

  local payload = normalized
  if string.find(normalized, "\n", 1, true) then
    -- Multi-line: bracketed paste so the newlines arrive as one literal block.
    payload = "\27[200~" .. normalized .. "\27[201~"
  end
  if submit then
    payload = payload .. "\r"
  end

  -- chansend can reject (0 bytes) or error if the channel is closed -- e.g. a recovered
  -- terminal whose process already exited but whose buffer is still valid. Honor that
  -- instead of reporting a false success.
  local ok_send, written = pcall(vim.fn.chansend, chan, payload)
  if not ok_send or written == 0 then
    logger.warn("terminal", "Cannot send text: the Claude terminal channel is closed (the process may have exited).")
    return false
  end
  logger.debug(
    "terminal",
    string.format(
      "send_to_terminal: wrote %d byte(s) to channel %s (submit=%s)",
      #payload,
      tostring(chan),
      tostring(submit)
    )
  )

  if opts.focus then
    M.open()
  end

  return true
end

---Gets the managed terminal instance for testing purposes.
-- NOTE: This function is intended for use in tests to inspect internal state.
-- The underscore prefix indicates it's not part of the public API for regular use.
---@return table|nil terminal The managed terminal instance, or nil.
function M._get_managed_terminal_for_test()
  local provider = get_provider()
  if provider and provider._get_terminal_for_test then
    return provider._get_terminal_for_test()
  end
  return nil
end

return M
