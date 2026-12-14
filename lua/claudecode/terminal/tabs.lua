---Shared session tab management, winbar rendering, highlights, click handlers,
---buffer-local navigation keymaps, and safe buffer swapping for Claude Code terminals.
---@module 'claudecode.terminal.tabs'

local M = {}

local function copy_table(tbl)
  if vim and type(vim.deepcopy) == "function" then
    return vim.deepcopy(tbl)
  end
  local out = {}
  for k, v in pairs(tbl) do
    out[k] = type(v) == "table" and copy_table(v) or v
  end
  return out
end

---@type ClaudeCodeTerminalTabsConfig
M.defaults = {
  enabled = true,
  show_winbar = true,
  show_when_single = false,
  show_close_button = true,
  show_new_button = true,
  show_index = true,
  max_name_length = 18,
  keymaps = false,
  unlist_buffers = false,
  use_term_title = true,
  route_mentions_to_active = true,
}

---Winbar statusline expression that renders the session tab bar dynamically.
M.WINBAR_EXPR = "%!v:lua.require'claudecode.terminal.tabs'.render_winbar()"

local BOOLEAN_KEYS = {
  enabled = true,
  show_winbar = true,
  show_when_single = true,
  show_close_button = true,
  show_new_button = true,
  show_index = true,
  keymaps = true,
  unlist_buffers = true,
  use_term_title = true,
  route_mentions_to_active = true,
}

