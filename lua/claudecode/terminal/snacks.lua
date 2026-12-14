---Snacks.nvim terminal provider for Claude Code with multi-session tab support.
---@module 'claudecode.terminal.snacks'

local M = {}

local snacks_available, Snacks = pcall(require, "snacks")
local owned = require("claudecode.terminal.owned")
local pane_provider = require("claudecode.terminal.pane")
local tabs = require("claudecode.terminal.tabs")
local utils = require("claudecode.utils")

---@class SnacksSession
---@field id integer
---@field buf integer
---@field name string
---@field custom_name boolean
---@field cmd_args string|nil
---@field auto_close boolean
---@field job_started_at integer|nil
---@field created_at integer
---@field closing boolean|nil

---@type table|nil Single shared Snacks.win / Snacks.terminal pane hosting the active session
local pane = nil
---@type SnacksSession[]
local sessions = {}
---@type integer|nil
local active_idx = nil
local next_session_id = 1
-- True while spawning a session (Snacks.terminal.open or termopen) so re-entrant autocmds do not double-spawn.
local starting = false
---@type table|nil
local stored_config = nil

local OWNED_MARK = owned.SNACKS_MARK
local AUTO_CLOSE_VAR = "claudecode_snacks_auto_close"
local WINDOW_VAR = "claudecode_snacks_window"
local BACKDROP_VAR = "claudecode_snacks_backdrop"

--- @return boolean
local function is_available()
  return snacks_available and Snacks and Snacks.terminal ~= nil
end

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

local function effective_cfg(config)
  return config or (pane and pane._cc and pane._cc.config) or stored_config or {}
end

local function session_to_info(sess, idx)
  local alive = sess.buf ~= nil and vim.api.nvim_buf_is_valid(sess.buf) and not owned.job_ended(sess.buf)
  return {
    index = idx,
    id = sess.id,
    bufnr = sess.buf,
    name = tabs.resolve_session_name(sess, effective_cfg()),
    active = idx == active_idx,
    alive = alive,
    created_at = sess.created_at,
    cmd_args = sess.cmd_args,
  }
end

