---Native Neovim terminal provider for Claude Code with multi-session tab support.
---@module 'claudecode.terminal.native'

local M = {}

local logger = require("claudecode.logger")
local owned = require("claudecode.terminal.owned")
local pane_provider = require("claudecode.terminal.pane")
local tabs = require("claudecode.terminal.tabs")
local utils = require("claudecode.utils")

---@class NativeSession
---@field id integer
---@field buf integer
---@field jobid integer|nil
---@field auto_close boolean
---@field started_at integer|nil
---@field name string
---@field custom_name boolean
---@field cmd_args string|nil
---@field created_at integer
---@field closing boolean|nil

---@type number|nil
local winid = nil
---@type NativeSession[]
local sessions = {}
---@type integer|nil
local active_idx = nil
local next_session_id = 1
local winbar_owned = false
local tip_shown = false
-- Whether get_active_bufnr already looked for terminals to adopt after a reload.
local adoption_checked = false
-- Whether a start runs, from its split/buffer creation to state recording.
local starting = false
-- A close() that an autocmd of a start called. Runs once the start returns.
local close_after_start = false

local OWNED_MARK = owned.NATIVE_MARK
local job_ended = owned.job_ended

---@type ClaudeCodeTerminalConfig
local config = require("claudecode.terminal").defaults