---Merge and validate user `terminal.tabs` options against defaults.
---@param user_tabs table|nil
---@param base table|nil Optional base table to merge onto (defaults to M.defaults)
---@return ClaudeCodeTerminalTabsConfig
function M.merge_config(user_tabs, base)
  local merged = copy_table(base or M.defaults)
  if user_tabs == nil then
    return merged
  end
  if type(user_tabs) ~= "table" then
    vim.notify("claudecode.terminal.setup: Invalid value for tabs (expected table)", vim.log.levels.WARN)
    return merged
  end

  for k, v in pairs(user_tabs) do
    if BOOLEAN_KEYS[k] then
      if type(v) == "boolean" then
        merged[k] = v
      else
        vim.notify(
          "claudecode.terminal.setup: Invalid value for tabs." .. k .. ": " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    elseif k == "max_name_length" then
      if type(v) == "number" and v >= 2 then
        merged.max_name_length = math.floor(v)
      else
        vim.notify(
          "claudecode.terminal.setup: Invalid value for tabs.max_name_length: " .. tostring(v),
          vim.log.levels.WARN
        )
      end
    else
      vim.notify("claudecode.terminal.setup: Unknown configuration key: tabs." .. tostring(k), vim.log.levels.WARN)
    end
  end

  return merged
end

local function define_highlights()
  if not (vim.api and vim.api.nvim_set_hl) then
    return
  end
  vim.api.nvim_set_hl(0, "ClaudeCodeTabActive", { link = "TabLineSel", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabInactive", { link = "TabLine", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabFill", { link = "TabLineFill", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabSeparator", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabButton", { link = "TabLine", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabCloseActive", { link = "ClaudeCodeTabActive", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabCloseInactive", { link = "ClaudeCodeTabInactive", default = true })
  vim.api.nvim_set_hl(0, "ClaudeCodeTabExited", { link = "DiagnosticWarn", default = true })
end

local highlights_autocmd_registered = false

---Register theme-friendly default highlight groups for the session tab bar.
function M.setup_highlights()
  define_highlights()
end

local function ensure_highlights_autocmd()
  if highlights_autocmd_registered then
    return
  end
  define_highlights()
  if vim.api and vim.api.nvim_create_augroup and vim.api.nvim_create_autocmd then
    highlights_autocmd_registered = true
    local group = vim.api.nvim_create_augroup("ClaudeCodeTabHighlights", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = group,
      callback = define_highlights,
      desc = "Re-apply default highlight links for Claude Code session tabs",
    })
  end
end

---Swap `buf` into `win`, preserving outgoing terminal buffers, temporarily clearing
---Neovim 0.10+'s `winfixbuf` if set (so Snacks windows do not raise E1513), and
---optionally suppressing `BufEnter` (so Snacks' auto_insert does not jump into
---Terminal mode when cycling tabs in Normal mode).
---@param win number
---@param buf number
---@param opts? { ignore_bufenter?: boolean }
---@return boolean ok
---@return string|nil err
function M.set_win_buf(win, buf, opts)
  if not (win and vim.api.nvim_win_is_valid(win) and buf and vim.api.nvim_buf_is_valid(buf)) then
    return false, "invalid window or buffer"
  end

  local old_buf = vim.api.nvim_win_get_buf(win)
  if old_buf == buf then
    return true, nil
  end

  if old_buf and vim.api.nvim_buf_is_valid(old_buf) and vim.bo and vim.bo[old_buf] then
    local ok_bt, bt = pcall(function()
      return vim.bo[old_buf].buftype
    end)
    if ok_bt and bt == "terminal" then
      local ok_bh, bh = pcall(function()
        return vim.bo[old_buf].bufhidden
      end)
      if ok_bh and bh ~= "hide" then
        pcall(function()
          vim.bo[old_buf].bufhidden = "hide"
        end)
      end
    end
  end

  local has_winfixbuf, prev_winfixbuf = false, false
  if vim.api.nvim_get_option_value and vim.api.nvim_set_option_value then
    has_winfixbuf, prev_winfixbuf = pcall(vim.api.nvim_get_option_value, "winfixbuf", { win = win })
    if has_winfixbuf and prev_winfixbuf then
      pcall(vim.api.nvim_set_option_value, "winfixbuf", false, { win = win })
    end
  end

  local ignore_bufenter = opts and opts.ignore_bufenter == true
  local ok, err
  if ignore_bufenter and vim.o and type(vim.o.eventignore) == "string" then
    local saved_ei = vim.o.eventignore
    local ignored = {}
    for entry in saved_ei:gmatch("[^,]+") do
      if entry:lower() ~= "-bufenter" then
        table.insert(ignored, entry)
      end
    end
    table.insert(ignored, "BufEnter")
    vim.o.eventignore = table.concat(ignored, ",")
    ok, err = pcall(vim.api.nvim_win_set_buf, win, buf)
    vim.o.eventignore = saved_ei
  else
    ok, err = pcall(vim.api.nvim_win_set_buf, win, buf)
  end

  if has_winfixbuf and prev_winfixbuf and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_set_option_value, "winfixbuf", true, { win = win })
  end

  return ok, ok and nil or tostring(err)
end

---Sanitize a session name by stripping newlines/control characters and trimming whitespace.
---@param name any
---@return string|nil
function M.sanitize_name(name)
  if type(name) ~= "string" then
    return nil
  end
  local cleaned = name:gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if cleaned == "" then
    return nil
  end
  return cleaned
end

---Escape literal `%` characters so statusline/winbar formatting never misinterprets them.
---@param text string
---@return string
function M.escape_statusline(text)
  return (tostring(text):gsub("%%", "%%%%"))
end

local function display_width(text)
  if vim.fn and vim.fn.strdisplaywidth then
    local ok, w = pcall(vim.fn.strdisplaywidth, text)
    if ok and type(w) == "number" then
      return w
    end
  end
  return #text
end

---Truncate a label to at most `max_len` display cells, appending an ellipsis if shortened.
---@param text string
---@param max_len number
---@return string
function M.truncate(text, max_len)
  max_len = math.max(2, math.floor(max_len or 18))
  if display_width(text) <= max_len then
    return text
  end
  local target = max_len - 1
  if vim.fn and vim.fn.strcharpart and vim.fn.strchars then
    local ok_len, nchars = pcall(vim.fn.strchars, text)
    if ok_len and type(nchars) == "number" then
      local out = ""
      for i = 0, nchars - 1 do
        local ch = vim.fn.strcharpart(text, i, 1)
        if display_width(out .. ch) > target then
          break
        end
        out = out .. ch
      end
      return out .. "…"
    end
  end
  return text:sub(1, target) .. "…"
end

---Derive a short default session name from CLI arguments passed to Claude.
---@param cmd_args string|nil
---@return string
function M.default_session_name(cmd_args)
  if type(cmd_args) == "string" and cmd_args ~= "" then
    local padded = " " .. cmd_args .. " "
    if padded:find("%s%-%-resume%s") or padded:find("%s%-r%s") then
      return "resume"
    end
    if padded:find("%s%-%-continue%s") or padded:find("%s%-c%s") then
      return "continue"
    end
    local model = padded:match("%s%-%-model%s+(%S+)") or padded:match("%s%-%-model=(%S+)")
    if model then
      model = model:gsub("^['\"]", ""):gsub("['\"]$", "")
      local sanitized = M.sanitize_name(model)
      if sanitized then
        return sanitized
      end
    end
  end
  return "Claude"
end

---Resolve the effective `tabs` config table from a terminal config (or module defaults).
---@param config table|nil
---@return ClaudeCodeTerminalTabsConfig
local function resolve_tabs_config(config)
  if type(config) == "table" and type(config.tabs) == "table" then
    return config.tabs
  end
  local ok, terminal = pcall(require, "claudecode.terminal")
  if ok and terminal and terminal.defaults and type(terminal.defaults.tabs) == "table" then
    return terminal.defaults.tabs
  end
  return M.defaults
end

---Parse a terminal buffer's `b:term_title` (set via OSC 0/2 by Claude Code's `/rename` or
---auto-title controller) into a clean tab label, stripping leading status/spinner glyphs.
---Returns nil for Neovim's default `term://...` title or generic `"Claude Code"` / `"Claude"`.
---@param raw_title any
---@return string|nil
function M.parse_term_title(raw_title)
  if type(raw_title) ~= "string" or raw_title == "" then
    return nil
  end
  if raw_title:sub(1, 7) == "term://" then
    return nil
  end
  local s = raw_title:gsub("^%s+", "")
  -- Strip Braille spinner (U+2800..U+28FF: UTF-8 0xE2 0xA0..0xA3 0x80..0xBF) + whitespace.
  local stripped = s:gsub("^\226[\160-\163][\128-\191]%s+", "")
  if stripped == s then
    for _, glyph in ipairs({ "✳", "✻", "✶", "✢", "✽", "•", "·", "*" }) do
      if s:sub(1, #glyph) == glyph and s:sub(#glyph + 1, #glyph + 1):match("%s") then
        stripped = s:sub(#glyph + 1):gsub("^%s+", "")
        break
      end
    end
  end
  local cleaned = M.sanitize_name(stripped)
  if not cleaned then
    return nil
  end
  local lower = cleaned:lower()
  if lower == "claude code" or lower == "claude" then
    return nil
  end
  return cleaned
end

---Resolve the effective display name for a session:
---1. Explicit `:ClaudeCodeRenameSession` custom name (when set)
---2. Live Claude Code terminal title from `b:term_title` (e.g. `/rename`), if enabled
---3. Default session name (`"Claude"`, `"resume"`, `"continue"`, model name)
---@param sess table
---@param config table|nil
---@return string
function M.resolve_session_name(sess, config)
  if sess.custom_name and sess.name and sess.name ~= "" then
    return sess.name
  end
  local cfg = resolve_tabs_config(config)
  if
    cfg.use_term_title ~= false
    and sess.buf
    and vim.api
    and vim.api.nvim_buf_is_valid
    and vim.api.nvim_buf_is_valid(sess.buf)
  then
    local raw = vim.b and vim.b[sess.buf] and vim.b[sess.buf].term_title
    local parsed = M.parse_term_title(raw)
    if parsed then
      return parsed
    end
  end
  return sess.name or "Claude"
end

---Whether the session tab winbar should be visible for `session_count` sessions.
---@param session_count number
---@param config table|nil
---@return boolean
function M.should_show_winbar(session_count, config)
  local cfg = resolve_tabs_config(config)
  if cfg.enabled == false or cfg.show_winbar == false then
    return false
  end
  if not session_count or session_count <= 0 then
    return false
  end
  if session_count == 1 then
    return cfg.show_when_single == true
  end
  return true
end

---Apply or clear the winbar option on `win` and trigger a redraw.
---Setting `winbar = ""` frees the winbar row completely when hidden.
---@param win number|nil
---@param session_count number
---@param config table|nil
function M.apply_winbar(win, session_count, config)
  if not (win and vim.api and vim.api.nvim_win_is_valid and vim.api.nvim_win_is_valid(win)) then
    return
  end
  local should_show = M.should_show_winbar(session_count, config)
  if should_show then
    ensure_highlights_autocmd()
  end
  local expr = should_show and M.WINBAR_EXPR or ""
  if vim.wo and vim.wo[win] then
    pcall(function()
      vim.wo[win].winbar = expr
    end)
  elseif vim.api.nvim_set_option_value then
    pcall(vim.api.nvim_set_option_value, "winbar", expr, { win = win })
  end
  if vim.cmd then
    pcall(vim.cmd, "redrawstatus")
  end
end

---Render the bufferline-style clickable session tab bar for the Claude window.
---@return string
function M.render_winbar()
  local ok_term, terminal = pcall(require, "claudecode.terminal")
  if not ok_term or not terminal or type(terminal.list_sessions) ~= "function" then
    return ""
  end

  local sessions = terminal.list_sessions()
  local cfg = resolve_tabs_config(terminal.defaults)
  if #sessions == 0 or not M.should_show_winbar(#sessions, { tabs = cfg }) then
    return ""
  end

  local win = vim.g and vim.g.statusline_winid or nil
  if not (win and win ~= 0 and vim.api.nvim_win_is_valid(win)) then
    win = vim.api.nvim_get_current_win()
  end
  local win_width = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or 80

  local show_new = cfg.show_new_button ~= false
  local show_close = cfg.show_close_button ~= false
  local show_index = cfg.show_index ~= false
  local max_name_len = cfg.max_name_length or 18
  local new_btn_width = show_new and 3 or 0
  local avail_width = math.max(8, win_width - new_btn_width)

  local function build_tab_item(i, sess, name_limit)
    local raw_name = M.truncate(sess.name or "Claude", name_limit)
    local prefix = show_index and (tostring(sess.index or i) .. ": ") or ""
    local suffix = (sess.alive == false) and " [x]" or ""
    local plain_body = prefix .. raw_name .. suffix
    local escaped_body = M.escape_statusline(plain_body)

    local tab_hl
    if sess.alive == false and not sess.active then
      tab_hl = "ClaudeCodeTabExited"
    elseif sess.active then
      tab_hl = "ClaudeCodeTabActive"
    else
      tab_hl = "ClaudeCodeTabInactive"
    end
    local close_hl = sess.active and "ClaudeCodeTabCloseActive" or "ClaudeCodeTabCloseInactive"

    local seg
    local width
    local extra_cells
    if show_close then
      seg = string.format(
        "%%#%s#%%%d@v:lua.ClaudeCodeTabs.click@ %s %%X%%#%s#%%%d@v:lua.ClaudeCodeTabs.close@× %%X",
        tab_hl,
        sess.id,
        escaped_body,
        close_hl,
        sess.id
      )
      -- " " + body + " " + "× " = 4 extra cells
      extra_cells = display_width(prefix) + display_width(suffix) + 4
      width = display_width(plain_body) + 4
    else
      seg = string.format("%%#%s#%%%d@v:lua.ClaudeCodeTabs.click@ %s %%X", tab_hl, sess.id, escaped_body)
      extra_cells = display_width(prefix) + display_width(suffix) + 2
      width = display_width(plain_body) + 2
    end

    return {
      str = seg,
      width = width,
      extra_cells = extra_cells,
    }
  end

  local items = {}
  local active_i = 1
  for i, sess in ipairs(sessions) do
    if sess.active then
      active_i = i
    end
    items[i] = build_tab_item(i, sess, max_name_len)
  end

  -- Determine visible slice [left, right] guaranteed to contain active_i
  local total_all = 0
  for i, item in ipairs(items) do
    total_all = total_all + item.width + (i > 1 and 1 or 0)
  end

  local left, right
  if total_all <= avail_width then
    left, right = 1, #items
  else
    left, right = active_i, active_i
    local used = items[active_i].width
    local function overhead(l, r)
      return (l > 1 and 2 or 0) + (r < #items and 2 or 0)
    end
    local expanded = true
    while expanded do
      expanded = false
      if right < #items then
        local next_w = used + 1 + items[right + 1].width
        if next_w + overhead(left, right + 1) <= avail_width then
          right = right + 1
          used = next_w
          expanded = true
        end
      end
      if left > 1 then
        local prev_w = used + 1 + items[left - 1].width
        if prev_w + overhead(left - 1, right) <= avail_width then
          left = left - 1
          used = prev_w
          expanded = true
        end
      end
    end
    -- If even the lone active tab + overflow arrows exceeds avail_width, shrink its name to fit.
    local ov = overhead(left, right)
    if left == right and items[active_i].width + ov > avail_width then
      local budget = avail_width - ov - items[active_i].extra_cells
      if budget >= 2 then
        items[active_i] = build_tab_item(active_i, sessions[active_i], budget)
      end
    end
  end

  local parts = {}
  if left > 1 then
    table.insert(parts, "%#ClaudeCodeTabButton#%0@v:lua.ClaudeCodeTabs.prev@‹ %X")
  end
  for i = left, right do
    if i > left then
      table.insert(parts, "%#ClaudeCodeTabSeparator#│")
    end
    table.insert(parts, items[i].str)
  end
  if right < #items then
    table.insert(parts, "%#ClaudeCodeTabButton#%0@v:lua.ClaudeCodeTabs.next@ ›%X")
  end

  table.insert(parts, "%#ClaudeCodeTabFill#%=")
  if show_new then
    table.insert(parts, "%#ClaudeCodeTabButton#%0@v:lua.ClaudeCodeTabs.new@ + %X")
  end

  return table.concat(parts)
end

---Register global click callbacks referenced by `%@v:lua.ClaudeCodeTabs.<fn>@`.
---Neovim's statusline click lookup resolves global table paths (`v:lua.Foo.bar`),
---not `v:lua.require'...'.bar`.
local function register_click_handlers()
  _G.ClaudeCodeTabs = {
    click = function(session_id, _clicks, button, _mods)
      local was_term = false
      if vim.api and vim.api.nvim_get_mode then
        local ok, m = pcall(vim.api.nvim_get_mode)
        was_term = ok and m and m.mode == "t" or false
      end
      vim.schedule(function()
        local ok, terminal = pcall(require, "claudecode.terminal")
        if not ok or not terminal then
          return
        end
        if button == "m" then
          terminal.close_session_by_id(session_id)
        elseif button == "l" then
          terminal.select_session_by_id(session_id, {
            focus = true,
            preserve_mode = not was_term,
            enter_insert = was_term,
          })
        end
      end)
    end,
    close = function(session_id, _clicks, button, _mods)
      if button == "l" or button == "m" then
        vim.schedule(function()
          local ok, terminal = pcall(require, "claudecode.terminal")
          if ok and terminal then
            terminal.close_session_by_id(session_id)
          end
        end)
      end
    end,
    new = function(_id, _clicks, button, _mods)
      if button == "l" then
        vim.schedule(function()
          local ok, terminal = pcall(require, "claudecode.terminal")
          if ok and terminal then
            terminal.new_session()
          end
        end)
      end
    end,
    prev = function(_id, _clicks, button, _mods)
      if button == "l" then
        vim.schedule(function()
          local ok, terminal = pcall(require, "claudecode.terminal")
          if ok and terminal then
            terminal.prev_session({ preserve_mode = true })
          end
        end)
      end
    end,
    next = function(_id, _clicks, button, _mods)
      if button == "l" then
        vim.schedule(function()
          local ok, terminal = pcall(require, "claudecode.terminal")
          if ok and terminal then
            terminal.next_session({ preserve_mode = true })
          end
        end)
      end
    end,
  }
end

register_click_handlers()

---Set LazyVim-style Normal-mode buffer-local tab navigation keymaps on a Claude buffer.
---Existing buffer-local mappings are preserved so user FileType autocmds win.
---@param bufnr number
---@param config table|nil
function M.setup_buffer_keymaps(bufnr, config)
  if not (bufnr and vim.api and vim.api.nvim_buf_is_valid and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  local cfg = resolve_tabs_config(config)
  if cfg.enabled == false or cfg.keymaps ~= true then
    return
  end
  if not (vim.keymap and vim.keymap.set) then
    return
  end

  local mappings = {
    {
      lhs = "H",
      fn = function()
        require("claudecode.terminal").prev_session({ preserve_mode = true })
      end,
      desc = "Prev Claude session",
    },
    {
      lhs = "L",
      fn = function()
        require("claudecode.terminal").next_session({ preserve_mode = true })
      end,
      desc = "Next Claude session",
    },
    {
      lhs = "[b",
      fn = function()
        require("claudecode.terminal").prev_session({ preserve_mode = true })
      end,
      desc = "Prev Claude session",
    },
    {
      lhs = "]b",
      fn = function()
        require("claudecode.terminal").next_session({ preserve_mode = true })
      end,
      desc = "Next Claude session",
    },
  }

  for _, map in ipairs(mappings) do
    local has_buf_map = false
    if vim.api.nvim_buf_call and vim.fn and vim.fn.maparg then
      local ok, existing = pcall(vim.api.nvim_buf_call, bufnr, function()
        return vim.fn.maparg(map.lhs, "n", false, true)
      end)
      if ok and type(existing) == "table" and existing.buffer == 1 then
        has_buf_map = true
      end
    end
    if not has_buf_map then
      vim.keymap.set("n", map.lhs, map.fn, { buffer = bufnr, silent = true, desc = map.desc })
    end
  end
end

---Format a session entry for `vim.ui.select` session pickers.
---@param session ClaudeCodeSessionInfo
---@return string
function M.format_session_label(session)
  local marker = session.active and "*" or " "
  local status = session.alive == false and " [exited]" or ""
  return string.format("%s %d: %s%s", marker, session.index, session.name or "Claude", status)
end

return M