local function apply_pane_winbar(config)
  local cfg = effective_cfg(config)
  local should_show = tabs.should_show_winbar(#sessions, cfg)
  local owned_before = pane and pane._cc and pane._cc.winbar_owned == true
  if not should_show and not owned_before then
    return
  end
  local expr = should_show and tabs.WINBAR_EXPR or ""
  if pane and pane._cc then
    pane._cc.winbar_owned = should_show
  end
  if pane and type(pane.opts) == "table" then
    pane.opts.wo = pane.opts.wo or {}
    pane.opts.wo.winbar = expr
  end
  if pane and pane.win and vim.api.nvim_win_is_valid(pane.win) then
    tabs.apply_winbar(pane.win, should_show and #sessions or 0, cfg)
  end
end

local function safe_delete_non_last_buf(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local had_cc = pane and pane._cc ~= nil
  local prev_ignore = had_cc and pane._cc.ignore_close or nil
  if had_cc then
    pane._cc.ignore_close = true
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  if had_cc then
    pane._cc.ignore_close = prev_ignore
  end
end

---A copy of a table without the values that a buffer variable cannot hold (functions), so that it can be stored.
---@param value any
---@return any copy nil for a function
local function plain(value)
  local kind = type(value)
  if kind == "function" or kind == "userdata" or kind == "thread" then
    return nil
  end
  if kind ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[key] = plain(item)
  end
  return copy
end

---Builds Snacks terminal options with focus control.
---@param config ClaudeCodeTerminalConfig Terminal configuration
---@param env_table table Environment variables to set for the terminal process
---@param focus boolean|nil Whether to focus the terminal when opened (defaults to true)
---@return snacks.terminal.Opts opts
local function build_opts(config, env_table, focus)
  focus = utils.normalize_focus(focus)
  local auto_insert = config.auto_insert ~= false
  local enter = nil
  if not focus then
    enter = false
  end
  local base_bo = { filetype = "claudecode" }
  if config.tabs and config.tabs.enabled ~= false and config.tabs.unlist_buffers == true then
    base_bo.buflisted = false
  end
  local base_win = {
    position = config.split_side,
    width = config.split_width_percentage,
    height = 0,
    relative = "editor",
    enter = enter,
    bo = base_bo,
    keys = {
      claude_new_line = {
        "<S-CR>",
        function()
          vim.api.nvim_feedkeys("\\", "t", true)
          vim.defer_fn(function()
            vim.api.nvim_feedkeys("\r", "t", true)
          end, 10)
        end,
        mode = "t",
        desc = "New line",
      },
    },
  }
  if tabs.should_show_winbar(math.max(1, #sessions), config) then
    base_win.wo = { winbar = tabs.WINBAR_EXPR }
  end
  return {
    env = env_table,
    cwd = config.cwd,
    start_insert = focus and auto_insert,
    auto_insert = auto_insert,
    auto_close = false,
    win = vim.tbl_deep_extend("force", base_win --[[@as snacks.win.Config]], config.snacks_win_opts or {}),
  } --[[@as snacks.terminal.Opts]]
end

local function win_get_config(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
  if ok then
    return cfg
  end
  return nil
end

local function win_is_floating(win)
  local cfg = win_get_config(win)
  return cfg ~= nil and cfg.relative ~= nil and cfg.relative ~= ""
end

local function win_is_config_hidden(win)
  local cfg = win_get_config(win)
  return cfg ~= nil and cfg.hide == true
end

local function supports_config_hide()
  return vim.fn ~= nil and vim.fn.has ~= nil and vim.fn.has("nvim-0.10") == 1
end

local function resolve_split_size(val, total, default_frac)
  if type(val) == "number" and val > 0 then
    if val < 1 then
      return math.max(1, math.floor(total * val))
    end
    return math.floor(val)
  end
  return math.max(1, math.floor(total * default_frac))
end

local function start_insert_if_terminal(term)
  if
    term
    and term.buf
    and vim.api.nvim_buf_is_valid(term.buf)
    and vim.api.nvim_buf_get_option(term.buf, "buftype") == "terminal"
    and term.win
    and vim.api.nvim_win_is_valid(term.win)
  then
    vim.api.nvim_win_call(term.win, function()
      vim.cmd("startinsert")
    end)
  end
end

local function maybe_start_insert(term, config)
  if not config or config.auto_insert ~= false then
    start_insert_if_terminal(term)
  end
end

---Visible == a live window that is not config-hidden and shows our active buffer or any tracked session buffer.
local function is_pane_visible(term)
  local win = term and term.win
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return false
  end
  if win_is_config_hidden(win) then
    return false
  end
  local shown = vim.api.nvim_win_get_buf(win)
  return shown == term.buf or is_session_buf(shown)
end

local function set_backdrop_hidden(term, hidden)
  if term.backdrop and term.backdrop.win and vim.api.nvim_win_is_valid(term.backdrop.win) then
    pcall(vim.api.nvim_win_set_config, term.backdrop.win, { hide = hidden })
  end
end

local function remember_backdrop(term)
  if not (term and term.buf and vim.api.nvim_buf_is_valid(term.buf)) then
    return
  end
  local backdrop = term.backdrop
  local val = backdrop and backdrop.win or nil
  vim.b[term.buf][BACKDROP_VAR] = val
  for _, sess in ipairs(sessions) do
    if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) then
      vim.b[sess.buf][BACKDROP_VAR] = val
    end
  end
end

local function register_window_events(term)
  if term._cc.events_registered or type(term._on) ~= "function" or type(term.fixbuf) ~= "function" then
    return
  end
  term._cc.events_registered = true
  term.augroup = vim.api.nvim_create_augroup("snacks_win_" .. term.id, { clear = true })
  for _, event in ipairs(term.events or {}) do
    if not event.win then
      term:_on(event.event, event)
    end
  end
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = term.augroup,
    nested = true,
    callback = function()
      return term:fixbuf()
    end,
  })
end

local function reapply_snacks_window_state(term, win)
  if not (term.opts and vim.api.nvim_win_is_valid(win)) then
    return
  end
  if snacks_available and Snacks and Snacks.util and Snacks.util.wo and term.opts.wo then
    pcall(Snacks.util.wo, win, term.opts.wo)
  end
  for k, v in pairs(term.opts.w or {}) do
    pcall(function()
      vim.w[win][k] = v
    end)
  end
  pcall(function()
    vim.w[win].snacks_win = { id = term.id, position = term.opts.position }
  end)
end

local function cc_hide(term)
  if not is_pane_visible(term) then
    return
  end
  local logger = require("claudecode.logger")
  local win = term.win
  if win_is_floating(win) then
    if supports_config_hide() then
      logger.debug("terminal", "Snacks hide: config-hiding float (hide=true)")
      if term._cc then
        term._cc.kind = "float"
      end
      vim.api.nvim_win_set_config(win, { hide = true })
      set_backdrop_hidden(term, true)
      if vim.api.nvim_get_current_win() == win then
        pcall(vim.cmd, "wincmd p")
      end
    elseif term._cc and term._cc.orig_hide then
      logger.debug("terminal", "Snacks hide: pre-0.10 float via Snacks (drift unavoidable)")
      term._cc.kind = "float"
      term._cc.orig_hide(term)
    end
  else
    logger.debug("terminal", "Snacks hide: closing split window")
    if term._cc then
      term._cc.kind = "split"
    end
    for _, sess in ipairs(sessions) do
      if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) and vim.bo and vim.bo[sess.buf] then
        local ok_bh, bh = pcall(function()
          return vim.bo[sess.buf].bufhidden
        end)
        if ok_bh and bh ~= "hide" then
          pcall(function()
            vim.bo[sess.buf].bufhidden = "hide"
          end)
        end
      end
    end
    if pcall(vim.api.nvim_win_close, win, false) then
      term.win = nil
    end
  end
end

local function cc_show(term, focus, config)
  if not (term and term.buf and vim.api.nvim_buf_is_valid(term.buf)) then
    return false
  end
  local logger = require("claudecode.logger")
  local win = term.win

  -- Config-hidden float -> un-hide it and sync its buffer if active tab changed while hidden.
  if win and vim.api.nvim_win_is_valid(win) and win_is_config_hidden(win) then
    logger.debug("terminal", "Snacks show: un-hiding config-hidden float")
    vim.api.nvim_win_set_config(win, { hide = false })
    set_backdrop_hidden(term, false)
    if vim.api.nvim_win_get_buf(win) ~= term.buf then
      tabs.set_win_buf(win, term.buf, { ignore_bufenter = true })
    end
    apply_pane_winbar(config)
    if focus then
      vim.api.nvim_set_current_win(win)
      maybe_start_insert(term, config)
    end
    return true
  end

  -- Already visible -> sync buffer if needed, apply winbar, optionally focus.
  if is_pane_visible(term) then
    if vim.api.nvim_win_get_buf(term.win) ~= term.buf then
      tabs.set_win_buf(term.win, term.buf, { ignore_bufenter = true })
    end
    apply_pane_winbar(config)
    if focus then
      vim.api.nvim_set_current_win(term.win)
      maybe_start_insert(term, config)
    end
    return true
  end

  local win_opts = (config and config.snacks_win_opts) or {}
  local position = win_opts.position or (term.opts and term.opts.position) or (config and config.split_side) or "right"
  local is_native_split = position == "left" or position == "right" or position == "top" or position == "bottom"
  if (not is_native_split or (term._cc and term._cc.kind == "float")) and term._cc and term._cc.orig_show then
    logger.debug("terminal", "Snacks show: re-creating via Snacks (position=" .. tostring(position) .. ")")
    term._cc.kind = nil
    if focus or win_opts.enter ~= nil then
      term._cc.orig_show(term)
    else
      local snacks_opts = term.opts or {}
      local entered = snacks_opts.enter
      snacks_opts.enter = false
      local ok, err = pcall(term._cc.orig_show, term)
      snacks_opts.enter = entered
      if not ok then
        error(err, 0)
      end
    end
    if term.win and vim.api.nvim_win_is_valid(term.win) and vim.api.nvim_win_get_buf(term.win) ~= term.buf then
      tabs.set_win_buf(term.win, term.buf, { ignore_bufenter = true })
    end
    remember_backdrop(term)
    apply_pane_winbar(config)
    if focus and term.win and vim.api.nvim_win_is_valid(term.win) then
      vim.api.nvim_set_current_win(term.win)
      maybe_start_insert(term, config)
    end
    return true
  end

  local original_win = vim.api.nvim_get_current_win()
  local term_buf = term.buf
  local horizontal = position == "top" or position == "bottom"
  local lead = (position == "top" or position == "left") and "topleft " or "botright "
  local new_win
  if horizontal then
    local height = resolve_split_size(win_opts.height, vim.o.lines, 0.30)
    logger.debug("terminal", "Snacks show: re-creating " .. position .. " split (native, h=" .. height .. ")")
    vim.cmd(lead .. height .. "split")
    new_win = vim.api.nvim_get_current_win()
  else
    local width = resolve_split_size(win_opts.width, vim.o.columns, (config and config.split_width_percentage) or 0.30)
    logger.debug("terminal", "Snacks show: re-creating " .. position .. " split (native, w=" .. width .. ")")
    vim.cmd(lead .. width .. "vsplit")
    new_win = vim.api.nvim_get_current_win()
  end

  term.win = new_win
  local placed
  if focus then
    placed = utils.win_set_buf_in_split(new_win, term_buf)
  else
    placed = utils.win_set_buf_in_split(new_win, term_buf, { ignore_bufenter = true })
  end
  if not placed then
    term.win = nil
    if not focus and vim.api.nvim_win_is_valid(original_win) then
      vim.api.nvim_set_current_win(original_win)
    end
    return false
  end
  if not horizontal then
    vim.api.nvim_win_set_height(new_win, vim.o.lines)
  end
  term.closed = false
  reapply_snacks_window_state(term, new_win)
  apply_pane_winbar(config)
  if term.adopted then
    register_window_events(term)
  end
  if focus then
    maybe_start_insert(term, config)
  elseif vim.api.nvim_win_is_valid(original_win) then
    vim.api.nvim_set_current_win(original_win)
  end
  return true
end

local function patch_instance(term, config)
  term._cc = {
    orig_hide = term.hide,
    orig_show = term.show,
    orig_toggle = term.toggle,
    orig_close = term.close,
    config = config,
    ignore_close = false,
  }
  function term:hide()
    cc_hide(self)
    return self
  end
  function term:show()
    cc_show(self, true, self._cc and self._cc.config)
    return self
  end
  function term:toggle()
    if is_pane_visible(self) then
      cc_hide(self)
    else
      cc_show(self, true, self._cc and self._cc.config)
    end
    return self
  end
  function term:close(close_opts)
    if self._cc and self._cc.ignore_close then
      return self
    end
    if self._cc and type(self._cc.orig_close) == "function" then
      return self._cc.orig_close(self, close_opts)
    end
    return self
  end
end

---Remove session at `idx`, swapping an adjacent session into `pane` if others remain,
---or closing `pane` if it was the last session.
---@param idx integer
---@param opts? { close_pane_if_last?: boolean, delete_buf?: boolean, config?: table }
local function remove_session_at(idx, opts)
  opts = opts or {}
  local sess = sessions[idx]
  if not sess then
    return
  end

  local was_active = (idx == active_idx)
  local pane_visible = pane ~= nil and is_pane_visible(pane)
  local win_showing_this = pane_visible and vim.api.nvim_win_get_buf(pane.win) == sess.buf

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
    if pane and next_sess and vim.api.nvim_buf_is_valid(next_sess.buf) then
      -- Update pane.buf BEFORE swapping so Snacks' fixbuf() accepts the buffer switch.
      pane.buf = next_sess.buf
      pane.scratch_buf = next_sess.buf
      if win_showing_this then
        tabs.set_win_buf(pane.win, next_sess.buf, { ignore_bufenter = true })
      end
    end
    if opts.delete_buf then
      safe_delete_non_last_buf(sess.buf)
    end
    apply_pane_winbar(opts.config)
  else
    local closing_pane = pane
    pane = nil
    if opts.close_pane_if_last and closing_pane then
      if closing_pane._cc then
        closing_pane._cc.ignore_close = false
      end
      if closing_pane.buf == sess.buf and opts.delete_buf then
        pcall(function()
          closing_pane:close({ buf = true })
        end)
      else
        pcall(function()
          closing_pane:close()
        end)
      end
    end
    if opts.delete_buf and sess.buf and vim.api.nvim_buf_is_valid(sess.buf) then
      pcall(vim.api.nvim_buf_delete, sess.buf, { force = true })
    end
  end
end

local function handle_session_exited(sess, config)
  local idx = find_session_index_by_buf(sess.buf)
  if not idx or sessions[idx] ~= sess then
    return
  end
  if sess.auto_close then
    remove_session_at(idx, {
      close_pane_if_last = true,
      delete_buf = true,
      config = config,
    })
  else
    apply_pane_winbar(config)
  end
end

local function attach_session_autocmds(sess, config, add_winenter_insert, snacks_term)
  if not (sess.buf and vim.api.nvim_buf_is_valid(sess.buf)) then
    return
  end

  local function on_term_close()
    local logger = require("claudecode.logger")
    local stopped_elsewhere = vim.api.nvim_buf_is_valid(sess.buf) and not vim.b[sess.buf][OWNED_MARK]
    local status = vim.v and vim.v.event and vim.v.event.status or 0
    if status ~= 0 and not sess.closing and not stopped_elsewhere then
      logger.error("terminal", "Claude exited with code " .. tostring(status) .. ".\nCheck for any errors.")
    end
    local idx = find_session_index_by_buf(sess.buf)
    if sess.auto_close and idx and sessions[idx] == sess and #sessions == 1 then
      -- Forget synchronously so a close/open before vim.schedule runs sees no active terminal,
      -- while deferring the buffer wipe so remaining TermClose handlers on this buffer still run.
      local closing_pane = pane
      local closing_buf = sess.buf
      table.remove(sessions, idx)
      active_idx = nil
      pane = nil
      vim.schedule(function()
        if closing_pane then
          if closing_pane._cc then
            closing_pane._cc.ignore_close = false
          end
          pcall(function()
            closing_pane:close({ buf = true })
          end)
        end
        if closing_buf and vim.api.nvim_buf_is_valid(closing_buf) then
          pcall(vim.api.nvim_buf_delete, closing_buf, { force = true })
        end
        if vim.cmd and vim.cmd.checktime then
          pcall(vim.cmd.checktime)
        end
      end)
      return
    end
    vim.schedule(function()
      handle_session_exited(sess, config)
      if vim.cmd and vim.cmd.checktime then
        pcall(vim.cmd.checktime)
      end
    end)
  end

  local function on_buf_wipeout()
    local logger = require("claudecode.logger")
    logger.debug("terminal", "Terminal buffer wiped:", sess.buf)
    local idx = find_session_index_by_buf(sess.buf)
    if idx and sessions[idx] == sess then
      remove_session_at(idx, {
        close_pane_if_last = false,
        delete_buf = false,
        config = config,
      })
    end
  end

  if snacks_term and type(snacks_term.on) == "function" then
    if sess.auto_close then
      snacks_term:on("TermClose", on_term_close, { buf = true })
    end
    snacks_term:on("BufWipeout", on_buf_wipeout, { buf = true })
    return
  end

  if not (vim.api.nvim_create_augroup and vim.api.nvim_create_autocmd) then
    return
  end
  local group = vim.api.nvim_create_augroup("ClaudeCodeSnacksSession", { clear = false })
  if vim.api.nvim_clear_autocmds then
    vim.api.nvim_clear_autocmds({ group = group, buffer = sess.buf })
  end

  if sess.auto_close then
    vim.api.nvim_create_autocmd("TermClose", {
      group = group,
      buffer = sess.buf,
      once = true,
      callback = on_term_close,
    })
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = sess.buf,
    once = true,
    callback = on_buf_wipeout,
  })

  if add_winenter_insert and config and config.auto_insert ~= false then
    vim.api.nvim_create_autocmd("WinEnter", {
      group = group,
      buffer = sess.buf,
      callback = function()
        if pane and pane.win and vim.api.nvim_get_current_win() == pane.win and pane.buf == sess.buf then
          maybe_start_insert(pane, config)
        end
      end,
    })
  end