local function active_session()
  if active_idx and sessions[active_idx] then
    return sessions[active_idx]
  end
  if #sessions > 0 then
    active_idx = math.min(active_idx or 1, #sessions)
    return sessions[active_idx]
  end
  active_idx = nil
  return nil
end

local function is_session_buf(buf)
  for _, sess in ipairs(sessions) do
    if sess.buf == buf then
      return true
    end
  end
  return false
end

local function find_session_index_by_buf(buf)
  for i, sess in ipairs(sessions) do
    if sess.buf == buf then
      return i
    end
  end
  return nil
end

local function find_session_index_by_id(id)
  for i, sess in ipairs(sessions) do
    if sess.id == id then
      return i
    end
  end
  return nil
end

local function session_to_info(sess, idx)
  local alive = sess.buf ~= nil and vim.api.nvim_buf_is_valid(sess.buf) and not job_ended(sess.buf)
  return {
    index = idx,
    id = sess.id,
    bufnr = sess.buf,
    name = tabs.resolve_session_name(sess, config),
    active = idx == active_idx,
    alive = alive,
    created_at = sess.created_at,
    cmd_args = sess.cmd_args,
  }
end

-- nvim_win_close raises E444 for the only window of the only tab page. Floating windows do not count.
local function is_last_window(win)
  if #vim.api.nvim_list_tabpages() > 1 then
    return false
  end
  for _, other in ipairs(vim.api.nvim_list_wins()) do
    if other ~= win and vim.api.nvim_win_get_config(other).relative == "" then
      return false
    end
  end
  return true
end

local function refresh_winbar(effective_config)
  if not (winid and vim.api.nvim_win_is_valid(winid)) then
    return
  end
  local cfg = effective_config or config
  local should_show = tabs.should_show_winbar(#sessions, cfg)
  if should_show then
    winbar_owned = true
    tabs.apply_winbar(winid, #sessions, cfg)
  elseif winbar_owned then
    winbar_owned = false
    tabs.apply_winbar(winid, 0, cfg)
  end
end

---Find or validate the shared pane window displaying one of our session buffers.
---@return number|nil
local function find_pane_window()
  if #sessions == 0 then
    winid = nil
    return nil
  end
  if winid and vim.api.nvim_win_is_valid(winid) then
    local shown = vim.api.nvim_win_get_buf(winid)
    if is_session_buf(shown) then
      return winid
    end
  end
  local act = active_session()
  local fallback = nil
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local shown = vim.api.nvim_win_get_buf(win)
      if act and shown == act.buf then
        winid = win
        return winid
      elseif not fallback and is_session_buf(shown) then
        fallback = win
      end
    end
  end
  winid = fallback
  return winid
end

local function is_pane_visible()
  return find_pane_window() ~= nil
end

---Remove session at `idx` from `sessions`, updating `active_idx`, swapping an adjacent
---session into `winid` if visible, or closing `winid` if it was the last session.
---@param idx integer
---@param opts? { close_window_if_last?: boolean, delete_buf?: boolean, effective_config?: table }
local function remove_session_at(idx, opts)
  opts = opts or {}
  local sess = sessions[idx]
  if not sess then
    return
  end

  local was_active = (idx == active_idx)
  local pane_win = find_pane_window()
  local win_showing_this = pane_win
    and vim.api.nvim_win_is_valid(pane_win)
    and vim.api.nvim_win_get_buf(pane_win) == sess.buf

  table.remove(sessions, idx)
  if #sessions == 0 then
    active_idx = nil
  elseif idx < (active_idx or 1) then
    active_idx = active_idx - 1
  elseif was_active then
    active_idx = math.min(idx, #sessions)
  else
    active_idx = math.min(active_idx or 1, #sessions)
  end

  if #sessions > 0 then
    local next_sess = active_session()
    if win_showing_this and next_sess and vim.api.nvim_buf_is_valid(next_sess.buf) then
      tabs.set_win_buf(pane_win, next_sess.buf, { ignore_bufenter = true })
    end
    refresh_winbar(opts.effective_config)
  else
    if opts.close_window_if_last and win_showing_this and not is_last_window(pane_win) then
      pcall(vim.api.nvim_win_close, pane_win, true)
    end
    winid = nil
  end

  if opts.delete_buf and sess.buf and vim.api.nvim_buf_is_valid(sess.buf) then
    pcall(vim.api.nvim_buf_delete, sess.buf, { force = true })
  end
end

---Handle natural process exit for a tracked session.
---@param sess NativeSession
---@param effective_config table|nil
local function handle_session_exited(sess, effective_config)
  local idx = find_session_index_by_buf(sess.buf)
  if not idx or sessions[idx] ~= sess then
    return
  end

  logger.debug("terminal", "Native terminal session exited:", sess.id)
  if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) then
    vim.b[sess.buf][OWNED_MARK] = nil
  end

  local is_last = (#sessions == 1)
  remove_session_at(idx, {
    close_window_if_last = sess.auto_close,
    -- For the last session, match upstream native.lua (close window on auto_close, do not delete buffer).
    -- When other tabs remain, delete the exited tab's buffer if auto_close is enabled.
    delete_buf = (not is_last) and sess.auto_close,
    effective_config = effective_config,
  })
end

---Prune invalid buffers and any sessions whose job has already ended.
local function prune_ended_sessions()
  for i = #sessions, 1, -1 do
    local sess = sessions[i]
    if not (sess.buf and vim.api.nvim_buf_is_valid(sess.buf)) then
      remove_session_at(i, { close_window_if_last = false, delete_buf = false })
    elseif job_ended(sess.buf) then
      handle_session_exited(sess, config)
    end
  end
end

local function attach_session_autocmds(sess, effective_config, adopted)
  if not (vim.api and vim.api.nvim_create_augroup and vim.api.nvim_create_autocmd) then
    return
  end
  local group_name = adopted and "ClaudeCodeNativeAdopted" or "ClaudeCodeNativeSessions"
  local group = vim.api.nvim_create_augroup(group_name, { clear = false })
  if adopted and vim.api.nvim_clear_autocmds then
    vim.api.nvim_clear_autocmds({ group = group, buffer = sess.buf })
  end

  if adopted then
    vim.api.nvim_create_autocmd("TermClose", {
      group = group,
      buffer = sess.buf,
      once = true,
      callback = function()
        vim.schedule(function()
          handle_session_exited(sess, effective_config)
        end)
      end,
    })
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = sess.buf,
    once = true,
    callback = function()
      local idx = find_session_index_by_buf(sess.buf)
      if idx and sessions[idx] == sess then
        remove_session_at(idx, {
          close_window_if_last = false,
          delete_buf = false,
          effective_config = effective_config,
        })
      end
    end,
  })
end

---Tracks all live native Claude terminal buffers that survived a module reload.
---@return boolean adopted
local function adopt_existing_terminals()
  if #sessions > 0 then
    return false
  end
  local bufs = owned.find_all(OWNED_MARK)
  if #bufs == 0 then
    return false
  end

  local max_id = next_session_id - 1
  local found_win = nil
  local found_active_idx = nil

  for i, buf in ipairs(bufs) do
    local stored_id = vim.b[buf] and vim.b[buf].claudecode_session_id
    local id = type(stored_id) == "number" and stored_id or (max_id + 1)
    if id > max_id then
      max_id = id
    end
    local stored_name = vim.b[buf] and vim.b[buf].claudecode_session_name
    local custom_name = vim.b[buf] and vim.b[buf].claudecode_session_custom_name == true
    local name = tabs.sanitize_name(stored_name) or "Claude"

    ---@type NativeSession
    local sess = {
      id = id,
      buf = buf,
      jobid = vim.bo[buf].channel,
      auto_close = config.auto_close and true or false,
      started_at = nil,
      name = name,
      custom_name = custom_name,
      cmd_args = nil,
      created_at = os.time(),
      closing = false,
    }
    table.insert(sessions, sess)
    attach_session_autocmds(sess, config, true)
    tabs.setup_buffer_keymaps(buf, config)

    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        if not found_win then
          found_win = win
          found_active_idx = i
        end
        break
      end
    end
  end

  next_session_id = max_id + 1
  active_idx = found_active_idx or 1
  winid = found_win
  if winid then
    refresh_winbar(config)
  end
  logger.debug("terminal", "Recovered", #sessions, "existing native Claude terminal(s)")
  return true
end

---Stops a Claude that the snacks provider, or a pane provider (`rex`, `ghostty`), started before a reload. The provider
---choice changed since, so nothing controls that Claude, and it would run beside the one that this provider starts.
local function stop_snacks_terminal()
  pane_provider.stop_saved("native")
  if owned.stop_other(owned.SNACKS_MARK, "snacks") then
    vim.notify(
      "Stopped the Claude that the snacks provider started, because the native provider is in use.",
      vim.log.levels.WARN
    )
  end
end

local show_hidden_terminal
local close_session_internal

local function create_split_window(effective_config)
  local width = math.floor(vim.o.columns * (effective_config.split_width_percentage or 0.30))
  local full_height = vim.o.lines
  local placement_modifier = effective_config.split_side == "left" and "topleft " or "botright "
  vim.cmd(placement_modifier .. width .. "vsplit")
  local new_winid = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_height(new_winid, full_height)
  return new_winid
end

---Spawn a new native terminal session, reusing the existing pane window if visible.
---@param cmd_string string
---@param env_table table
---@param effective_config table
---@param focus boolean
---@param session_opts table|nil
---@return NativeSession|nil
local function start_terminal(cmd_string, env_table, effective_config, focus, session_opts)
  session_opts = session_opts or {}
  local original_win = vim.api.nvim_get_current_win()
  local existing_win = find_pane_window()
  local reusing_win = existing_win ~= nil
  local prev_active_sess = active_session()

  local target_win
  if reusing_win then
    target_win = existing_win
  else
    target_win = create_split_window(effective_config)
  end

  local tabs_cfg = (effective_config and effective_config.tabs) or (config and config.tabs) or tabs.defaults
  local listed = not (tabs_cfg.enabled ~= false and tabs_cfg.unlist_buffers == true)
  local new_bufnr = vim.api.nvim_create_buf(listed, false)
  vim.b[new_bufnr][OWNED_MARK] = true
  vim.bo[new_bufnr].bufhidden = "hide"
  if not listed then
    vim.bo[new_bufnr].buflisted = false
  end

  if reusing_win then
    tabs.set_win_buf(target_win, new_bufnr, { ignore_bufenter = true })
  else
    utils.win_set_buf_in_split(target_win, new_bufnr)
  end

  local term_cmd_arg = utils.parse_command(cmd_string)

  local sess_id = next_session_id
  next_session_id = next_session_id + 1
  local explicit_name = tabs.sanitize_name(session_opts.name)
  local sess_name = explicit_name or tabs.default_session_name(session_opts.cmd_args)
  local is_custom_name = explicit_name ~= nil

  ---@type NativeSession
  local sess = {
    id = sess_id,
    buf = new_bufnr,
    jobid = nil,
    auto_close = effective_config.auto_close and true or false,
    started_at = nil,
    name = sess_name,
    custom_name = is_custom_name,
    cmd_args = session_opts.cmd_args,
    created_at = os.time(),
    closing = false,
  }

  if vim.api.nvim_buf_is_valid(new_bufnr) then
    vim.b[new_bufnr].claudecode_session_id = sess.id
    vim.b[new_bufnr].claudecode_session_name = sess.name
    vim.b[new_bufnr].claudecode_session_custom_name = sess.custom_name
  end

  local termopen_opts = {
    env = env_table,
    cwd = effective_config.cwd,
    on_exit = function(_job_id, _, _)
      vim.schedule(function()
        handle_session_exited(sess, effective_config)
      end)
    end,
  }

  local started, termopen_result = false, "Its buffer was deleted before termopen ran."
  if vim.api.nvim_buf_is_valid(new_bufnr) then
    vim.api.nvim_buf_call(new_bufnr, function()
      started, termopen_result = pcall(vim.fn.termopen, term_cmd_arg, termopen_opts)
    end)
  end

  local failure = nil
  if not started then
    failure = " " .. tostring(termopen_result)
  elseif termopen_result <= 0 then
    failure = ""
  elseif not vim.api.nvim_buf_is_valid(new_bufnr) then
    failure = " Its buffer was deleted after termopen started."
  end

  if failure then
    vim.notify("Failed to open native terminal." .. failure, vim.log.levels.ERROR)
    if reusing_win and prev_active_sess and vim.api.nvim_buf_is_valid(prev_active_sess.buf) then
      if vim.api.nvim_win_is_valid(target_win) then
        tabs.set_win_buf(target_win, prev_active_sess.buf, { ignore_bufenter = true })
      end
    else
      if vim.api.nvim_win_is_valid(target_win) and not is_last_window(target_win) then
        pcall(vim.api.nvim_win_close, target_win, true)
      end
      if vim.api.nvim_win_is_valid(original_win) then
        vim.api.nvim_set_current_win(original_win)
      end
      if #sessions == 0 then
        winid = nil
      end
    end
    if vim.api.nvim_buf_is_valid(new_bufnr) then
      vim.b[new_bufnr][OWNED_MARK] = nil
      pcall(vim.api.nvim_buf_delete, new_bufnr, { force = true })
    end
    refresh_winbar(effective_config)
    return nil
  end

  sess.jobid = termopen_result
  sess.started_at = vim.loop.hrtime()

  if vim.api.nvim_win_is_valid(target_win) and vim.api.nvim_win_get_buf(target_win) ~= new_bufnr then
    utils.win_set_buf_in_split(target_win, new_bufnr)
  end

  table.insert(sessions, sess)
  active_idx = #sessions
  winid = vim.api.nvim_win_is_valid(target_win) and target_win or nil
  find_pane_window()

  vim.bo[new_bufnr].bufhidden = "hide"
  if not listed then
    vim.bo[new_bufnr].buflisted = false
  end
  utils.map_terminal_suspend(new_bufnr)
  if tabs_cfg.enabled ~= false and tabs_cfg.keymaps == true then
    tabs.setup_buffer_keymaps(new_bufnr, effective_config)
  end
  vim.bo[new_bufnr].filetype = "claudecode"
  attach_session_autocmds(sess, effective_config, false)

  refresh_winbar(effective_config)

  if focus and winid and vim.api.nvim_win_is_valid(winid) then
    vim.api.nvim_set_current_win(winid)
    if effective_config.auto_insert ~= false then
      vim.cmd("startinsert")
    end
  elseif vim.api.nvim_win_is_valid(original_win) then
    vim.api.nvim_set_current_win(original_win)
  end

  if config.show_native_term_exit_tip and not tip_shown then
    vim.notify("Native terminal opened. Press Ctrl-\\ Ctrl-N to return to Normal mode.", vim.log.levels.INFO)
    tip_shown = true
  end

  return sess
end

local function spawn_session(cmd_string, env_table, effective_config, focus, session_opts, force_new)
  focus = utils.normalize_focus(focus)
  if starting then
    return nil
  end
  stop_snacks_terminal()

  -- stop_snacks_terminal waits on job exit, which can run scheduled callbacks (e.g. an open/toggle).
  -- When not explicitly creating a new tab, reuse the session that appeared during the wait.
  if not force_new and #sessions > 0 then
    local pane = find_pane_window()
    if not pane then
      show_hidden_terminal(effective_config, focus)
    elseif focus then
      vim.api.nvim_set_current_win(pane)
      if effective_config.auto_insert ~= false then
        vim.cmd("startinsert")
      end
    end
    return active_session()
  end

  starting = true
  local ok, result = pcall(start_terminal, cmd_string, env_table, effective_config, focus, session_opts)
  starting = false

  local close_requested = close_after_start
  close_after_start = false
  if close_requested then
    local closed, close_error = pcall(close_session_internal, nil)
    if ok and not closed then
      error(close_error, 0)
    end
  end
  if not ok then
    error(result, 0)
  end
  return result
end

function close_session_internal(index)
  for i = #sessions, 1, -1 do
    if not (sessions[i].buf and vim.api.nvim_buf_is_valid(sessions[i].buf)) then
      remove_session_at(i, { close_window_if_last = false, delete_buf = false })
    end
  end
  if #sessions == 0 and not adopt_existing_terminals() then
    stop_snacks_terminal()
    return false
  end

  local idx = index or active_idx
  if not idx or idx < 1 or idx > #sessions then
    return false
  end

  local sess = sessions[idx]
  local closing_bufnr = sess.buf
  local closing_jobid = sess.jobid or (vim.api.nvim_buf_is_valid(closing_bufnr) and vim.bo[closing_bufnr].channel or 0)
  local closing_young = owned.is_young(sess.started_at)
  sess.closing = true

  -- Remove from session list & swap pane to adjacent session BEFORE waiting on jobstop.
  remove_session_at(idx, { close_window_if_last = true, delete_buf = false, effective_config = config })

  if closing_bufnr and vim.api.nvim_buf_is_valid(closing_bufnr) then
    vim.b[closing_bufnr][OWNED_MARK] = nil
    local exited = false
    vim.api.nvim_create_autocmd("TermClose", {
      buffer = closing_bufnr,
      once = true,
      callback = function()
        exited = true
      end,
    })
    if closing_young and closing_jobid and closing_jobid > 0 then
      owned.wait_for_exec(closing_jobid)
    end
    if closing_jobid and closing_jobid > 0 and vim.fn.jobstop(closing_jobid) == 1 then
      vim.wait(1000, function()
        return exited or not vim.api.nvim_buf_is_valid(closing_bufnr)
      end, 10)
    end
    if vim.api.nvim_buf_is_valid(closing_bufnr) then
      vim.api.nvim_buf_delete(closing_bufnr, { force = true })
    end
  end

  refresh_winbar(config)
  return true
end

local function focus_terminal(effective_config)
  local pane = find_pane_window()
  if pane and vim.api.nvim_win_is_valid(pane) then
    vim.api.nvim_set_current_win(pane)
    local cfg = effective_config or config
    if cfg.auto_insert ~= false then
      vim.cmd("startinsert")
    end
  end
end

local function hide_terminal()
  local pane = find_pane_window()
  local act = active_session()
  if not (pane and act and vim.api.nvim_buf_is_valid(act.buf) and vim.api.nvim_win_is_valid(pane)) then
    return
  end
  if is_last_window(pane) then
    logger.debug("terminal", "Terminal window is the last window, not hiding it")
    return
  end

  -- Guarantee every session buffer stays alive when its window closes.
  for _, sess in ipairs(sessions) do
    if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) and vim.bo[sess.buf].bufhidden ~= "hide" then
      local hiding_winid = pane
      vim.bo[sess.buf].bufhidden = "hide"
      if
        winid ~= hiding_winid
        or not vim.api.nvim_win_is_valid(hiding_winid)
        or not is_session_buf(vim.api.nvim_win_get_buf(hiding_winid))
        or is_last_window(hiding_winid)
      then
        return
      end
    end
  end

  vim.api.nvim_win_close(pane, false)
  winid = nil
  logger.debug("terminal", "Terminal window hidden, sessions preserved")
end

function show_hidden_terminal(effective_config, focus)
  local act = active_session()
  if not (act and act.buf and vim.api.nvim_buf_is_valid(act.buf)) then
    return false
  end

  if is_pane_visible() then
    local pane = find_pane_window()
    if pane and vim.api.nvim_win_get_buf(pane) ~= act.buf then
      tabs.set_win_buf(pane, act.buf, { ignore_bufenter = true })
    end
    refresh_winbar(effective_config)
    if focus then
      focus_terminal(effective_config)
    end
    return true
  end

  local original_win = vim.api.nvim_get_current_win()
  local terminal_buf = act.buf
  local new_winid = create_split_window(effective_config)

  if not utils.win_set_buf_in_split(new_winid, terminal_buf) then
    if not focus and vim.api.nvim_win_is_valid(original_win) then
      vim.api.nvim_set_current_win(original_win)
    end
    return false
  end

  winid = new_winid
  refresh_winbar(effective_config)

  if focus then
    vim.api.nvim_set_current_win(winid)
    if effective_config.auto_insert ~= false then
      vim.cmd("startinsert")
    end
  elseif vim.api.nvim_win_is_valid(original_win) then
    vim.api.nvim_set_current_win(original_win)
  end

  logger.debug("terminal", "Showed hidden terminal in new window")
  return true
end

local function focus_adopted(effective_config, focus)
  if is_pane_visible() then
    refresh_winbar(effective_config)
    if focus then
      focus_terminal(effective_config)
    end
  else
    show_hidden_terminal(effective_config, focus)
  end
end

---Setup the native terminal provider.
---@param term_config ClaudeCodeTerminalConfig
function M.setup(term_config)
  config = term_config
end

---@param cmd_string string
---@param env_table table
---@param effective_config table
---@param focus boolean|nil
function M.open(cmd_string, env_table, effective_config, focus)
  focus = utils.normalize_focus(focus)
  prune_ended_sessions()

  if #sessions > 0 then
    if not is_pane_visible() then
      show_hidden_terminal(effective_config, focus)
    else
      local act = active_session()
      local pane = find_pane_window()
      if pane and act and vim.api.nvim_win_get_buf(pane) ~= act.buf then
        tabs.set_win_buf(pane, act.buf, { ignore_bufenter = true })
      end
      refresh_winbar(effective_config)
      if focus then
        focus_terminal(effective_config)
      end
    end
    return
  end

  if adopt_existing_terminals() then
    focus_adopted(effective_config, focus)
  else
    spawn_session(cmd_string, env_table, effective_config, focus, nil)
  end
end

---Open a brand-new Claude session tab inside the shared native Claude pane.
---@param cmd_string string
---@param env_table table
---@param effective_config table
---@param opts table|nil
---@return ClaudeCodeSessionInfo|nil
function M.new_session(cmd_string, env_table, effective_config, opts)
  opts = opts or {}
  local focus = utils.normalize_focus(opts.focus)
  prune_ended_sessions()
  if #sessions == 0 then
    adopt_existing_terminals()
  end

  local sess = spawn_session(cmd_string, env_table, effective_config, focus, opts, true)
  if not sess then
    return nil
  end
  return session_to_info(sess, active_idx)
end

function M.close()
  if starting then
    close_after_start = true
    return
  end
  close_session_internal(nil)
end

---@param index integer|nil 1-based session index (nil closes active session)
---@return boolean
function M.close_session(index)
  if starting then
    close_after_start = true
    return true
  end
  return close_session_internal(index)
end

---@param id integer Stable session ID
---@return boolean
function M.close_session_by_id(id)
  prune_ended_sessions()
  local idx = find_session_index_by_id(id)
  if not idx then
    return false
  end
  return M.close_session(idx)
end

function M.close_all()
  prune_ended_sessions()
  if #sessions == 0 then
    adopt_existing_terminals()
  end
  while #sessions > 0 do
    if not close_session_internal(#sessions) then
      break
    end
  end
end

---@param index integer 1-based tab index
---@param effective_config table|nil
---@param opts table|nil { focus?: boolean, preserve_mode?: boolean, enter_insert?: boolean }
---@return boolean
function M.switch_session(index, effective_config, opts)
  prune_ended_sessions()
  if #sessions == 0 then
    adopt_existing_terminals()
  end
  if type(index) ~= "number" or index < 1 or index > #sessions then
    return false
  end

  opts = opts or {}
  effective_config = effective_config or config

  -- Check visibility & mode BEFORE updating active_idx so find_pane_window sees the current pane.
  local pane = find_pane_window()
  local was_visible = pane ~= nil
  local was_in_pane = was_visible and (vim.api.nvim_get_current_win() == pane)
  local cur_mode = (vim.api.nvim_get_mode and vim.api.nvim_get_mode().mode) or "n"

  active_idx = index
  local target = sessions[active_idx]
  if not (target and target.buf and vim.api.nvim_buf_is_valid(target.buf)) then
    return false
  end

  if was_visible then
    tabs.set_win_buf(pane, target.buf, { ignore_bufenter = true })
    refresh_winbar(effective_config)
    if opts.focus ~= false then
      if not was_in_pane then
        vim.api.nvim_set_current_win(pane)
      end
      local want_insert = effective_config.auto_insert ~= false
        and (
          opts.enter_insert == true
          or (not was_in_pane and not opts.preserve_mode)
          or (opts.preserve_mode and was_in_pane and cur_mode == "t")
        )
      if want_insert then
        vim.cmd("startinsert")
      end
    end
  else
    show_hidden_terminal(effective_config, opts.focus ~= false)
  end

  return true
end

---@param id integer Stable session ID
---@param effective_config table|nil
---@param opts table|nil
---@return boolean
function M.switch_session_by_id(id, effective_config, opts)
  prune_ended_sessions()
  if #sessions == 0 then
    adopt_existing_terminals()
  end
  local idx = find_session_index_by_id(id)
  if not idx then
    return false
  end
  return M.switch_session(idx, effective_config, opts)
end

---@param effective_config table|nil
---@param opts table|nil
---@return boolean
function M.next_session(effective_config, opts)
  prune_ended_sessions()
  if #sessions == 0 then
    adopt_existing_terminals()
  end
  if #sessions == 0 then
    return false
  end
  local cur = active_idx or 1
  local next_idx = (cur % #sessions) + 1
  return M.switch_session(next_idx, effective_config, opts)
end

---@param effective_config table|nil
---@param opts table|nil
---@return boolean
function M.prev_session(effective_config, opts)
  prune_ended_sessions()
  if #sessions == 0 then
    adopt_existing_terminals()
  end
  if #sessions == 0 then
    return false
  end
  local cur = active_idx or 1
  local prev_idx = ((cur - 2) % #sessions) + 1
  return M.switch_session(prev_idx, effective_config, opts)
end

---@param index integer|nil 1-based index (nil renames active session)
---@param new_name string|nil Empty or nil resets to default name
---@return boolean
function M.rename_session(index, new_name)
  prune_ended_sessions()
  local idx = index or active_idx
  if not idx or not sessions[idx] then
    return false
  end
  local sess = sessions[idx]
  local cleaned = tabs.sanitize_name(new_name)
  if cleaned then
    sess.name = cleaned
    sess.custom_name = true
  else
    sess.name = tabs.default_session_name(sess.cmd_args)
    sess.custom_name = false
  end
  if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) then
    vim.b[sess.buf].claudecode_session_name = sess.name
    vim.b[sess.buf].claudecode_session_custom_name = sess.custom_name
  end
  refresh_winbar(config)
  return true
end

---@return ClaudeCodeSessionInfo[]
function M.list_sessions()
  prune_ended_sessions()
  if not adoption_checked and #sessions == 0 then
    adoption_checked = true
    adopt_existing_terminals()
  end
  local result = {}
  for i, sess in ipairs(sessions) do
    table.insert(result, session_to_info(sess, i))
  end
  return result
end

---@return ClaudeCodeSessionInfo|nil
function M.get_active_session()
  prune_ended_sessions()
  if not adoption_checked and #sessions == 0 then
    adoption_checked = true
    adopt_existing_terminals()
  end
  local act = active_session()
  if not act then
    return nil
  end
  return session_to_info(act, active_idx)
end

---@return number[]
function M.get_all_bufnrs()
  prune_ended_sessions()
  if not adoption_checked and #sessions == 0 then
    adoption_checked = true
    adopt_existing_terminals()
  end
  local bufs = {}
  for _, sess in ipairs(sessions) do
    if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) and not job_ended(sess.buf) then
      table.insert(bufs, sess.buf)
    end
  end
  return bufs
end

---Simple toggle: always show/hide terminal pane regardless of focus.
---@param cmd_string string
---@param env_table table
---@param effective_config ClaudeCodeTerminalConfig
function M.simple_toggle(cmd_string, env_table, effective_config)
  prune_ended_sessions()
  if #sessions > 0 then
    if is_pane_visible() then
      hide_terminal()
    else
      if show_hidden_terminal(effective_config, true) then
        logger.debug("terminal", "Showing hidden terminal")
      end
    end
    return
  end

  if adopt_existing_terminals() then
    focus_adopted(effective_config, true)
  else
    spawn_session(cmd_string, env_table, effective_config, true, nil)
  end
end

---Smart focus toggle: switches to terminal if not focused, hides if currently focused.
---@param cmd_string string
---@param env_table table
---@param effective_config ClaudeCodeTerminalConfig
function M.focus_toggle(cmd_string, env_table, effective_config)
  prune_ended_sessions()
  if #sessions > 0 then
    local pane = find_pane_window()
    if pane then
      if pane == vim.api.nvim_get_current_win() then
        hide_terminal()
      else
        focus_terminal(effective_config)
      end
    else
      if show_hidden_terminal(effective_config, true) then
        logger.debug("terminal", "Showing hidden terminal")
      end
    end
    return
  end

  if adopt_existing_terminals() then
    local pane = find_pane_window()
    if not pane then
      show_hidden_terminal(effective_config, true)
    elseif pane == vim.api.nvim_get_current_win() then
      hide_terminal()
    else
      focus_terminal(effective_config)
    end
  else
    spawn_session(cmd_string, env_table, effective_config, true, nil)
  end
end

---@param cmd_string string
---@param env_table table
---@param effective_config ClaudeCodeTerminalConfig
function M.toggle(cmd_string, env_table, effective_config)
  M.simple_toggle(cmd_string, env_table, effective_config)
end

---@return number|nil
function M.get_active_bufnr()
  if not adoption_checked and #sessions == 0 then
    adoption_checked = true
    adopt_existing_terminals()
  end
  prune_ended_sessions()
  local act = active_session()
  if act and act.buf and vim.api.nvim_buf_is_valid(act.buf) and not job_ended(act.buf) then
    return act.buf
  end
  return nil
end

---@return boolean
function M.is_available()
  return true
end

---@return table
function M._get_sessions_for_test()
  return {
    sessions = sessions,
    active_idx = active_idx,
    winid = winid,
  }
end

---@type ClaudeCodeTerminalProvider
return M
