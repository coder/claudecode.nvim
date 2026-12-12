--- Mock implementation of the Neovim API for tests.

--- Spy functionality for testing.
--- Provides a `spy.on` method to wrap functions and track their calls.
if _G.spy == nil then
  _G.spy = {
    on = function(table, method_name)
      local original = table[method_name]
      local calls = {}

      table[method_name] = function(...)
        table.insert(calls, { vals = { ... } })
        if original then
          return original(...)
        end
      end

      table[method_name].calls = calls
      table[method_name].spy = function()
        return {
          was_called = function(n)
            assert(#calls == n, "Expected " .. n .. " calls, got " .. #calls)
            return true
          end,
          was_not_called = function()
            assert(#calls == 0, "Expected 0 calls, got " .. #calls)
            return true
          end,
          was_called_with = function(...)
            local expected = { ... }
            assert(#calls > 0, "Function was never called")

            local last_call = calls[#calls].vals
            for i, v in ipairs(expected) do
              if type(v) == "table" and v._type == "match" then
                -- Use custom matcher (simplified for this mock)
                if v._match == "is_table" and type(last_call[i]) ~= "table" then
                  assert(false, "Expected table at arg " .. i)
                end
              else
                assert(last_call[i] == v, "Argument mismatch at position " .. i)
              end
            end
            return true
          end,
        }
      end

      return table[method_name]
    end,
  }

  --- Simple table matcher for spy assertions.
  --- Allows checking if an argument was a table.
  _G.match = {
    is_table = function()
      return { _type = "match", _match = "is_table" }
    end,
  }
end

---A function, or a value whose metatable has a `__call` function, as Neovim's vim.wait accepts. Neovim reads the real
---metatable even when `__metatable` hides it, so this uses `debug.getmetatable`.
local function is_callable(value)
  local metatable = debug.getmetatable(value)
  return type(value) == "function" or (type(metatable) == "table" and type(metatable.__call) == "function")
end

local vim = {
  _buffers = {},
  _windows = { [1000] = { buf = 1, width = 80 } }, -- winid -> { buf, width, cursor, config }
  _win_tab = { [1000] = 1 }, -- winid -> tabpage
  _tab_windows = { [1] = { 1000 } }, -- tabpage -> { winids }
  _next_winid = 1001,
  _commands = {},
  _autocmds = {},
  _vars = {},
  _options = {},
  _current_window = 1000,
  _tabs = { [1] = true },
  _current_tabpage = 1,

  api = {
    nvim_create_user_command = function(name, callback, opts)
      vim._commands[name] = {
        callback = callback,
        opts = opts,
      }
    end,

    nvim_create_augroup = function(name, opts)
      vim._autocmds[name] = {
        opts = opts,
        events = {},
      }
      return name
    end,

    nvim_create_autocmd = function(events, opts)
      local group = opts.group or "default"
      if not vim._autocmds[group] then
        vim._autocmds[group] = {
          opts = {},
          events = {},
        }
      end

      local id = #vim._autocmds[group].events + 1
      vim._autocmds[group].events[id] = {
        events = events,
        opts = opts,
      }

      return id
    end,

    nvim_clear_autocmds = function(opts)
      if opts.group then
        vim._autocmds[opts.group] = nil
      end
    end,

    nvim_exec_autocmds = function(event, opts)
      vim._exec_autocmds = vim._exec_autocmds or {}
      table.insert(vim._exec_autocmds, { event = event, opts = opts })
    end,

    nvim_get_current_buf = function()
      return 1
    end,

    nvim_buf_get_name = function(bufnr)
      return vim._buffers[bufnr] and vim._buffers[bufnr].name or ""
    end,

    nvim_win_get_cursor = function(winid)
      return vim._windows[winid] and vim._windows[winid].cursor or { 1, 0 }
    end,

    nvim_buf_get_lines = function(bufnr, start, end_line, strict)
      if not vim._buffers[bufnr] then
        return {}
      end

      local lines = vim._buffers[bufnr].lines or {}
      local result = {}
      -- Negative indexes count from the end, as in Neovim: end_line = -1 means through the last line.
      if start < 0 then
        start = #lines + 1 + start
      end
      if end_line < 0 then
        end_line = #lines + 1 + end_line
      end

      for i = start + 1, end_line do
        table.insert(result, lines[i] or "")
      end

      return result
    end,

    nvim_buf_get_option = function(bufnr, name)
      if not vim._buffers[bufnr] then
        return nil
      end

      local options = vim._buffers[bufnr].options
      if not options then
        return nil
      end
      return options[name]
    end,

    nvim_buf_delete = function(bufnr, opts)
      vim._buffers[bufnr] = nil
    end,

    nvim_echo = function(chunks, history, opts)
      -- Store the last echo message for test assertions.
      vim._last_echo = {
        chunks = chunks,
        history = history,
        opts = opts,
      }
    end,

    nvim_err_writeln = function(msg)
      vim._last_error = msg
    end,
    nvim_buf_set_name = function(bufnr, name)
      if vim._buffers[bufnr] then
        vim._buffers[bufnr].name = name
      else
        -- TODO: Consider if error handling for 'buffer not found' is needed for tests.
      end
    end,
    nvim_set_option_value = function(name, value, opts)
      -- Note: This mock simplifies 'scope = "local"' handling.
      -- In a real nvim_set_option_value, 'local' scope would apply to a specific
      -- buffer or window. Here, it's stored in a general options table if not
      -- a buffer-local option, or in the buffer's options table if `opts.buf` is provided.
      -- A more complex mock might be needed for intricate scope-related tests.
      if opts and opts.buf then
        if vim._buffers[opts.buf] then
          if not vim._buffers[opts.buf].options then
            vim._buffers[opts.buf].options = {}
          end
          vim._buffers[opts.buf].options[name] = value
        else
          -- TODO: Consider if error handling for 'buffer not found' is needed for tests.
        end
      else
        vim._options[name] = value
      end
    end,

    -- Add missing API functions for diff tests
    nvim_create_buf = function(listed, scratch)
      local bufnr = #vim._buffers + 1
      vim._buffers[bufnr] = {
        name = "",
        lines = {},
        -- As in Neovim, a scratch buffer is 'buftype' nofile and any other buffer is a file buffer.
        options = { buftype = scratch and "nofile" or "", fileformat = "unix", fileencoding = "", bomb = false },
        listed = listed,
        scratch = scratch,
      }
      return bufnr
    end,

    nvim_buf_set_lines = function(bufnr, start, end_line, strict_indexing, replacement)
      if not vim._buffers[bufnr] then
        vim._buffers[bufnr] = { lines = {}, options = {} }
      end
      if (vim._buffers[bufnr].options or {}).modifiable == false then
        error("Vim:E21: Cannot make changes, 'modifiable' is off")
      end
      -- A Neovim buffer always has at least one line.
      vim._buffers[bufnr].lines = (replacement and #replacement > 0) and replacement or { "" }
    end,

    nvim_buf_set_option = function(bufnr, name, value)
      if not vim._buffers[bufnr] then
        vim._buffers[bufnr] = { lines = {}, options = {} }
      end
      if not vim._buffers[bufnr].options then
        vim._buffers[bufnr].options = {}
      end
      vim._buffers[bufnr].options[name] = value
    end,

    nvim_buf_is_valid = function(bufnr)
      return vim._buffers[bufnr] ~= nil
    end,

    nvim_buf_is_loaded = function(bufnr)
      -- Every buffer is loaded, except one that bufadd() created and bufload() has not loaded yet, as in Neovim.
      return vim._buffers[bufnr] ~= nil and vim._buffers[bufnr].unloaded ~= true
    end,

    nvim_list_bufs = function()
      -- Return a list of buffer IDs
      local bufs = {}
      for bufnr, _ in pairs(vim._buffers) do
        table.insert(bufs, bufnr)
      end
      return bufs
    end,

    nvim_buf_call = function(bufnr, callback)
      -- Mock implementation - just call the callback. It also names the buffer for the calls that act on the current one.
      if vim._buffers[bufnr] then
        local outer = vim._buf_call_target
        vim._buf_call_target = bufnr
        local ok, result = pcall(callback)
        vim._buf_call_target = outer
        if not ok then
          error(result, 0)
        end
        return result
      end
      error("Invalid buffer id: " .. tostring(bufnr))
    end,

    nvim_get_autocmds = function(opts)
      if opts and opts.group then
        local group = vim._autocmds[opts.group]
        if group and group.events then
          local result = {}
          for id, event in pairs(group.events) do
            table.insert(result, {
              id = id,
              group = opts.group,
              event = event.events,
              pattern = event.opts.pattern,
              callback = event.opts.callback,
            })
          end
          return result
        end
      end
      return {}
    end,

    nvim_del_autocmd = function(id)
      -- Find and remove autocmd by id
      for group_name, group in pairs(vim._autocmds) do
        if group.events and group.events[id] then
          group.events[id] = nil
          return
        end
      end
    end,

    nvim_get_current_win = function()
      return vim._current_window
    end,

    nvim_set_current_win = function(winid)
      -- Mock implementation - just track that it was called
      vim._current_window = winid
      return true
    end,

    nvim_list_wins = function()
      -- As in Neovim, the windows of every tab, in tab order.
      local wins = {}
      local tabs = {}
      for tab in pairs(vim._tab_windows) do
        if vim._tabs[tab] then
          tabs[#tabs + 1] = tab
        end
      end
      table.sort(tabs)
      for _, tab in ipairs(tabs) do
        for _, winid in ipairs(vim._tab_windows[tab]) do
          if vim._windows[winid] then
            table.insert(wins, winid)
          end
        end
      end
      if #wins == 0 then
        -- Always have at least one window
        table.insert(wins, vim._current_window)
      end
      return wins
    end,

    nvim_win_set_buf = function(winid, bufnr)
      if not vim._windows[winid] then
        vim._windows[winid] = {}
      end
      local old_buf = vim._windows[winid].buf
      vim._windows[winid].buf = bufnr
      -- If old buffer is no longer displayed in any window, and has bufhidden=wipe, delete it
      if old_buf and vim._buffers[old_buf] then
        local still_visible = false
        for _, w in pairs(vim._windows) do
          if w.buf == old_buf then
            still_visible = true
            break
          end
        end
        if not still_visible then
          local opts = vim._buffers[old_buf].options or {}
          if opts.bufhidden == "wipe" then
            vim._buffers[old_buf] = nil
          end
        end
      end
    end,

    nvim_win_get_buf = function(winid)
      if vim._windows[winid] then
        return vim._windows[winid].buf or 1
      end
      return 1 -- Default buffer
    end,

    nvim_win_is_valid = function(winid)
      return vim._windows[winid] ~= nil
    end,

    nvim_win_close = function(winid, force)
      local old_buf = vim._windows[winid] and vim._windows[winid].buf
      vim._windows[winid] = nil
      -- remove from tab mapping
      local tab = vim._win_tab[winid]
      if tab and vim._tab_windows[tab] then
        local new_list = {}
        for _, w in ipairs(vim._tab_windows[tab]) do
          if w ~= winid then
            table.insert(new_list, w)
          end
        end
        vim._tab_windows[tab] = new_list
      end
      vim._win_tab[winid] = nil
      -- Apply bufhidden=wipe if now hidden
      if old_buf and vim._buffers[old_buf] then
        local still_visible = false
        for _, w in pairs(vim._windows) do
          if w.buf == old_buf then
            still_visible = true
            break
          end
        end
        if not still_visible then
          local opts = vim._buffers[old_buf].options or {}
          if opts.bufhidden == "wipe" then
            vim._buffers[old_buf] = nil
          end
        end
      end
    end,

    nvim_win_call = function(_, callback)
      -- Mock implementation - just call the callback. nvim_set_current_win accepts every id here, and so does this.
      return callback()
    end,

    nvim_win_get_config = function(winid)
      -- Mock implementation - return empty config for non-floating windows
      if vim._windows[winid] then
        return vim._windows[winid].config or {}
      end
      return {}
    end,

    nvim_win_get_option = function(winid, name)
      -- Window-local options (e.g. 'diff'). Default to false so a window is not
      -- treated as a diff window unless a test explicitly sets it.
      if vim._windows[winid] and vim._windows[winid].options then
        local value = vim._windows[winid].options[name]
        if value ~= nil then
          return value
        end
      end
      return false
    end,

    nvim_win_set_option = function(winid, name, value)
      if vim._windows[winid] then
        if not vim._windows[winid].options then
          vim._windows[winid].options = {}
        end
        vim._windows[winid].options[name] = value
      end
    end,

    nvim_win_set_width = function(winid, width)
      if vim._windows[winid] then
        vim._windows[winid].width = width
      end
    end,

    nvim_win_get_width = function(winid)
      return (vim._windows[winid] and vim._windows[winid].width) or 80
    end,

    nvim_win_get_height = function(winid)
      return (vim._windows[winid] and vim._windows[winid].height) or 24
    end,

    nvim_get_current_tabpage = function()
      return vim._current_tabpage
    end,

    nvim_tabpage_list_wins = function(tabpage)
      local tab = (tabpage == nil or tabpage == 0) and vim._current_tabpage or tabpage
      return vim._tab_windows[tab] or {}
    end,

    nvim_set_current_tabpage = function(tab)
      if vim._tabs[tab] then
        vim._current_tabpage = tab
      end
    end,

    nvim_tabpage_is_valid = function(tab)
      return vim._tabs[tab] == true
    end,

    nvim_tabpage_list_wins = function(tab)
      local t = tab
      if t == 0 then
        t = vim._current_tabpage
      end
      return vim._tab_windows[t] or {}
    end,

    nvim_tabpage_get_number = function(tab)
      return tab
    end,

    nvim_tabpage_set_var = function(tabpage, name, value)
      -- Mock tabpage variable setting
    end,

    nvim_win_get_tabpage = function(winid)
      return vim._win_tab[winid] or vim._current_tabpage
    end,

    nvim_buf_line_count = function(bufnr)
      local b = vim._buffers[bufnr]
      if not b or not b.lines then
        return 0
      end
      return #b.lines
    end,

    nvim_create_namespace = function(name)
      vim._namespaces = vim._namespaces or {}
      if vim._namespaces[name] then
        return vim._namespaces[name]
      end
      local id = (vim._next_ns_id or 1)
      vim._next_ns_id = id + 1
      vim._namespaces[name] = id
      return id
    end,

    nvim_buf_set_extmark = function(buf, ns_id, line, col, opts)
      if not vim._buffers[buf] then
        return 0
      end
      vim._buffers[buf].extmarks = vim._buffers[buf].extmarks or {}
      local mark = { ns_id = ns_id, line = line, col = col, opts = opts }
      table.insert(vim._buffers[buf].extmarks, mark)
      return #vim._buffers[buf].extmarks
    end,

    nvim_set_hl = function(ns_id, name, opts)
      vim._highlights = vim._highlights or {}
      vim._highlights[name] = { ns_id = ns_id, opts = opts }
    end,

    nvim_get_option_value = function(name, opts)
      if opts and opts.win and vim._windows[opts.win] then
        local win_opts = vim._windows[opts.win].options or {}
        if win_opts[name] ~= nil then
          return win_opts[name]
        end
      end
      if opts and opts.buf and vim._buffers[opts.buf] then
        local buf_opts = vim._buffers[opts.buf].options or {}
        if buf_opts[name] ~= nil then
          return buf_opts[name]
        end
      end
      return vim._options[name]
    end,

    nvim_win_get_option = function(winid, name)
      if vim._windows[winid] and vim._windows[winid].options then
        return vim._windows[winid].options[name]
      end
      return nil
    end,

    nvim_win_set_cursor = function(winid, pos)
      if vim._windows[winid] then
        vim._windows[winid].cursor = pos
      end
    end,
  },

  fn = {
    getpid = function()
      return 12345
    end,

    maparg = function()
      return {}
    end,

    -- The mock keeps no split tree, so a tab's tiled windows form one row.
    winlayout = function(tabnr)
      local leaves = {}
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabnr or 0)) do
        if (vim.api.nvim_win_get_config(win).relative or "") == "" then
          leaves[#leaves + 1] = { "leaf", win }
        end
      end
      if #leaves == 1 then
        return leaves[1]
      end
      return { "row", leaves }
    end,

    -- Every code point is one cell wide here. Real Neovim gives most CJK characters two.
    strdisplaywidth = function(text)
      return select(2, text:gsub("[^\128-\191]", ""))
    end,

    strcharpart = function(text, start, len)
      local chars = {}
      for char in text:gmatch("[^\128-\191][\128-\191]*") do
        table.insert(chars, char)
      end
      return table.concat(chars, "", start + 1, math.min(start + len, #chars))
    end,

    expand = function(path)
      return path:gsub("~", "/home/user")
    end,

    filereadable = function(path)
      -- Check if file actually exists
      local file = io.open(path, "r")
      if file then
        file:close()
        return 1
      end
      return 0
    end,

    bufnr = function(name)
      for bufnr, buf in pairs(vim._buffers) do
        if buf.name == name then
          return bufnr
        end
      end
      return -1
    end,

    bufadd = function(name)
      local existing = vim.fn.bufnr(name)
      if existing ~= -1 then
        return existing
      end
      local bufnr = vim.api.nvim_create_buf(false, false)
      vim.api.nvim_buf_set_name(bufnr, name)
      vim._buffers[bufnr].unloaded = true
      return bufnr
    end,

    -- Reads the file into a buffer that has no lines yet, as loading it would.
    bufload = function(bufnr)
      local buf = vim._buffers[bufnr]
      if buf then
        buf.unloaded = nil
      end
      if not buf or #buf.lines > 0 then
        return
      end
      local file = io.open(buf.name, "rb")
      if not file then
        return
      end
      local text = file:read("*a")
      file:close()
      buf.lines = vim.split((text:gsub("\n$", "")), "\n", { plain = true })
      buf.options = buf.options or {}
      buf.options.eol = text:sub(-1) == "\n"
    end,

    buflisted = function(bufnr)
      return vim._buffers[bufnr] and vim._buffers[bufnr].listed and 1 or 0
    end,

    bufexists = function(buf)
      if type(buf) == "number" then
        return vim._buffers[buf] and 1 or 0
      end
      return vim.fn.bufnr(buf) ~= -1 and 1 or 0
    end,

    isdirectory = function(path)
      local file = io.open(path, "r")
      if not file then
        return 0
      end
      -- Opening a directory works on Linux and macOS, and reading it fails with EISDIR.
      local _, _, errno = file:read(1)
      file:close()
      return errno == 21 and 1 or 0
    end,

    mkdir = function(path, flags)
      return 1
    end,

    getpos = function(mark)
      if mark == "'<" then
        return { 0, 1, 1, 0 }
      elseif mark == "'>" then
        return { 0, 1, 10, 0 }
      end
      return { 0, 0, 0, 0 }
    end,

    mode = function()
      return "n"
    end,

    fnameescape = function(name)
      return name:gsub(" ", "\\ ")
    end,

    getcwd = function()
      return "/home/user/project"
    end,

    simplify = function(path)
      return path
    end,

    --- Mock of wordcount() for the buffer that nvim_buf_call named, else buffer 1. Every line counts its bytes and a line
    --- break. A buffer with `empty = true` stands for Neovim's "--No lines in buffer--": its lines are { "" }, as
    --- nvim_buf_get_lines returns them, and it counts 0 bytes.
    wordcount = function()
      local buffer = vim._buffers[vim._buf_call_target or 1]
      local bytes = 0
      if buffer and not buffer.empty then
        for _, line in ipairs(buffer.lines or {}) do
          bytes = bytes + #line + 1
        end
      end
      return { bytes = bytes }
    end,

    fnamemodify = function(path, modifier)
      if modifier == ":t" then
        return path:match("([^/]+)$") or path
      end
      if modifier == ":h" then
        return path:match("^(.+)/[^/]*$") or (path:sub(1, 1) == "/" and "/" or ".")
      end
      if modifier == ":p" and path:sub(1, 1) ~= "/" then
        return vim.fn.getcwd() .. "/" .. path
      end
      return path
    end,

    has = function(feature)
      if feature == "nvim-0.8.0" then
        return 1
      end
      return 0
    end,
    stdpath = function(type)
      if type == "cache" then
        return "/tmp/nvim_mock_cache"
      elseif type == "config" then
        return "/tmp/nvim_mock_config"
      elseif type == "data" then
        return "/tmp/nvim_mock_data"
      elseif type == "temp" then
        return "/tmp"
      else
        return "/tmp/nvim_mock_stdpath_" .. type
      end
    end,
    tempname = function()
      -- Return a somewhat predictable temporary name for testing.
      -- The random number ensures some uniqueness if called multiple times.
      return "/tmp/nvim_mock_tempfile_" .. math.random(1, 100000)
    end,

    writefile = function(lines, filename, flags)
      -- Mock implementation - just record that it was called
      vim._written_files = vim._written_files or {}
      vim._written_files[filename] = lines
      return 0
    end,

    localtime = function()
      return os.time()
    end,
  },

  -- Callable with a command string, and indexable by command name (`vim.cmd.edit(path)`), as in Neovim.
  cmd = require("tests.helpers.ex_command")(function(command)
    -- Store the last command for test assertions.
    vim._last_command = command
    -- Implement minimal behavior for essential commands
    if command == "tabnew" then
      -- Create new tab with a new window and an unnamed buffer
      local new_tab = 1
      for k, _ in pairs(vim._tabs) do
        if k >= new_tab then
          new_tab = k + 1
        end
      end
      vim._tabs[new_tab] = true
      vim._current_tabpage = new_tab

      -- Create a new unnamed buffer
      local bufnr = vim.api.nvim_create_buf(false, true)
      vim._buffers[bufnr].name = ""
      vim._buffers[bufnr].options = vim._buffers[bufnr].options or {}
      vim._buffers[bufnr].options.modified = false
      vim._buffers[bufnr].lines = { "" }

      -- Create a new window for this tab
      local winid = vim._next_winid
      vim._next_winid = vim._next_winid + 1
      vim._windows[winid] = { buf = bufnr, width = 80 }
      vim._win_tab[winid] = new_tab
      vim._tab_windows[new_tab] = { winid }
      vim._current_window = winid
    elseif command:match("vsplit") then
      -- Split current window vertically; new window shows same buffer and, sharing its row, has its height
      local cur = vim._current_window
      local curtab = vim._current_tabpage
      local bufnr = vim._windows[cur] and vim._windows[cur].buf or 1
      local winid = vim._next_winid
      vim._next_winid = vim._next_winid + 1
      vim._windows[winid] = { buf = bufnr, width = 80, height = vim._windows[cur] and vim._windows[cur].height }
      vim._win_tab[winid] = curtab
      local list = vim._tab_windows[curtab] or {}
      table.insert(list, winid)
      vim._tab_windows[curtab] = list
      vim._current_window = winid
    elseif command:match("[^%w]split$") or command == "split" then
      -- Horizontal split: model similarly by creating a new window entry
      local cur = vim._current_window
      local curtab = vim._current_tabpage
      local bufnr = vim._windows[cur] and vim._windows[cur].buf or 1
      local winid = vim._next_winid
      vim._next_winid = vim._next_winid + 1
      vim._windows[winid] = { buf = bufnr, width = 80 }
      vim._win_tab[winid] = curtab
      local list = vim._tab_windows[curtab] or {}
      table.insert(list, winid)
      vim._tab_windows[curtab] = list
      vim._current_window = winid
    elseif command:match("^edit ") then
      local path = command:sub(6)
      -- Remove surrounding quotes if any
      path = path:gsub("^'", ""):gsub("'$", "")
      -- Undo the mock's fnameescape(), which escapes only spaces. A literal backslash stays.
      path = path:gsub("\\ ", " ")
      -- Find or create buffer for this path
      local bufnr = -1
      for id, b in pairs(vim._buffers) do
        if b.name == path then
          bufnr = id
          break
        end
      end
      if bufnr == -1 then
        bufnr = vim.api.nvim_create_buf(true, false)
        vim._buffers[bufnr].name = path
        -- Try to read file content if exists
        local f = io.open(path, "r")
        if f then
          -- Only read if the handle supports :read (avoid tests that stub io.open for writing only)
          local ok_read = (type(f) == "userdata") or (type(f) == "table" and type(f.read) == "function")
          if ok_read then
            local content = f:read("*a") or ""
            if type(f.close) == "function" then
              pcall(f.close, f)
            end
            vim._buffers[bufnr].lines = {}
            for line in (content .. "\n"):gmatch("(.-)\n") do
              table.insert(vim._buffers[bufnr].lines, line)
            end
          else
            -- Gracefully ignore non-readable stubs
          end
        end
      end
      vim.api.nvim_win_set_buf(vim._current_window, bufnr)
    elseif command:match("^tabclose") then
      local closing_tab = tonumber(command:match("^tabclose%s+(%d+)")) or vim._current_tabpage
      local closes_current = closing_tab == vim._current_tabpage
      local wins = vim._tab_windows[closing_tab] or {}
      for _, w in ipairs(wins) do
        if vim._windows[w] then
          vim.api.nvim_win_close(w, true)
        end
      end
      vim._tab_windows[closing_tab] = nil
      vim._tabs[closing_tab] = nil
      -- switch to lowest-numbered existing tab
      local new_cur = nil
      for t, _ in pairs(vim._tabs) do
        if not new_cur or t < new_cur then
          new_cur = t
        end
      end
      if closes_current and not new_cur then
        -- recreate a default tab and window
        vim._tabs[1] = true
        local bufnr = vim.api.nvim_create_buf(true, false)
        vim._buffers[bufnr].name = "/home/user/project/test.lua"
        local winid = vim._next_winid
        vim._next_winid = vim._next_winid + 1
        vim._windows[winid] = { buf = bufnr, width = 80 }
        vim._win_tab[winid] = 1
        vim._tab_windows[1] = { winid }
        vim._current_window = winid
        vim._current_tabpage = 1
      elseif closes_current then
        vim._current_tabpage = new_cur
        local list = vim._tab_windows[new_cur]
        if list and #list > 0 then
          vim._current_window = list[1]
        end
      end
    else
      -- other commands (wincmd etc.) are recorded but not simulated
    end
  end),

  json = {
    encode = function(data)
      -- Extremely simplified JSON encoding, sufficient for basic test cases.
      -- Does not handle all JSON types or edge cases.
      if type(data) == "table" then
        local parts = {}
        for k, v in pairs(data) do
          local val
          if type(v) == "string" then
            val = '"' .. v .. '"'
          elseif type(v) == "table" then
            val = vim.json.encode(v)
          else
            val = tostring(v)
          end

          if type(k) == "number" then
            table.insert(parts, val)
          else
            table.insert(parts, '"' .. k .. '":' .. val)
          end
        end

        if #parts > 0 and type(next(data)) == "number" then
          return "[" .. table.concat(parts, ",") .. "]"
        else
          return "{" .. table.concat(parts, ",") .. "}"
        end
      elseif type(data) == "string" then
        return '"' .. data .. '"'
      else
        return tostring(data)
      end
    end,

    decode = function(json_str)
      -- This is a non-functional stub for `vim.json.decode`.
      -- If tests require actual JSON decoding, a proper library or a more
      -- sophisticated mock implementation would be necessary.
      return {}
    end,
  },

  -- Additional missing vim functions
  wait = function(timeout, condition, interval, fast_only)
    assert(tonumber(timeout), "vim.wait: timeout must be a number")
    assert(condition == nil or is_callable(condition), "vim.wait: condition must be callable")
    assert(interval == nil or tonumber(interval), "vim.wait: interval must be a number")
    timeout = tonumber(timeout)
    interval = tonumber(interval) or 10
    assert(timeout >= 0, "vim.wait: timeout must be >= 0")
    assert(interval >= 0, "vim.wait: interval must be >= 0")

    local polls = math.floor(timeout / math.max(interval, 1)) + 1
    for _ = 1, polls do
      if condition and condition() then
        return true
      end
    end

    return false
  end,

  keymap = {
    set = function(mode, lhs, rhs, opts)
      -- Mock keymap setting
      vim._keymaps = vim._keymaps or {}
      vim._keymaps[mode] = vim._keymaps[mode] or {}
      vim._keymaps[mode][lhs] = { rhs = rhs, opts = opts }
    end,
  },

  split = function(str, sep, opts)
    local plain = opts and opts.plain
    local result = {}
    if plain then
      -- Plain split by literal separator
      local start_pos = 1
      while true do
        local found_start, found_end = str:find(sep, start_pos, true)
        if not found_start then
          table.insert(result, str:sub(start_pos))
          break
        end
        table.insert(result, str:sub(start_pos, found_start - 1))
        start_pos = found_end + 1
      end
    else
      local pattern = "([^" .. sep .. "]+)"
      for m in str:gmatch(pattern) do
        table.insert(result, m)
      end
    end
    return result
  end,

  -- A table with only number keys is a list. Like Neovim, an empty table is a list too.
  tbl_islist = function(t)
    if type(t) ~= "table" then
      return false
    end
    for key in pairs(t) do
      if type(key) ~= "number" then
        return false
      end
    end
    return true
  end,

  -- Add tbl_extend function for compatibility
  tbl_extend = function(behavior, ...)
    local tables = { ... }
    local result = {}

    for _, tbl in ipairs(tables) do
      for k, v in pairs(tbl) do
        if behavior == "force" or result[k] == nil then
          result[k] = v
        end
      end
    end

    return result
  end,

  -- Neovim's environment. Empty: Neovim runs in neither Rex nor Ghostty, so provider "auto" picks snacks or native.
  env = {},

  g = setmetatable({}, {
    __index = function(_, key)
      return vim._vars[key]
    end,
    __newindex = function(_, key, value)
      vim._vars[key] = value
    end,
  }),

  b = setmetatable({}, {
    __index = function(_, bufnr)
      -- Return buffer-local variables for the given buffer
      if vim._buffers[bufnr] then
        if not vim._buffers[bufnr].b_vars then
          vim._buffers[bufnr].b_vars = {}
        end
        return vim._buffers[bufnr].b_vars
      end
      return {}
    end,
    __newindex = function(_, bufnr, vars)
      -- Set buffer-local variables for the given buffer
      if vim._buffers[bufnr] then
        vim._buffers[bufnr].b_vars = vars
      end
    end,
  }),

  deepcopy = function(tbl)
    if type(tbl) ~= "table" then
      return tbl
    end

    local copy = {}
    for k, v in pairs(tbl) do
      if type(v) == "table" then
        copy[k] = vim.deepcopy(v)
      else
        copy[k] = v
      end
    end

    return copy
  end,

  deep_equal = function(a, b)
    if a == b then
      return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
      return false
    end
    for k, v in pairs(a) do
      if not vim.deep_equal(v, b[k]) then
        return false
      end
    end
    for k in pairs(b) do
      if a[k] == nil then
        return false
      end
    end
    return true
  end,

  --- Mock implementation of vim.diff using a simple LCS-based diff algorithm.
  --- Supports result_type = "indices" which returns a list of hunks.
  --- Each hunk is {start_a, count_a, start_b, count_b}.
  diff = function(old_text, new_text, opts)
    opts = opts or {}

    local function split_lines_diff(text)
      if text == "" then
        return {}
      end
      local lines = {}
      local start_pos = 1
      while true do
        local found = text:find("\n", start_pos, true)
        if not found then
          table.insert(lines, text:sub(start_pos))
          break
        end
        table.insert(lines, text:sub(start_pos, found - 1))
        start_pos = found + 1
      end
      -- Remove trailing empty line from final newline
      if #lines > 0 and lines[#lines] == "" then
        table.remove(lines)
      end
      return lines
    end

    if opts.result_type == "indices" then
      local old_lines = split_lines_diff(old_text or "")
      local new_lines = split_lines_diff(new_text or "")

      -- Simple LCS to compute hunks
      local m, n = #old_lines, #new_lines
      local dp = {}
      for i = 0, m do
        dp[i] = {}
        for j = 0, n do
          if i == 0 then
            dp[i][j] = 0
          elseif j == 0 then
            dp[i][j] = 0
          elseif old_lines[i] == new_lines[j] then
            dp[i][j] = dp[i - 1][j - 1] + 1
          else
            dp[i][j] = math.max(dp[i - 1][j], dp[i][j - 1])
          end
        end
      end

      -- Backtrack to find matching lines
      local match_old = {} -- match_old[i] = j means old line i matches new line j
      local i, j = m, n
      while i > 0 and j > 0 do
        if old_lines[i] == new_lines[j] then
          match_old[i] = j
          i = i - 1
          j = j - 1
        elseif dp[i - 1][j] >= dp[i][j - 1] then
          i = i - 1
        else
          j = j - 1
        end
      end

      -- Build hunks from the match information
      local hunks = {}
      local oi, ni = 1, 1
      while oi <= m or ni <= n do
        if oi <= m and match_old[oi] and match_old[oi] == ni then
          -- Lines match, advance both
          oi = oi + 1
          ni = ni + 1
        else
          -- Start of a hunk: collect consecutive non-matching lines
          local start_a = oi
          local start_b = ni
          while oi <= m and not match_old[oi] do
            oi = oi + 1
          end
          -- Advance new side to the match target (or end)
          local target_ni = (oi <= m and match_old[oi]) or (n + 1)
          while ni < target_ni and ni <= n do
            ni = ni + 1
          end
          local count_a = oi - start_a
          local count_b = ni - start_b
          if count_a > 0 or count_b > 0 then
            -- For pure insertions (count_a == 0), start_a should be the line
            -- *before* the insertion point (0 if inserting at the beginning).
            local hunk_start_a = start_a
            if count_a == 0 then
              hunk_start_a = start_a - 1
            end
            table.insert(hunks, { hunk_start_a, count_a, start_b, count_b })
          end
        end
      end

      return hunks
    end

    -- Default: return unified diff string (simplified)
    return ""
  end,

  tbl_deep_extend = function(behavior, ...)
    local result = {}
    local tables = { ... }

    for _, tbl in ipairs(tables) do
      for k, v in pairs(tbl) do
        if type(v) == "table" and type(result[k]) == "table" then
          result[k] = vim.tbl_deep_extend(behavior, result[k], v)
        else
          result[k] = v
        end
      end
    end

    return result
  end,

  inspect = function(obj) -- Keep the mock inspect for controlled output
    if type(obj) == "string" then
      return '"' .. obj .. '"'
    elseif type(obj) == "table" then
      local items = {}
      local is_array = true
      local i = 1
      for k, _ in pairs(obj) do
        if k ~= i then
          is_array = false
          break
        end
        i = i + 1
      end

      if is_array then
        for _, v_arr in ipairs(obj) do
          table.insert(items, vim.inspect(v_arr))
        end
        return "{" .. table.concat(items, ", ") .. "}" -- Lua tables are 1-indexed, show as {el1, el2}
      else -- map-like table
        for k_map, v_map in pairs(obj) do
          local key_str
          if type(k_map) == "string" then
            key_str = k_map
          else
            key_str = "[" .. vim.inspect(k_map) .. "]"
          end
          table.insert(items, key_str .. " = " .. vim.inspect(v_map))
        end
        return "{" .. table.concat(items, ", ") .. "}"
      end
    elseif type(obj) == "boolean" then
      return tostring(obj)
    elseif type(obj) == "number" then
      return tostring(obj)
    elseif obj == nil then
      return "nil"
    else
      return type(obj) .. ": " .. tostring(obj) -- Fallback for other types
    end
  end,

  --- Stub for the `vim.loop` module.
  --- Provides minimal implementations for TCP and timer functionalities
  --- required by some plugin tests.
  -- The command line at 80 columns with 'ruler' and 'showcmd' on. A longer message stops at "Press ENTER".
  v = { echospace = 68 },

  loop = {
    hrtime = function()
      return 0
    end,
    new_tcp = function()
      return {
        bind = function(self, host, port)
          return true
        end,
        listen = function(self, backlog, callback)
          return true
        end,
        accept = function(self, client)
          return true
        end,
        read_start = function(self, callback)
          self._read_cb = callback
          return true
        end,
        write = function(self, data, callback)
          if callback then
            callback()
          end
          return true
        end,
        get_write_queue_size = function(self)
          return 0
        end,
        close = function(self)
          return true
        end,
        is_closing = function(self)
          return false
        end,
      }
    end,
    new_timer = function()
      return {
        start = function(self, timeout, repeat_interval, callback)
          return true
        end,
        stop = function(self)
          return true
        end,
        close = function(self)
          return true
        end,
      }
    end,
    -- Check handles run a callback right after the poll phase of a loop iteration, and idle handles keep that poll from
    -- waiting. The mock never runs them.
    new_idle = function()
      return {
        start = function(self, callback)
          return true
        end,
        stop = function(self)
          return true
        end,
        close = function(self)
          return true
        end,
        is_closing = function(self)
          return false
        end,
      }
    end,
    new_check = function()
      return {
        start = function(self, callback)
          return true
        end,
        stop = function(self)
          return true
        end,
        close = function(self)
          return true
        end,
        is_closing = function(self)
          return false
        end,
      }
    end,
    now = function()
      return os.time() * 1000
    end,
    update_time = function() end,
    timer_stop = function(timer)
      return true
    end,
  },

  schedule = function(callback)
    callback()
  end,

  defer_fn = function(fn, timeout)
    -- For testing purposes, this mock executes the deferred function immediately
    -- instead of after a timeout.
    fn()
  end,

  notify = function(msg, level, opts)
    -- Store the last notification for test assertions.
    vim._last_notify = {
      msg = msg,
      level = level,
      opts = opts,
    }
    -- Return a mock notification ID, as some code might expect a return value.
    return 1
  end,

  log = {
    levels = {
      TRACE = 0,
      DEBUG = 1,
      ERROR = 2,
      WARN = 3,
      INFO = 4,
    },
    -- Provides log level constants, similar to `vim.log.levels`.
    -- The actual logging functions (trace, debug, etc.) are no-ops in this mock.
    -- These are primarily for `vim.notify` level compatibility if used.
    trace = function(...) end,
    debug = function(...) end,
    info = function(...) end,
    warn = function(...) end,
    error = function(...) end,
  },
}

-- Helper function to split lines
local function split_lines(str)
  local lines = {}
  for line in str:gmatch("([^\n]*)\n?") do
    table.insert(lines, line)
  end
  return lines
end

--- Internal helper functions for tests to manipulate the mock's state.
--- These are not part of the Neovim API but are useful for setting up
--- specific scenarios for testing plugins.
vim._mock = {
  add_buffer = function(bufnr, name, content, opts)
    vim._buffers[bufnr] = {
      name = name,
      lines = type(content) == "string" and split_lines(content) or content,
      options = opts or {},
      listed = true,
    }
  end,

  split_lines = split_lines,

  add_window = function(winid, bufnr, cursor)
    vim._windows[winid] = {
      buf = bufnr,
      cursor = cursor or { 1, 0 },
      width = 80,
    }
  end,

  reset = function()
    vim._buffers = {}
    vim._windows = {}
    vim._win_tab = {}
    vim._tab_windows = {}
    vim._next_winid = 1000
    vim._commands = {}
    vim._autocmds = {}
    vim._exec_autocmds = {}
    vim._vars = {}
    vim._options = {}
    vim._last_command = nil
    vim._last_echo = nil
    vim._last_error = nil
    vim._namespaces = {}
    vim._next_ns_id = 1
    vim._highlights = {}
    vim.env = {}
  end,
}

if _G.vim == nil then
  _G.vim = vim
end
vim._mock.add_buffer(1, "/home/user/project/test.lua", "local test = {}\nreturn test")
vim._mock.add_window(1000, 1, { 1, 0 })
vim._win_tab[1000] = 1
vim._tab_windows[1] = { 1000 }
vim._current_window = 1000

-- Global options table (minimal)
vim.o = setmetatable({ columns = 120, lines = 40, eventignore = "", fileformats = "unix,dos" }, {
  __index = function(_, k)
    return vim._options[k]
  end,
  __newindex = function(_, k, v)
    vim._options[k] = v
  end,
})

return vim