end

local function prune_ended_sessions()
  for i = #sessions, 1, -1 do
    local sess = sessions[i]
    if not (sess.buf and vim.api.nvim_buf_is_valid(sess.buf)) then
      remove_session_at(i, { close_pane_if_last = false, delete_buf = false })
    elseif sess.auto_close and owned.job_ended(sess.buf) then
      -- Forget without wiping synchronously (TermClose autocmds may still be running).
      remove_session_at(i, { close_pane_if_last = false, delete_buf = false })
    end
  end
end

local function adopted_config(buf, config)
  local merged = {}
  for key, value in pairs(config or {}) do
    merged[key] = value
  end
  local started_with = vim.b[buf] and vim.b[buf][AUTO_CLOSE_VAR]
  if started_with ~= nil then
    merged.auto_close = started_with
  end
  return merged
end

local function find_backdrop(win, buf)
  local backdrop = vim.b[buf] and vim.b[buf][BACKDROP_VAR]
  if not (win and backdrop and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_is_valid(backdrop)) then
    return nil
  end
  local zindex = vim.api.nvim_win_get_config(win).zindex
  if
    not zindex
    or vim.api.nvim_win_get_config(backdrop).zindex ~= zindex - 1
    or vim.bo[vim.api.nvim_win_get_buf(backdrop)].filetype ~= "snacks_win_backdrop"
  then
    return nil
  end
  return {
    win = backdrop,
    close = function(self)
      local closing = self.win
      self.win = nil
      if closing and vim.api.nvim_win_is_valid(closing) then
        local closing_buf = vim.api.nvim_win_get_buf(closing)
        pcall(vim.api.nvim_win_close, closing, true)
        pcall(vim.api.nvim_buf_delete, closing_buf, { force = true })
      end
    end,
  }
end

local function find_window(buf)
  if not (vim.api.nvim_get_current_tabpage and vim.fn and vim.fn.win_findbuf) then
    return nil
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local best, best_rank
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local here = vim.api.nvim_win_get_tabpage(win) == tab
    local marked = vim.w[win].snacks_win ~= nil
    local rank = (marked and here and 1) or (marked and 2) or (here and 3) or nil
    if rank and (not best_rank or rank < best_rank) then
      best, best_rank = win, rank
    end
  end
  return best
end

local function wrapper_options(buf, config)
  local built = build_opts(config or {}, {}, true).win
  local stored = vim.b[buf] and vim.b[buf][WINDOW_VAR]
  local win_opts
  if type(stored) == "table" then
    win_opts = plain(stored)
  else
    win_opts = plain(built)
    win_opts.wo = win_opts.wo or {}
    if tabs.should_show_winbar(math.max(1, #sessions), config) then
      win_opts.wo.winbar = tabs.WINBAR_EXPR
    else
      win_opts.wo.winbar = win_opts.position == "float" and "" or "1: %{get(b:, 'term_title', '')}"
    end
  end
  win_opts.keys = built.keys
  if win_opts.win ~= nil and not (type(win_opts.win) == "number" and vim.api.nvim_win_is_valid(win_opts.win)) then
    win_opts.win = nil
  end
  win_opts.buf, win_opts.show = buf, false
  win_opts.style = "terminal"
  return win_opts
end

local function wrap_terminal(buf, config)
  local instance = Snacks.win(wrapper_options(buf, config))
  instance.opts.bo = {}
  instance.buf, instance.scratch_buf = buf, buf
  patch_instance(instance, adopted_config(buf, config))
  instance.adopted = true
  instance._cc.configless = config == nil
  instance.win = find_window(buf)
  instance.backdrop = find_backdrop(instance.win, buf)
  if config and type(instance.map) == "function" then
    instance:map()
  end
  return instance
end

local function upgrade_wrapper(instance, config)
  local fresh = Snacks.win(wrapper_options(instance.buf, config))
  fresh.opts.bo = {}
  instance.opts, instance.keys = fresh.opts, fresh.keys
  instance._cc.configless = false
  if type(instance.map) == "function" then
    instance:map()
  end
end

local function adopt_existing_terminals(config)
  if config and pane and pane.adopted and pane.buf and vim.api.nvim_buf_is_valid(pane.buf) then
    local merged_adopted = adopted_config(pane.buf, config)
    pane._cc.config = merged_adopted
    for _, sess in ipairs(sessions) do
      if sess.buf == pane.buf then
        sess.auto_close = merged_adopted.auto_close and true or false
      end
    end
    if pane._cc.configless then
      upgrade_wrapper(pane, config)
    end
  end
  prune_ended_sessions()
  if #sessions > 0 and pane then
    return
  end
  if not is_available() then
    return
  end
  local bufs = owned.find_all(OWNED_MARK)
  if #bufs == 0 then
    return
  end

  local max_id = next_session_id - 1
  local chosen_idx = 1
  local chosen_win = nil

  for i, buf in ipairs(bufs) do
    local stored_id = vim.b[buf] and vim.b[buf].claudecode_session_id
    local id = type(stored_id) == "number" and stored_id or (max_id + 1)
    if id > max_id then
      max_id = id
    end
    local stored_name = vim.b[buf] and vim.b[buf].claudecode_session_name
    local custom_name = vim.b[buf] and vim.b[buf].claudecode_session_custom_name == true
    local name = tabs.sanitize_name(stored_name) or "Claude"
    local started_auto_close = vim.b[buf] and vim.b[buf][AUTO_CLOSE_VAR]
    local ac
    if started_auto_close ~= nil then
      ac = started_auto_close and true or false
    else
      ac = config and config.auto_close and true or false
    end

    ---@type SnacksSession
    local sess = {
      id = id,
      buf = buf,
      name = name,
      custom_name = custom_name,
      cmd_args = nil,
      auto_close = ac,
      job_started_at = nil,
      created_at = os.time(),
      closing = false,
    }
    table.insert(sessions, sess)
    attach_session_autocmds(sess, config or stored_config or {}, false)
    tabs.setup_buffer_keymaps(buf, config or stored_config)

    if not chosen_win then
      local w = find_window(buf)
      if w then
        chosen_win = w
        chosen_idx = i
      end
    end
  end

  next_session_id = max_id + 1
  active_idx = chosen_idx
  local act = sessions[active_idx]
  pane = wrap_terminal(act.buf, config)
  if pane.win then
    apply_pane_winbar(config)
  end
  require("claudecode.logger").debug("terminal", "Recovered", #sessions, "existing Snacks Claude terminal(s)")
end

---Stops a Claude that the native provider, or a pane provider (`rex`, `ghostty`), started before a reload. The provider
---choice changed since, so nothing controls that Claude, and it would run beside the one that this provider starts.
---@return boolean waited Whether it stopped a native Claude or waited on a saved pane, closed or not. Both waits run
---scheduled callbacks, and an open() among them can have started a snacks Claude.
local function stop_native_terminal()
  local waited_on_pane = pane_provider.stop_saved("snacks")
  if not owned.stop_other(owned.NATIVE_MARK, "native") then
    return waited_on_pane
  end
  vim.notify(
    "Stopped the Claude that the native provider started, because the snacks provider is in use.",
    vim.log.levels.WARN
  )
  return true
end

local function start_first_session(cmd_string, env_table, config, focus, session_opts)
  session_opts = session_opts or {}
  if starting then
    return nil
  end

  if stop_native_terminal() and pane and #sessions > 0 then
    cc_show(pane, focus, config)
    return active_session()
  end

  local opts = build_opts(config, env_table, focus)
  local cmd = utils.parse_command(cmd_string)
  local shown_instance
  local user_on_buf = opts.win.on_buf
  opts.win.on_buf = function(instance)
    shown_instance = instance
    if user_on_buf then
      user_on_buf(instance)
    end
  end

  starting = true
  local opened, open_result = pcall(Snacks.terminal.open, cmd, opts)
  starting = false

  local term_instance = opened and open_result or nil
  local started = term_instance
    and term_instance:buf_valid()
    and vim.api.nvim_buf_get_option(term_instance.buf, "buftype") == "terminal"

  if started then
    local buf = term_instance.buf
    if vim.bo and vim.bo[buf] then
      pcall(function()
        vim.bo[buf].bufhidden = "hide"
        if config.tabs and config.tabs.enabled ~= false and config.tabs.unlist_buffers == true then
          vim.bo[buf].buflisted = false
        end
      end)
    end

    patch_instance(term_instance, config)
    local now_hr = vim.loop and vim.loop.hrtime and vim.loop.hrtime() or nil
    term_instance._cc.job_started_at = now_hr

    local sess_id = next_session_id
    next_session_id = next_session_id + 1
    local explicit_name = tabs.sanitize_name(session_opts.name)
    local sess_name = explicit_name or tabs.default_session_name(session_opts.cmd_args)
    local is_custom_name = explicit_name ~= nil

    ---@type SnacksSession
    local sess = {
      id = sess_id,
      buf = buf,
      name = sess_name,
      custom_name = is_custom_name,
      cmd_args = session_opts.cmd_args,
      auto_close = config.auto_close and true or false,
      job_started_at = now_hr,
      created_at = os.time(),
      closing = false,
    }

    vim.b[buf][OWNED_MARK] = true
    vim.b[buf][AUTO_CLOSE_VAR] = sess.auto_close
    vim.b[buf].claudecode_session_id = sess.id
    vim.b[buf].claudecode_session_name = sess.name
    vim.b[buf].claudecode_session_custom_name = sess.custom_name

    local window = plain(term_instance.opts or opts.win)
    window.keys = nil
    if window.relative ~= "win" then
      window.win = nil
    end
    pcall(function()
      vim.b[buf][WINDOW_VAR] = window
    end)

    pane = term_instance
    table.insert(sessions, sess)
    active_idx = #sessions
    remember_backdrop(term_instance)

    if not focus and term_instance.opts then
      term_instance.opts.enter = (config.snacks_win_opts or {}).enter
    end

    attach_session_autocmds(sess, config, false, term_instance)
    utils.map_terminal_suspend(buf)
    if config.tabs and config.tabs.enabled ~= false and config.tabs.keymaps == true then
      tabs.setup_buffer_keymaps(buf, config)
    end
    apply_pane_winbar(config)
    return sess
  else
    pane = nil
    local logger = require("claudecode.logger")
    local error_details = {}
    if not opened then
      table.insert(error_details, tostring(open_result):match("^[^\n]*"))
    elseif not term_instance then
      table.insert(error_details, "Snacks.terminal.open() returned nil")
    elseif not term_instance:buf_valid() then
      table.insert(error_details, "terminal instance is invalid")
      if term_instance.buf and not vim.api.nvim_buf_is_valid(term_instance.buf) then
        table.insert(error_details, "buffer is invalid")
      end
      if term_instance.win and not vim.api.nvim_win_is_valid(term_instance.win) then
        table.insert(error_details, "window is invalid")
      end
    else
      table.insert(error_details, "no terminal job started")
    end

    local leftover = term_instance or shown_instance
    if leftover then
      leftover:close({ buf = true })
    end

    local error_msg = string.format(
      "Failed to open Claude terminal using Snacks. Details: %s. Context: cmd='%s'",
      table.concat(error_details, ", "),
      cmd_string
    )
    vim.notify(error_msg, vim.log.levels.ERROR)
    local env_keys = vim.tbl_keys and vim.tbl_keys(opts.env or {}) or {}
    table.sort(env_keys)
    logger.debug("terminal", error_msg .. ", opts=" .. vim.inspect(vim.tbl_extend("force", opts, { env = env_keys })))
    return nil
  end
end

local function start_additional_session(cmd_string, env_table, config, focus, session_opts)
  session_opts = session_opts or {}
  if starting then
    return nil
  end

  -- Ensure the shared pane window is visible before spawning so termopen inherits the exact pane geometry.
  if not is_pane_visible(pane) then
    if not cc_show(pane, focus, config) then
      return nil
    end
  end

  local win = pane and pane.win
  if not (win and vim.api.nvim_win_is_valid(win)) then
    vim.notify("Failed to open new Claude session: Claude window is unavailable.", vim.log.levels.ERROR)
    return nil
  end

  local prev_buf = pane.buf
  if prev_buf and vim.api.nvim_buf_is_valid(prev_buf) and vim.bo and vim.bo[prev_buf] then
    pcall(function()
      vim.bo[prev_buf].bufhidden = "hide"
    end)
  end

  local new_buf = vim.api.nvim_create_buf(false, false)
  vim.bo[new_buf].bufhidden = "hide"
  vim.bo[new_buf].buflisted = false
  vim.b[new_buf][OWNED_MARK] = true
  vim.b[new_buf][AUTO_CLOSE_VAR] = config.auto_close and true or false

  local sess_id = next_session_id
  next_session_id = next_session_id + 1
  local explicit_name = tabs.sanitize_name(session_opts.name)
  local sess_name = explicit_name or tabs.default_session_name(session_opts.cmd_args)
  local is_custom_name = explicit_name ~= nil

  vim.b[new_buf].claudecode_session_id = sess_id
  vim.b[new_buf].claudecode_session_name = sess_name
  vim.b[new_buf].claudecode_session_custom_name = is_custom_name

  -- Update pane.buf BEFORE swapping so Snacks' fixbuf() accepts the new buffer.
  pane.buf = new_buf
  pane.scratch_buf = new_buf
  local swapped, swap_err = tabs.set_win_buf(win, new_buf, { ignore_bufenter = true })
  if not swapped then
    pane.buf = prev_buf
    pane.scratch_buf = prev_buf
    safe_delete_non_last_buf(new_buf)
    vim.notify("Failed to open new Claude session: " .. tostring(swap_err), vim.log.levels.ERROR)
    return nil
  end

  local argv = utils.parse_command(cmd_string)
  starting = true
  local started, termopen_result = false, "Buffer deleted before termopen ran."
  if vim.api.nvim_buf_is_valid(new_buf) then
    vim.api.nvim_buf_call(new_buf, function()
      started, termopen_result = pcall(vim.fn.termopen, argv, {
        env = env_table,
        cwd = config.cwd,
      })
    end)
  end
  starting = false

  local failure = nil
  if not started then
    failure = " " .. tostring(termopen_result)
  elseif termopen_result <= 0 then
    failure = ""
  elseif not vim.api.nvim_buf_is_valid(new_buf) then
    failure = " Buffer deleted after termopen started."
  end

  if failure then
    vim.notify("Failed to open new Claude session." .. failure, vim.log.levels.ERROR)
    pane.buf = prev_buf
    pane.scratch_buf = prev_buf
    if prev_buf and vim.api.nvim_buf_is_valid(prev_buf) and vim.api.nvim_win_is_valid(win) then
      tabs.set_win_buf(win, prev_buf, { ignore_bufenter = true })
    end
    if vim.api.nvim_buf_is_valid(new_buf) then
      vim.b[new_buf][OWNED_MARK] = nil
      safe_delete_non_last_buf(new_buf)
    end
    apply_pane_winbar(config)
    return nil
  end

  vim.bo[new_buf].bufhidden = "hide"
  vim.bo[new_buf].buflisted = false

  local built_bo = (build_opts(config, env_table, focus).win or {}).bo or {}
  for k, v in pairs(built_bo) do
    pcall(function()
      vim.bo[new_buf][k] = v
    end)
  end

  if prev_buf and vim.api.nvim_buf_is_valid(prev_buf) then
    if vim.b[prev_buf][WINDOW_VAR] ~= nil then
      pcall(function()
        vim.b[new_buf][WINDOW_VAR] = vim.b[prev_buf][WINDOW_VAR]
      end)
    end
    if vim.b[prev_buf][BACKDROP_VAR] ~= nil then
      vim.b[new_buf][BACKDROP_VAR] = vim.b[prev_buf][BACKDROP_VAR]
    end
  end

  local now_hr = vim.loop and vim.loop.hrtime and vim.loop.hrtime() or nil
  ---@type SnacksSession
  local sess = {
    id = sess_id,
    buf = new_buf,
    name = sess_name,
    custom_name = is_custom_name,
    cmd_args = session_opts.cmd_args,
    auto_close = config.auto_close and true or false,
    job_started_at = now_hr,
    created_at = os.time(),
    closing = false,
  }

  table.insert(sessions, sess)
  active_idx = #sessions
  if pane._cc then
    pane._cc.config = config
    pane._cc.job_started_at = now_hr
  end

  if type(pane.map) == "function" then
    pcall(pane.map, pane)
  end
  utils.map_terminal_suspend(new_buf)
  if config.tabs and config.tabs.enabled ~= false and config.tabs.keymaps == true then
    tabs.setup_buffer_keymaps(new_buf, config)
  end
  attach_session_autocmds(sess, config, true, nil)
  apply_pane_winbar(config)

  if focus and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
    maybe_start_insert(pane, config)
  end

  return sess
end

function M.setup(term_config)
  stored_config = term_config
end

---Open or focus the active Claude session (or spawn Session 1 if none exists).
---@param cmd_string string
---@param env_table table
---@param config ClaudeCodeTerminalConfig
---@param focus boolean?
function M.open(cmd_string, env_table, config, focus)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return
  end

  focus = utils.normalize_focus(focus)
  adopt_existing_terminals(config)

  local act = active_session()
  if pane and act and vim.api.nvim_buf_is_valid(act.buf) then
    pane.buf = act.buf
    pane.scratch_buf = act.buf
    cc_show(pane, focus, config)
    return
  end

  start_first_session(cmd_string, env_table, config, focus, nil)
end

---Spawn a new Claude session tab in the shared Snacks pane.
---@param cmd_string string
---@param env_table table
---@param config ClaudeCodeTerminalConfig
---@param opts table|nil
---@return ClaudeCodeSessionInfo|nil
function M.new_session(cmd_string, env_table, config, opts)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return nil
  end

  opts = opts or {}
  local focus = utils.normalize_focus(opts.focus)
  adopt_existing_terminals(config)

  local sess
  if #sessions == 0 or not pane then
    sess = start_first_session(cmd_string, env_table, config, focus, opts)
  else
    sess = start_additional_session(cmd_string, env_table, config, focus, opts)
  end

  if not sess then
    return nil
  end
  return session_to_info(sess, active_idx)
end

---Close the specified session (default: active session).
---@param index integer|nil
---@return boolean
function M.close_session(index)
  if not is_available() then
    return false
  end
  adopt_existing_terminals()
  if #sessions == 0 or not pane then
    stop_native_terminal()
    return false
  end

  local idx = index or active_idx
  if not idx or idx < 1 or idx > #sessions then
    return false
  end

  local sess = sessions[idx]
  local closing_bufnr = sess.buf
  local jobid = (
    vim.api.nvim_buf_is_valid(closing_bufnr)
    and vim.bo
    and vim.bo[closing_bufnr]
    and vim.bo[closing_bufnr].channel
  ) or 0
  local is_last = (#sessions == 1)
  local closing_pane = is_last and pane or nil
  sess.closing = true

  -- Remove from session list & switch pane to adjacent session BEFORE waiting on jobstop.
  remove_session_at(idx, {
    close_pane_if_last = false,
    delete_buf = false,
    config = stored_config,
  })

  if jobid > 0 and vim.fn and vim.fn.jobwait and vim.fn.jobwait({ jobid }, 0)[1] == -1 then
    if closing_pane and closing_pane._cc then
      closing_pane._cc.closing = true
    end
    if vim.api.nvim_buf_is_valid(closing_bufnr) then
      vim.b[closing_bufnr][OWNED_MARK] = nil
    end
    local exited = false
    if vim.api.nvim_create_autocmd and vim.api.nvim_buf_is_valid(closing_bufnr) then
      vim.api.nvim_create_autocmd("TermClose", {
        buffer = closing_bufnr,
        once = true,
        callback = function()
          exited = true
        end,
      })
    end
    if owned.is_young(sess.job_started_at) then
      owned.wait_for_exec(jobid)
    end
    vim.fn.jobstop(jobid)
    vim.wait(1000, function()
      return exited or not vim.api.nvim_buf_is_valid(closing_bufnr)
    end, 10)
  end

  if is_last then
    if closing_pane then
      if closing_pane._cc then
        closing_pane._cc.ignore_close = false
      end
      if closing_pane:buf_valid() then
        closing_pane:close()
      end
    end
    if vim.api.nvim_buf_is_valid(closing_bufnr) then
      pcall(vim.api.nvim_buf_delete, closing_bufnr, { force = true })
    end
  else
    safe_delete_non_last_buf(closing_bufnr)
    apply_pane_winbar(stored_config)
  end

  return true
end

---@param id integer
---@return boolean
function M.close_session_by_id(id)
  adopt_existing_terminals()
  local idx = find_session_index_by_id(id)
  if not idx then
    return false
  end
  return M.close_session(idx)
end

---Close the active session (closes pane if it was the last session).
function M.close()
  M.close_session(nil)
end

---Close all open Claude sessions and tear down the Snacks pane.
function M.close_all()
  if not is_available() then
    return
  end
  adopt_existing_terminals()
  while #sessions > 0 do
    if not M.close_session(#sessions) then
      break
    end
  end
end

---Switch to 1-based session tab `index`.
---@param index integer
---@param config table|nil
---@param opts table|nil { focus?: boolean, preserve_mode?: boolean, enter_insert?: boolean }
---@return boolean
function M.switch_session(index, config, opts)
  if not is_available() then
    return false
  end
  adopt_existing_terminals(config)
  if type(index) ~= "number" or index < 1 or index > #sessions or not pane then
    return false
  end

  opts = opts or {}
  local cfg = effective_cfg(config)

  -- Check visibility & mode BEFORE updating pane.buf / active_idx.
  local was_visible = is_pane_visible(pane)
  local was_in_pane = was_visible and (vim.api.nvim_get_current_win() == pane.win)
  local cur_mode = (vim.api.nvim_get_mode and vim.api.nvim_get_mode().mode) or "n"

  active_idx = index
  local target = sessions[active_idx]
  if not (target and target.buf and vim.api.nvim_buf_is_valid(target.buf)) then
    return false
  end

  pane.buf = target.buf
  pane.scratch_buf = target.buf

  if was_visible then
    tabs.set_win_buf(pane.win, target.buf, { ignore_bufenter = true })
    apply_pane_winbar(cfg)
    if opts.focus ~= false then
      if not was_in_pane then
        vim.api.nvim_set_current_win(pane.win)
      end
      local want_insert = cfg.auto_insert ~= false
        and (
          opts.enter_insert == true
          or (not was_in_pane and not opts.preserve_mode)
          or (opts.preserve_mode and was_in_pane and cur_mode == "t")
        )
      if want_insert then
        maybe_start_insert(pane, cfg)
      end
    end
  else
    cc_show(pane, opts.focus ~= false, cfg)
  end

  return true
end

---@param id integer
---@param config table|nil
---@param opts table|nil
---@return boolean
function M.switch_session_by_id(id, config, opts)
  adopt_existing_terminals(config)
  local idx = find_session_index_by_id(id)
  if not idx then
    return false
  end
  return M.switch_session(idx, config, opts)
end

---@param config table|nil
---@param opts table|nil
---@return boolean
function M.next_session(config, opts)
  adopt_existing_terminals(config)
  if #sessions == 0 then
    return false
  end
  local cur = active_idx or 1
  local next_idx = (cur % #sessions) + 1
  return M.switch_session(next_idx, config, opts)
end

---@param config table|nil
---@param opts table|nil
---@return boolean
function M.prev_session(config, opts)
  adopt_existing_terminals(config)
  if #sessions == 0 then
    return false
  end
  local cur = active_idx or 1
  local prev_idx = ((cur - 2) % #sessions) + 1
  return M.switch_session(prev_idx, config, opts)
end

---@param index integer|nil
---@param new_name string|nil
---@return boolean
function M.rename_session(index, new_name)
  adopt_existing_terminals()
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
  apply_pane_winbar(stored_config)
  return true
end

---@return ClaudeCodeSessionInfo[]
function M.list_sessions()
  adopt_existing_terminals()
  local result = {}
  for i, sess in ipairs(sessions) do
    table.insert(result, session_to_info(sess, i))
  end
  return result
end

---@return ClaudeCodeSessionInfo|nil
function M.get_active_session()
  adopt_existing_terminals()
  local act = active_session()
  if not act then
    return nil
  end
  return session_to_info(act, active_idx)
end

---@return number[]
function M.get_all_bufnrs()
  adopt_existing_terminals()
  local bufs = {}
  for _, sess in ipairs(sessions) do
    if sess.buf and vim.api.nvim_buf_is_valid(sess.buf) and not owned.job_ended(sess.buf) then
      table.insert(bufs, sess.buf)
    end
  end
  return bufs
end

---Simple toggle: always show/hide terminal regardless of focus.
---@param cmd_string string
---@param env_table table
---@param config table
function M.simple_toggle(cmd_string, env_table, config)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return
  end

  local logger = require("claudecode.logger")
  adopt_existing_terminals(config)

  local act = active_session()
  if pane and act and vim.api.nvim_buf_is_valid(act.buf) then
    pane.buf = act.buf
    pane.scratch_buf = act.buf
    if is_pane_visible(pane) then
      logger.debug("terminal", "Simple toggle: hiding visible terminal")
      cc_hide(pane)
    else
      logger.debug("terminal", "Simple toggle: showing hidden terminal")
      cc_show(pane, true, config)
    end
  else
    logger.debug("terminal", "Simple toggle: creating new terminal")
    M.open(cmd_string, env_table, config)
  end
end

---Smart focus toggle: switches to terminal if not focused, hides if currently focused.
---@param cmd_string string
---@param env_table table
---@param config table
function M.focus_toggle(cmd_string, env_table, config)
  if not is_available() then
    vim.notify("Snacks.nvim terminal provider selected but Snacks.terminal not available.", vim.log.levels.ERROR)
    return
  end

  local logger = require("claudecode.logger")
  adopt_existing_terminals(config)

  local act = active_session()
  if pane and act and vim.api.nvim_buf_is_valid(act.buf) then
    pane.buf = act.buf
    pane.scratch_buf = act.buf
    if not is_pane_visible(pane) then
      logger.debug("terminal", "Focus toggle: showing hidden terminal")
      cc_show(pane, true, config)
    elseif pane.win == vim.api.nvim_get_current_win() then
      logger.debug("terminal", "Focus toggle: hiding terminal (currently focused)")
      cc_hide(pane)
    else
      logger.debug("terminal", "Focus toggle: focusing terminal")
      vim.api.nvim_set_current_win(pane.win)
      maybe_start_insert(pane, config)
    end
  else
    logger.debug("terminal", "Focus toggle: creating new terminal")
    M.open(cmd_string, env_table, config)
  end
end

---@param cmd_string string
---@param env_table table
---@param config table
function M.toggle(cmd_string, env_table, config)
  M.simple_toggle(cmd_string, env_table, config)
end

---@return number?
function M.get_active_bufnr()
  adopt_existing_terminals()
  local act = active_session()
  if act and act.buf and vim.api.nvim_buf_is_valid(act.buf) and not owned.job_ended(act.buf) then
    return act.buf
  end
  return nil
end

---@param tab number?
---@return boolean hidden
function M.hide_float(tab)
  if not (pane and pane:buf_valid() and is_pane_visible(pane) and win_is_floating(pane.win)) then
    return false
  end
  if tab ~= nil and vim.api.nvim_win_get_tabpage(pane.win) ~= tab then
    return false
  end
  cc_hide(pane)
  return true
end

---@return boolean
function M.is_available()
  return is_available()
end

---@return table? terminal
function M._get_terminal_for_test()
  return pane
end

---@return table
function M._get_sessions_for_test()
  return {
    sessions = sessions,
    active_idx = active_idx,
    pane = pane,
  }
end

---@type ClaudeCodeTerminalProvider
return M
