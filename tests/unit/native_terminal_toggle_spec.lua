describe("claudecode.terminal.native toggle behavior", function()
  local native_provider
  local mock_vim
  local logger_spy

  -- Neovim reads /proc/<pid>/comm on Linux, and asks nvim_get_proc where /proc is missing (macOS, the BSDs). stub_proc picks
  -- the path, so a test does not depend on the host: `names` is false for no /proc, or a function(pid) that returns the name
  -- of a process (pid "self" or "1": Neovim) or nil for a process that is gone. It returns the function that undoes it.
  local function stub_proc(names, reads)
    local open = io.open
    rawset(io, "open", function(path, mode)
      local pid = type(path) == "string" and path:match("^/proc/([^/]+)/comm$")
      if not pid then
        return open(path, mode)
      end
      table.insert(reads, pid)
      local name = names and names(pid)
      if not name then
        return nil
      end
      return {
        read = function()
          return name
        end,
        close = function() end,
      }
    end)
    return function()
      rawset(io, "open", open)
    end
  end
  local restore_proc
  local proc_reads

  before_each(function()
    -- Clean up any loaded modules
    package.loaded["claudecode.terminal.native"] = nil
    package.loaded["claudecode.logger"] = nil

    -- Mock state for more realistic testing
    local mock_state = {
      buffers = {},
      windows = { [1] = { bufnr = 0 } },
      current_win = 1,
      next_bufnr = 1,
      next_winid = 1000,
      next_jobid = 10000,
      buffer_options = {},
      bufenter_autocmd = nil,
      running_jobs = {},
      pending_writes = {},
      exiting_jobs = {},
      autocmds = {},
      waited_ms = 0,
      now_ns = 0,
    }

    local function enter_buf(winid, bufnr)
      mock_state.windows[winid].bufnr = bufnr
      if mock_state.bufenter_autocmd then
        mock_state.bufenter_autocmd(winid, bufnr)
      end
    end

    local function window_count()
      local count = 0
      for _ in pairs(mock_state.windows) do
        count = count + 1
      end
      return count
    end

    local function new_buffer(listed)
      local bufnr = mock_state.next_bufnr
      mock_state.next_bufnr = mock_state.next_bufnr + 1
      mock_state.buffers[bufnr] = { name = "", options = { modified = false, buflisted = listed, channel = 0 } }
      return bufnr
    end

    -- Neovim does not run a handler that another handler adds while TermClose fires.
    function mock_state.fire_term_close(bufnr)
      for _, autocmd in ipairs({ unpack(mock_state.autocmds) }) do
        -- A buffer-local autocmd is gone once an earlier handler deleted its buffer.
        local applies = autocmd.buffer == nil or (autocmd.buffer == bufnr and mock_state.buffers[bufnr])
        if autocmd.event == "TermClose" and applies then
          autocmd.callback({ buf = bufnr })
        end
      end
    end

    -- Neovim fires TermClose and then calls on_exit, both while the buffer still exists.
    function mock_state.exit_job(bufnr)
      local buf = mock_state.buffers[bufnr]
      mock_state.running_jobs[buf.jobid] = nil
      mock_state.fire_term_close(bufnr)
      if buf.on_exit then
        buf.on_exit(buf.jobid, 0, "exit")
      end
    end

    -- Mock vim API with stateful behavior
    mock_vim = {
      env = {},
      api = {
        nvim_buf_is_valid = function(bufnr)
          return mock_state.buffers[bufnr] ~= nil
        end,
        nvim_win_is_valid = function(winid)
          return mock_state.windows[winid] ~= nil
        end,
        nvim_list_wins = function()
          local wins = {}
          for winid, _ in pairs(mock_state.windows) do
            table.insert(wins, winid)
          end
          return wins
        end,
        -- Neovim is process 1 and has its own name. The child of a job (40000 + the job id) is gone, unless a test sets
        -- mock_state.processes[pid]: a fork of Neovim has the name nvim until it runs exec. Like Neovim, it raises for a pid
        -- that is no number.
        nvim_get_proc = function(pid)
          if type(pid) ~= "number" then
            error("Invalid 'pid': Expected Lua number")
          end
          mock_state.proc_lookups = (mock_state.proc_lookups or 0) + 1
          if pid == 1 then
            return { name = "nvim", pid = 1, ppid = 0 }
          end
          return mock_state.processes and mock_state.processes[pid] or nil
        end,
        nvim_list_tabpages = function()
          return { 1 }
        end,
        nvim_win_get_config = function(winid)
          return { relative = mock_state.windows[winid].relative or "" }
        end,
        nvim_list_bufs = function()
          local bufs = {}
          for bufnr, _ in pairs(mock_state.buffers) do
            table.insert(bufs, bufnr)
          end
          return bufs
        end,
        nvim_buf_get_name = function(bufnr)
          local buf = mock_state.buffers[bufnr]
          return buf and buf.name or ""
        end,
        nvim_buf_get_option = function(bufnr, option)
          local buf = mock_state.buffers[bufnr]
          if buf and buf.options and buf.options[option] then
            return buf.options[option]
          end
          return ""
        end,
        nvim_buf_set_option = function(bufnr, option, value)
          local buf = mock_state.buffers[bufnr]
          if buf then
            buf.options = buf.options or {}
            buf.options[option] = value
            -- Track calls for verification
            mock_state.buffer_options[bufnr] = mock_state.buffer_options[bufnr] or {}
            mock_state.buffer_options[bufnr][option] = value
          end
        end,
        nvim_win_get_buf = function(winid)
          local win = mock_state.windows[winid]
          if not win then
            error("Invalid window id: " .. tostring(winid))
          end
          return win.bufnr
        end,
        nvim_win_close = function(winid, force)
          if type(winid) ~= "number" then
            error("Invalid 'win': Expected Lua number")
          end
          if not mock_state.windows[winid] then
            error("Invalid window id: " .. winid)
          end
          if window_count() == 1 then
            error("Vim:E444: Cannot close last window")
          end
          local closing_bufnr = mock_state.windows[winid].bufnr
          mock_state.windows[winid] = nil
          -- Closing the last window of a buffer ends it when its bufhidden is wipe or delete, and with 'nohidden' when it is
          -- not hide. A terminal buffer ends its job with it, and another buffer unloads.
          local closing = mock_state.buffers[closing_bufnr]
          local policy = closing and closing.options.bufhidden
          local ends_buffer = policy == "wipe" or policy == "delete"
          if closing and (ends_buffer or (mock_state.nohidden and policy ~= "hide")) then
            local shown = false
            for _, win in pairs(mock_state.windows) do
              shown = shown or win.bufnr == closing_bufnr
            end
            if not shown and (ends_buffer or closing.options.buftype == "terminal") then
              mock_vim.api.nvim_buf_delete(closing_bufnr, { force = true })
            elseif not shown then
              closing.unloaded = true
            end
          end
        end,
        nvim_buf_delete = function(bufnr, opts)
          local buf = mock_state.buffers[bufnr]
          if not buf then
            error("Invalid buffer id: " .. tostring(bufnr))
          end
          if mock_state.running_jobs[buf.jobid] and not (opts and opts.force) then
            error("Failed to unload buffer.")
          end
          if mock_state.pending_writes[buf.jobid] then
            error("Neovim hangs: terminal buffer deleted with a pending write (neovim/neovim#42508)")
          end
          for winid, win in pairs(mock_state.windows) do
            if win.bufnr == bufnr then
              -- Neovim keeps the last window and shows another buffer in it.
              if window_count() == 1 then
                win.bufnr = new_buffer(true)
              else
                mock_state.windows[winid] = nil
              end
            end
          end
          if buf.jobid then
            mock_state.running_jobs[buf.jobid] = nil
          end
          mock_state.buffers[bufnr] = nil
        end,
        nvim_create_autocmd = function(event, opts)
          table.insert(
            mock_state.autocmds,
            { event = event, buffer = opts.buffer, group = opts.group, callback = opts.callback }
          )
        end,
        -- Group names are global, so a reloaded module gets the same group back.
        nvim_create_augroup = function(name, opts)
          mock_state.augroups = mock_state.augroups or {}
          if not mock_state.augroups[name] then
            mock_state.next_augroup = (mock_state.next_augroup or 0) + 1
            mock_state.augroups[name] = mock_state.next_augroup
          end
          local group = mock_state.augroups[name]
          if opts and opts.clear then
            mock_vim.api.nvim_clear_autocmds({ group = group })
          end
          return group
        end,
        nvim_clear_autocmds = function(opts)
          local kept = {}
          for _, autocmd in ipairs(mock_state.autocmds) do
            local matches = (opts.group == nil or autocmd.group == opts.group)
              and (opts.buffer == nil or autocmd.buffer == opts.buffer)
              and (opts.event == nil or autocmd.event == opts.event)
            if not matches then
              table.insert(kept, autocmd)
            end
          end
          mock_state.autocmds = kept
        end,
        nvim_get_current_win = function()
          return mock_state.current_win
        end,
        nvim_get_current_buf = function()
          local current_win = mock_state.current_win
          local win = mock_state.windows[current_win]
          return win and win.bufnr or 0
        end,
        nvim_set_current_win = function(winid)
          if mock_state.windows[winid] then
            mock_state.current_win = winid
          end
        end,
        nvim_win_set_buf = function(winid, bufnr)
          if not mock_state.buffers[bufnr] then
            error("Invalid buffer id: " .. tostring(bufnr))
          end
          if mock_state.windows[winid] then
            enter_buf(winid, bufnr)
          end
        end,
        nvim_create_buf = function(listed, _scratch)
          local bufnr = new_buffer(listed)
          -- BufNew and BufAdd fire here, before the plugin has marked the buffer.
          if mock_state.bufnew_autocmd then
            mock_state.bufnew_autocmd(bufnr)
          end
          return bufnr
        end,
        -- Mirrors Neovim: a temporary window when no window shows bufnr, and a raised error comes back rewrapped.
        nvim_buf_call = function(bufnr, fn)
          if not mock_state.buffers[bufnr] then
            error("Invalid buffer id: " .. tostring(bufnr))
          end
          local loading = mock_state.buffers[bufnr]
          if loading.unloaded then
            -- Neovim loads an unloaded buffer again, and on 0.8 its term:// reader starts a second terminal in it.
            loading.unloaded = false
            local second_jobid = mock_state.next_jobid
            mock_state.next_jobid = second_jobid + 1
            mock_state.running_jobs[second_jobid] = true
          end
          local saved_win = mock_state.current_win
          local target_win = nil
          if mock_state.windows[saved_win] and mock_state.windows[saved_win].bufnr == bufnr then
            target_win = saved_win
          else
            for winid, win in pairs(mock_state.windows) do
              if win.bufnr == bufnr then
                target_win = winid
                break
              end
            end
          end
          local temp_win = nil
          if not target_win then
            temp_win = mock_state.next_winid
            mock_state.next_winid = mock_state.next_winid + 1
            mock_state.windows[temp_win] = { bufnr = bufnr }
            target_win = temp_win
          end
          mock_state.current_win = target_win
          local ok, result = pcall(fn)
          mock_state.current_win = saved_win
          if temp_win then
            mock_state.windows[temp_win] = nil
          end
          if not ok then
            error("Lua: " .. tostring(result) .. "\nstack traceback:\n\t[C]: in function 'nvim_buf_call'", 0)
          end
          return result
        end,
        nvim_win_set_height = function(winid, height)
          -- Mock window resizing
        end,
        nvim_win_set_width = function(winid, width)
          -- Mock window resizing
        end,
        nvim_win_call = function(winid, fn)
          -- Mock window-specific function execution
          return fn()
        end,
      },
      cmd = function(command)
        -- Handle vsplit and other commands
        if command:match("^topleft %d+vsplit") or command:match("^botright %d+vsplit") then
          -- Create new window
          local winid = mock_state.next_winid
          mock_state.next_winid = mock_state.next_winid + 1
          mock_state.windows[winid] = { bufnr = 0 }
          mock_state.current_win = winid
          -- WinLeave, WinNew and WinEnter fire here, before the plugin has a buffer for the terminal.
          if mock_state.vsplit_autocmd then
            mock_state.vsplit_autocmd(winid)
          end
        elseif command == "enew" then
          -- Create new buffer in current window
          local bufnr = mock_state.next_bufnr
          mock_state.next_bufnr = mock_state.next_bufnr + 1
          mock_state.buffers[bufnr] = { name = "", options = { modified = false, buflisted = true } }
          if mock_state.windows[mock_state.current_win] then
            enter_buf(mock_state.current_win, bufnr)
          end
        end
      end,
      loop = {
        hrtime = function()
          return mock_state.now_ns
        end,
      },
      o = {
        columns = 120,
        lines = 40,
      },
      keymap = {
        set = function() end,
      },
      fn = {
        maparg = function()
          return {}
        end,
        termopen = function(cmd, opts)
          local jobid = mock_state.next_jobid
          mock_state.next_jobid = mock_state.next_jobid + 1

          local win = mock_state.windows[mock_state.current_win]
          local buf = win and mock_state.buffers[win.bufnr]
          assert(buf, "termopen needs a current buffer")
          buf.name = "term://claude"
          buf.options.buftype = "terminal"
          buf.options.channel = jobid
          buf.vars = buf.vars or {}
          buf.vars.terminal_job_id = jobid
          buf.jobid = jobid
          buf.on_exit = opts.on_exit
          mock_state.running_jobs[jobid] = true

          -- TermOpen fires before termopen returns. Autocmds do not nest, so a nested termopen fires none.
          if not mock_state.in_term_open then
            mock_state.in_term_open = true
            for _, autocmd in ipairs({ unpack(mock_state.autocmds) }) do
              if autocmd.event == "TermOpen" then
                autocmd.callback({ buf = win.bufnr })
              end
            end
            mock_state.in_term_open = false
          end

          return jobid
        end,
        chansend = function(id, data)
          mock_state.pending_writes[id] = true
          return #data
        end,
        jobstop = function(id)
          if not mock_state.running_jobs[id] then
            return 0
          end
          mock_state.running_jobs[id] = nil
          table.insert(mock_state.exiting_jobs, id)
          return 1
        end,
        getpid = function()
          return 1
        end,
        -- Neovim raises E900 for a job that exited or that jobstop already stopped.
        jobpid = function(id)
          if not mock_state.running_jobs[id] then
            error("Vim:E900: Invalid channel id")
          end
          return 40000 + id
        end,
      },
      -- A stopped job exits only when the event loop runs. Its pending writes end first, then TermClose fires.
      -- A condition that stays false blocks for the whole timeout.
      wait = function(timeout, condition)
        for _, id in ipairs(mock_state.exiting_jobs) do
          mock_state.pending_writes[id] = nil
          local exited = {}
          for bufnr, buf in pairs(mock_state.buffers) do
            if buf.jobid == id then
              table.insert(exited, bufnr)
            end
          end
          for _, bufnr in ipairs(exited) do
            mock_state.exit_job(bufnr)
          end
        end
        mock_state.exiting_jobs = {}
        local met = condition()
        if not met then
          mock_state.waited_ms = mock_state.waited_ms + timeout
        end
        return met
      end,
      schedule = function(callback)
        callback() -- Execute immediately in tests
      end,
      b = setmetatable({}, {
        __index = function(_, bufnr)
          local buf = mock_state.buffers[bufnr]
          if not buf then
            error("Invalid buffer id: " .. tostring(bufnr))
          end
          return setmetatable({}, {
            __index = function(_, name)
              return buf.vars and buf.vars[name]
            end,
            __newindex = function(_, name, value)
              buf.vars = buf.vars or {}
              buf.vars[name] = value
            end,
          })
        end,
      }),
      bo = setmetatable({}, {
        __index = function(_, bufnr)
          return setmetatable({}, {
            __newindex = function(_, option, value)
              -- Mock buffer option setting
              local buf = mock_state.buffers[bufnr]
              if buf then
                buf.options = buf.options or {}
                local before = buf.options[option]
                buf.options[option] = value
                -- OptionSet fires when the value changes, inside the write.
                if option == "bufhidden" and before ~= value and mock_state.bufhidden_autocmd then
                  mock_state.bufhidden_autocmd(bufnr, value)
                end
              end
            end,
            __index = function(_, option)
              local buf = mock_state.buffers[bufnr]
              local value = buf and buf.options and buf.options[option]
              if value == nil then
                return ""
              end
              return value
            end,
          })
        end,
      }),
    }
    _G.vim = mock_vim
    -- No /proc by default: a close asks nvim_get_proc, whose mock finds no child.
    proc_reads = {}
    restore_proc = stub_proc(false, proc_reads)

    -- Mock logger
    logger_spy = {
      debug = function(module, message, ...)
        -- Track debug calls for verification
      end,
      error = function(module, message, ...)
        -- Track error calls
      end,
    }
    package.loaded["claudecode.logger"] = logger_spy

    -- Load the native provider
    native_provider = require("claudecode.terminal.native")
    require("tests.helpers.plain_placement").install()
    native_provider.setup({})

    -- Helper function to get mock state for verification
    _G.get_mock_state = function()
      return mock_state
    end
  end)

  after_each(function()
    require("tests.helpers.plain_placement").restore()
    restore_proc()
    _G.vim = nil
    package.loaded["claudecode.terminal.native"] = nil
    package.loaded["claudecode.logger"] = nil
  end)

  describe("toggle with no existing terminal", function()
    it("should create a new terminal when none exists", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Mock termopen to succeed
      mock_vim.fn.termopen = function(cmd, opts)
        assert.are.equal(cmd_string, cmd[1])
        assert.are.same(env_table, opts.env)
        return 12345 -- Valid job ID
      end

      native_provider.toggle(cmd_string, env_table, config)

      -- Should have created terminal and have active buffer
      assert.is_not_nil(native_provider.get_active_bufnr())
    end)

    it("hides an inherited $TMUX from Claude", function()
      mock_vim.env.TMUX = "/tmp/tmux-1000/default,1,0"
      mock_vim.tbl_extend = function(_, env_table, extra)
        return { TEST = env_table.TEST, TMUX = env_table.TMUX or extra.TMUX }
      end
      local job_env
      mock_vim.fn.termopen = function(_, opts)
        job_env = opts.env
        return 12345
      end

      native_provider.open("claude", { TEST = "value" }, { split_side = "right", split_width_percentage = 0.3 })

      assert.are.same({ TEST = "value", TMUX = "" }, job_env)
    end)

    it("should set filetype to claudecode on the terminal buffer", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      native_provider.open(cmd_string, env_table, config)

      local bufnr = native_provider.get_active_bufnr()
      assert.is_not_nil(bufnr)

      local mock_state = _G.get_mock_state()
      assert.are.equal("claudecode", mock_state.buffers[bufnr].options.filetype)
    end)
  end)

  describe("Ctrl-Z in terminal mode (#194)", function()
    local keymap_calls

    before_each(function()
      keymap_calls = {}
      local mock_state = _G.get_mock_state()
      mock_vim.keymap.set = function(mode, lhs, rhs, opts)
        table.insert(keymap_calls, {
          mode = mode,
          lhs = lhs,
          rhs = rhs,
          opts = opts,
          filetype_then = mock_state.buffers[opts.buffer].options.filetype,
        })
      end
      mock_vim.fn.termopen = function()
        return 12345
      end
    end)

    local config = { split_side = "right", split_width_percentage = 0.3 }

    it("maps <C-z> to :suspend on the Claude terminal buffer and on no other buffer", function()
      native_provider.open("claude", {}, config, true)

      local bufnr = native_provider.get_active_bufnr()
      assert.are.equal(1, #keymap_calls)
      assert.are.equal("t", keymap_calls[1].mode)
      assert.are.equal("<C-z>", keymap_calls[1].lhs)
      assert.are.equal("<Cmd>suspend<CR>", keymap_calls[1].rhs)
      assert.are.equal(bufnr, keymap_calls[1].opts.buffer)
    end)

    it("maps it before the filetype is set, so a FileType claudecode autocmd sees the mapping", function()
      native_provider.open("claude", {}, config, true)

      assert.are.equal(1, #keymap_calls)
      assert.is_nil(keymap_calls[1].filetype_then)
      local mock_state = _G.get_mock_state()
      assert.are.equal("claudecode", mock_state.buffers[native_provider.get_active_bufnr()].options.filetype)
    end)

    it("maps the buffer once: opening again, hiding and showing it add no mapping", function()
      native_provider.open("claude", {}, config, true)
      native_provider.open("claude", {}, config, true)
      native_provider.simple_toggle("claude", {}, config)
      native_provider.simple_toggle("claude", {}, config)
      native_provider.focus_toggle("claude", {}, config)

      assert.are.equal(1, #keymap_calls)
    end)

    it("maps no buffer when termopen fails", function()
      local mock_state = _G.get_mock_state()
      mock_state.windows[1] = { bufnr = 0 }
      mock_state.current_win = 1
      mock_vim.api.nvim_buf_delete = function(bufnr)
        mock_state.buffers[bufnr] = nil
      end
      mock_vim.notify = function() end
      mock_vim.log = { levels = { ERROR = 4 } }
      mock_vim.fn.termopen = function()
        return -1
      end

      native_provider.open("claude", {}, config, true)

      assert.are.equal(0, #keymap_calls)
    end)
  end)

  describe("terminal buffer filetype", function()
    -- Records every write of 'filetype' through vim.bo, so a test can count them even when the buffer is deleted later.
    local function record_filetype_writes()
      local writes = {}
      local inner = mock_vim.bo
      mock_vim.bo = setmetatable({}, {
        __index = function(_, bufnr)
          local buffer_options = inner[bufnr]
          return setmetatable({}, {
            __index = function(_, option)
              return buffer_options[option]
            end,
            __newindex = function(_, option, value)
              if option == "filetype" then
                table.insert(writes, { bufnr = bufnr, value = value })
              end
              buffer_options[option] = value
            end,
          })
        end,
      })
      return writes
    end

    it("sets claudecode once, on the buffer that runs the job", function()
      local writes = record_filetype_writes()
      mock_vim.fn.termopen = function()
        return 12345
      end

      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      assert.are.same({ { bufnr = native_provider.get_active_bufnr(), value = "claudecode" } }, writes)
    end)

    it("sets no filetype when termopen fails", function()
      local mock_state = _G.get_mock_state()
      mock_state.windows[1] = { bufnr = 0 }
      mock_state.current_win = 1
      mock_vim.api.nvim_buf_delete = function(bufnr)
        mock_state.buffers[bufnr] = nil
      end
      mock_vim.notify = function() end
      mock_vim.log = { levels = { ERROR = 4 } }
      local writes = record_filetype_writes()
      mock_vim.fn.termopen = function()
        return -1
      end

      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      assert.is_nil(native_provider.get_active_bufnr())
      assert.are.same({}, writes)
    end)

    it("does not set it again when a hidden terminal is shown", function()
      local config = { split_side = "right", split_width_percentage = 0.3 }
      local writes = record_filetype_writes()
      mock_vim.fn.termopen = function()
        return 12345
      end
      native_provider.open("claude", {}, config)
      assert.are.equal(1, #writes)

      -- Hide the terminal: the buffer stays, no window shows it.
      mock_vim.api.nvim_list_wins = function()
        return { 1, 3 }
      end
      mock_vim.api.nvim_win_get_buf = function()
        return 50
      end
      mock_vim.api.nvim_get_current_win = function()
        return 4
      end
      native_provider.toggle("claude", {}, config)

      assert.are.equal(1, #writes)
    end)
  end)

  describe("termopen success", function()
    it("runs Claude in a listed terminal buffer shown in the split and closes it on exit", function()
      local mock_state = _G.get_mock_state()
      mock_state.windows[1] = { bufnr = 0 }
      mock_state.current_win = 1

      native_provider.open(
        "claude",
        {},
        { split_side = "right", split_width_percentage = 0.3, auto_close = true },
        true
      )

      local active = native_provider.get_active_bufnr()
      local buf = mock_state.buffers[active]
      assert.are.equal("terminal", buf.options.buftype)
      assert.are.equal("hide", buf.options.bufhidden)
      assert.is_true(buf.options.buflisted)
      local split = mock_state.current_win
      assert.are_not.equal(1, split)
      assert.are.equal(active, mock_state.windows[split].bufnr)

      buf.on_exit(buf.jobid, 0, "exit")

      assert.is_nil(native_provider.get_active_bufnr())
      assert.is_nil(mock_state.windows[split])
    end)
  end)

  describe("termopen failure", function()
    local e475 = "Vim:E475: Invalid value for argument cmd: 'claude' is not executable"
    local failures = {
      {
        name = "returns 0",
        termopen = function()
          return 0
        end,
        message = "Failed to open native terminal.",
      },
      {
        name = "returns -1",
        termopen = function()
          return -1
        end,
        message = "Failed to open native terminal.",
      },
      {
        name = "raises E475 for a command that is not executable",
        termopen = function()
          error(e475, 0)
        end,
        message = "Failed to open native terminal. " .. e475,
      },
    }
    local entries = {
      {
        "open",
        function(config)
          native_provider.open("claude", {}, config, true)
        end,
      },
      {
        "simple_toggle",
        function(config)
          native_provider.simple_toggle("claude", {}, config)
        end,
      },
      {
        "focus_toggle",
        function(config)
          native_provider.focus_toggle("claude", {}, config)
        end,
      },
    }
    for _, failure in ipairs(failures) do
      for _, entry in ipairs(entries) do
        local entry_name, start = entry[1], entry[2]
        it(
          "closes the split, deletes its buffer, and sends one notice when termopen "
            .. failure.name
            .. " ("
            .. entry_name
            .. ")",
          function()
            local mock_state = _G.get_mock_state()
            mock_state.windows[1] = { bufnr = 0 }
            mock_state.current_win = 1
            mock_vim.api.nvim_buf_delete = function(bufnr)
              mock_state.buffers[bufnr] = nil
            end
            local notified = {}
            mock_vim.notify = function(msg, level)
              table.insert(notified, { msg = msg, level = level })
            end
            mock_vim.log = { levels = { ERROR = 4 } }
            mock_vim.fn.termopen = failure.termopen

            start({ split_side = "right", split_width_percentage = 0.3 })

            assert.is_nil(native_provider.get_active_bufnr())
            assert.are.equal(1, mock_state.current_win)
            local open_windows = {}
            for winid in pairs(mock_state.windows) do
              table.insert(open_windows, winid)
            end
            assert.are.same({ 1 }, open_windows)
            assert.are.same({}, mock_state.buffers)
            assert.are.same({ { msg = failure.message, level = 4 } }, notified)
          end
        )
      end
    end
  end)

  describe("an autocmd swaps another plugin's empty buffer into the new split", function()
    local plugin_bufnr = 99
    local plugin_buffer
    local mock_state

    before_each(function()
      mock_state = _G.get_mock_state()
      mock_state.windows[1] = { bufnr = 0 }
      mock_state.current_win = 1
      plugin_buffer = { name = "", options = { modified = false, buftype = "nofile" } }
      mock_state.buffers[plugin_bufnr] = plugin_buffer
      local swapped = false
      mock_state.bufenter_autocmd = function(winid, bufnr)
        if not swapped and winid ~= 1 and bufnr ~= plugin_bufnr then
          swapped = true
          mock_state.windows[winid].bufnr = plugin_bufnr
        end
      end
      mock_vim.api.nvim_buf_delete = function(bufnr)
        mock_state.buffers[bufnr] = nil
      end
      mock_vim.notify = function() end
      mock_vim.log = { levels = { ERROR = 4 } }
    end)

    it("keeps that buffer and deletes only its own when termopen fails", function()
      mock_vim.fn.termopen = function()
        error("Vim:E475: Invalid value for argument cmd: 'claude' is not executable", 0)
      end

      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      assert.are.same({ [plugin_bufnr] = plugin_buffer }, mock_state.buffers)
      assert.are.same({ name = "", options = { modified = false, buftype = "nofile" } }, plugin_buffer)
    end)

    it("closes the split and sends one notice when the autocmd also wipes its buffer", function()
      mock_state.bufenter_autocmd = function(winid, bufnr)
        if winid ~= 1 and bufnr ~= plugin_bufnr then
          mock_state.windows[winid].bufnr = plugin_bufnr
          mock_state.buffers[bufnr] = nil
        end
      end
      local notified = {}
      mock_vim.notify = function(msg, level)
        table.insert(notified, { msg = msg, level = level })
      end

      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      assert.is_nil(native_provider.get_active_bufnr())
      assert.are.equal(1, mock_state.current_win)
      local open_windows = {}
      for winid in pairs(mock_state.windows) do
        table.insert(open_windows, winid)
      end
      assert.are.same({ 1 }, open_windows)
      assert.are.same({ [plugin_bufnr] = plugin_buffer }, mock_state.buffers)
      assert.are.same({
        { msg = "Failed to open native terminal. Its buffer was deleted before termopen ran.", level = 4 },
      }, notified)
    end)

    it("runs Claude in its own buffer and shows it in the split when termopen succeeds", function()
      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      local active = native_provider.get_active_bufnr()
      assert.are_not.equal(plugin_bufnr, active)
      assert.are.equal("terminal", mock_state.buffers[active].options.buftype)
      assert.are.equal(active, mock_state.windows[mock_state.current_win].bufnr)
      assert.are.same({ name = "", options = { modified = false, buftype = "nofile" } }, plugin_buffer)
    end)
  end)

  describe("a TermOpen autocmd wipes the new terminal buffer", function()
    local plugin_bufnr = 99
    local mock_state
    local notified

    local function on_termopen(autocmd)
      local termopen = mock_vim.fn.termopen
      mock_vim.fn.termopen = function(cmd, opts)
        local job = termopen(cmd, opts)
        autocmd(mock_vim.api.nvim_get_current_buf())
        return job
      end
    end

    -- Mirrors :bwipeout! on a terminal buffer, which also stops its job and closes the windows that show it.
    local function wipe(bufnr)
      mock_vim.api.nvim_buf_delete(bufnr, { force = true })
    end

    before_each(function()
      mock_state = _G.get_mock_state()
      mock_state.windows[1] = { bufnr = 0 }
      mock_state.current_win = 1
      notified = {}
      mock_vim.notify = function(msg, level)
        table.insert(notified, { msg = msg, level = level })
      end
      mock_vim.log = { levels = { ERROR = 4 } }
    end)

    local function assert_clean_failure()
      assert.is_nil(native_provider.get_active_bufnr())
      assert.are.equal(1, mock_state.current_win)
      local open_windows = {}
      for winid in pairs(mock_state.windows) do
        table.insert(open_windows, winid)
      end
      assert.are.same({ 1 }, open_windows)
      assert.are.same({}, mock_state.running_jobs)
      assert.are.same({
        { msg = "Failed to open native terminal. Its buffer was deleted after termopen started.", level = 4 },
      }, notified)
    end

    it("restores the original window and sends one notice when the wipe also closed the split", function()
      on_termopen(wipe)

      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      assert_clean_failure()
      assert.are.same({}, mock_state.buffers)
    end)

    it("closes the split and keeps the buffer the autocmd swapped in", function()
      local plugin_buffer = { name = "", options = { modified = false, buftype = "nofile" } }
      mock_state.buffers[plugin_bufnr] = plugin_buffer
      on_termopen(function(bufnr)
        mock_state.windows[mock_state.current_win].bufnr = plugin_bufnr
        wipe(bufnr)
      end)

      native_provider.open("claude", {}, { split_side = "right", split_width_percentage = 0.3 }, true)

      assert_clean_failure()
      assert.are.same({ [plugin_bufnr] = plugin_buffer }, mock_state.buffers)
    end)
  end)

  describe("toggle with existing hidden terminal", function()
    it("should show hidden terminal instead of creating new one", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- First create a terminal
      mock_vim.fn.termopen = function(cmd, opts)
        return 12345 -- Valid job ID
      end
      native_provider.open(cmd_string, env_table, config)

      local initial_bufnr = native_provider.get_active_bufnr()
      assert.is_not_nil(initial_bufnr)

      -- Simulate hiding the terminal (buffer exists but no window shows it)
      mock_vim.api.nvim_list_wins = function()
        return { 1, 3 } -- Window 2 (which had our buffer) is gone
      end
      mock_vim.api.nvim_win_get_buf = function(winid)
        return 50 -- Other windows have different buffers
      end

      -- Mock window creation for showing hidden terminal
      local vsplit_called = false
      local original_cmd = mock_vim.cmd
      mock_vim.cmd = function(command)
        if command:match("vsplit") then
          vsplit_called = true
        end
        original_cmd(command)
      end

      mock_vim.api.nvim_get_current_win = function()
        return 4 -- New window created
      end

      -- Toggle should show the hidden terminal
      native_provider.toggle(cmd_string, env_table, config)

      -- Should not have created a new buffer/job, just shown existing one
      assert.are.equal(initial_bufnr, native_provider.get_active_bufnr())
      assert.is_true(vsplit_called)
    end)
  end)

  describe("toggle with visible terminal", function()
    it("should hide terminal when toggling from inside it and set bufhidden=hide", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Create a terminal by opening it
      native_provider.open(cmd_string, env_table, config)
      local initial_bufnr = native_provider.get_active_bufnr()
      assert.is_not_nil(initial_bufnr)

      local mock_state = _G.get_mock_state()

      -- Verify initial state - buffer should exist and have a window
      assert.is_not_nil(mock_state.buffers[initial_bufnr])
      assert.are.equal("hide", mock_state.buffers[initial_bufnr].options.bufhidden)

      -- Find the window that contains our terminal buffer
      local terminal_winid = nil
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr == initial_bufnr then
          terminal_winid = winid
          break
        end
      end
      assert.is_not_nil(terminal_winid)

      -- Mock that we're currently in the terminal window
      mock_state.current_win = terminal_winid

      -- Toggle should hide the terminal
      native_provider.toggle(cmd_string, env_table, config)

      -- Verify the critical behavior:
      -- 1. Buffer should still exist and be valid
      assert.are.equal(initial_bufnr, native_provider.get_active_bufnr())
      assert.is_not_nil(mock_state.buffers[initial_bufnr])

      -- 2. Window should be closed/invalid
      assert.is_nil(mock_state.windows[terminal_winid])
    end)

    it("should focus terminal when focus toggling from outside it", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Create a terminal
      native_provider.open(cmd_string, env_table, config)
      local initial_bufnr = native_provider.get_active_bufnr()
      local mock_state = _G.get_mock_state()

      -- Find the terminal window that was created
      local terminal_winid = nil
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr == initial_bufnr then
          terminal_winid = winid
          break
        end
      end
      assert.is_not_nil(terminal_winid)

      -- Mock that we're NOT in the terminal window (simulate being in a different window)
      mock_state.current_win = 1 -- Some other window

      local set_current_win_called = false
      local focused_winid = nil
      local original_set_current_win = mock_vim.api.nvim_set_current_win
      mock_vim.api.nvim_set_current_win = function(winid)
        set_current_win_called = true
        focused_winid = winid
        return original_set_current_win(winid)
      end

      -- Focus toggle should focus the terminal
      native_provider.focus_toggle(cmd_string, env_table, config)

      -- Should have focused the terminal window
      assert.is_true(set_current_win_called)
      assert.are.equal(terminal_winid, focused_winid)
      assert.are.equal(initial_bufnr, native_provider.get_active_bufnr())
    end)
  end)

  -- A job that was just started can still be a fork of Neovim: its child has not run exec yet. A jobstop then ends Neovim
  -- with SIGHUP, or the buffer delete after it hangs. So a close of a young job waits until the child has the name of its
  -- command. The names come from /proc/<pid>/comm, or from nvim_get_proc where /proc is missing, and a close goes on to
  -- jobstop when they cannot be read.
  describe("close of a job that was just started", function()
    local config = { split_side = "right", split_width_percentage = 0.3 }
    local mock_state
    local child
    local events
    local waits

    -- /proc has the names: Neovim is "nvim", and the child is the value of child_name() until it is gone (nil).
    local function use_proc(child_name)
      restore_proc()
      restore_proc = stub_proc(function(pid)
        if pid == "self" or pid == "1" then
          return "nvim"
        end
        if pid == tostring(child) then
          return child_name()
        end
      end, proc_reads)
    end

    before_each(function()
      mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config, true)
      local active = native_provider.get_active_bufnr()
      child = 40000 + mock_state.buffers[active].jobid
      mock_state.processes = { [child] = { name = "nvim", pid = child } }
      events = {}
      waits = {}
      local jobstop = mock_vim.fn.jobstop
      mock_vim.fn.jobstop = function(id)
        table.insert(events, "jobstop")
        return jobstop(id)
      end
    end)

    -- Replaces vim.wait: the first look at the child runs `condition`, the child runs exec on the third look.
    local function child_runs_exec_on_the_third_look(set_name_after_exec, looks)
      local wait = mock_vim.wait
      mock_vim.wait = function(timeout, condition, interval)
        table.insert(waits, timeout)
        if #waits == 1 then
          for _ = 1, 2 do
            table.insert(looks, condition())
          end
          table.insert(events, "exec")
          set_name_after_exec()
          table.insert(looks, condition())
          return looks[#looks]
        end
        return wait(timeout, condition, interval)
      end
    end

    it("should stop the job only after the child ran exec (names from /proc)", function()
      local name = "nvim"
      use_proc(function()
        return name
      end)
      local looks = {}
      child_runs_exec_on_the_third_look(function()
        name = "sh"
      end, looks)

      native_provider.close()

      assert.are.same({ "exec", "jobstop" }, events)
      assert.are.same({ false, false, true }, looks)
      assert.are.equal(0, mock_state.proc_lookups or 0, "nvim_get_proc stays unused where /proc exists")
      assert.is_nil(next(mock_state.running_jobs))
    end)

    it("should stop the job only after the child ran exec (names from nvim_get_proc)", function()
      local looks = {}
      child_runs_exec_on_the_third_look(function()
        mock_state.processes[child].name = "sh"
      end, looks)

      native_provider.close()

      assert.are.same({ "exec", "jobstop" }, events)
      assert.are.same({ false, false, true }, looks)
      assert.is_nil(next(mock_state.running_jobs))
    end)

    it("should wait at most 1 s, and stop the job when the child never runs exec", function()
      use_proc(function()
        return "nvim"
      end)
      local wait = mock_vim.wait
      mock_vim.wait = function(timeout, condition, interval)
        table.insert(waits, timeout)
        if #waits == 1 then
          table.insert(events, "wait ran out")
          return false
        end
        return wait(timeout, condition, interval)
      end

      native_provider.close()

      assert.are.equal(1000, waits[1])
      assert.are.same({ "wait ran out", "jobstop" }, events)
      assert.is_nil(next(mock_state.running_jobs))
    end)

    it("should stop the job without a wait when no name can be read (no /proc, and ps is missing)", function()
      mock_vim.api.nvim_get_proc = function()
        error("Vim:E5108: Error executing lua: 'ps' is not executable")
      end
      local wait = mock_vim.wait
      mock_vim.wait = function(timeout, condition, interval)
        table.insert(waits, timeout)
        return wait(timeout, condition, interval)
      end

      assert.has_no.errors(function()
        native_provider.close()
      end)

      assert.are.same({ "jobstop" }, events)
      assert.are.equal(1, #waits, "only the wait for the exit of the job")
      assert.is_nil(next(mock_state.running_jobs))
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    it("should look at no process when the job already exited (a close from a TermClose autocmd)", function()
      local active = native_provider.get_active_bufnr()
      local jobid = mock_state.buffers[active].jobid
      local closed
      mock_vim.api.nvim_create_autocmd("TermClose", {
        buffer = active,
        callback = function()
          closed = pcall(native_provider.close)
        end,
      })
      -- The job exited and TermClose fires, before the cleanup that on_exit schedules has run. jobpid raises for it.
      mock_state.running_jobs[jobid] = nil
      mock_state.fire_term_close(active)

      assert.is_true(closed)
      assert.are.same({}, proc_reads)
      assert.are.equal(0, mock_state.proc_lookups or 0)
    end)

    it("should look at no process when the job is older than 10 s", function()
      use_proc(function()
        return "nvim"
      end)
      mock_state.now_ns = 11 * 1e9

      native_provider.close()

      assert.are.same({}, proc_reads)
      assert.are.same({ "jobstop" }, events)
      assert.is_nil(next(mock_state.running_jobs))
    end)
  end)

  describe("close vs toggle behavior", function()
    local config = { split_side = "right", split_width_percentage = 0.3 }

    local function windows_showing(bufnr)
      local count = 0
      for _, win in pairs(_G.get_mock_state().windows) do
        if win.bufnr == bufnr then
          count = count + 1
        end
      end
      return count
    end

    it("should preserve process on toggle but kill on close", function()
      local mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config)
      local terminal_bufnr = native_provider.get_active_bufnr()
      local terminal_jobid = mock_state.buffers[terminal_bufnr].jobid

      native_provider.toggle("claude", {}, config)
      assert.are.equal(0, windows_showing(terminal_bufnr))
      assert.is_true(mock_state.running_jobs[terminal_jobid])

      native_provider.close()
      assert.is_nil(mock_state.running_jobs[terminal_jobid])
      assert.is_nil(mock_state.buffers[terminal_bufnr])
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    it("should kill the process and close its window when closing a visible terminal", function()
      local mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config)
      local terminal_bufnr = native_provider.get_active_bufnr()
      local terminal_jobid = mock_state.buffers[terminal_bufnr].jobid
      assert.are.equal(1, windows_showing(terminal_bufnr))

      native_provider.close()
      assert.is_nil(mock_state.running_jobs[terminal_jobid])
      assert.is_nil(mock_state.buffers[terminal_bufnr])
      assert.are.equal(0, windows_showing(terminal_bufnr))
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    it("should not delete the buffer while text sent to the process is still pending", function()
      local mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config)
      local terminal_bufnr = native_provider.get_active_bufnr()
      local terminal_jobid = mock_state.buffers[terminal_bufnr].jobid

      mock_vim.fn.chansend(terminal_jobid, "hello")
      native_provider.close()
      assert.is_nil(mock_state.running_jobs[terminal_jobid])
      assert.is_nil(mock_state.buffers[terminal_bufnr])
      assert.are.equal(0, windows_showing(terminal_bufnr))
    end)

    it("should close cleanly when a user TermClose autocmd already deleted the buffer", function()
      local mock_state = _G.get_mock_state()
      mock_vim.api.nvim_create_autocmd("TermClose", {
        callback = function(args)
          mock_vim.api.nvim_buf_delete(args.buf, { force = true })
        end,
      })
      native_provider.open("claude", {}, config)
      local terminal_bufnr = native_provider.get_active_bufnr()
      local terminal_jobid = mock_state.buffers[terminal_bufnr].jobid

      native_provider.close()
      assert.is_nil(mock_state.running_jobs[terminal_jobid])
      assert.is_nil(mock_state.buffers[terminal_bufnr])
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    it("should close without waiting when a TermClose autocmd calls it after the job exited", function()
      local mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config)
      local terminal_bufnr = native_provider.get_active_bufnr()
      local terminal_jobid = mock_state.buffers[terminal_bufnr].jobid
      mock_vim.api.nvim_create_autocmd("TermClose", {
        callback = function()
          native_provider.close()
        end,
      })

      mock_state.exit_job(terminal_bufnr)

      assert.are.equal(0, mock_state.waited_ms)
      assert.is_nil(mock_state.running_jobs[terminal_jobid])
      assert.is_nil(mock_state.buffers[terminal_bufnr])
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    it("should start a new terminal when an open scheduled before close runs during the close wait", function()
      local mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config)
      local closing_bufnr = native_provider.get_active_bufnr()
      local closing_jobid = mock_state.buffers[closing_bufnr].jobid
      -- vim.wait runs the event loop, so a callback scheduled before close runs while close waits.
      local scheduled = {}
      mock_vim.schedule = function(callback)
        table.insert(scheduled, callback)
      end
      local wait = mock_vim.wait
      mock_vim.wait = function(...)
        local callbacks = scheduled
        scheduled = {}
        for _, callback in ipairs(callbacks) do
          callback()
        end
        return wait(...)
      end

      mock_vim.schedule(function()
        native_provider.open("claude", {}, config)
      end)
      native_provider.close()

      assert.is_nil(mock_state.buffers[closing_bufnr])
      assert.is_nil(mock_state.running_jobs[closing_jobid])
      local active = native_provider.get_active_bufnr()
      assert.is_not_nil(active)
      assert.are.equal(1, windows_showing(active))
      assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
    end)

    local entries = {
      {
        "open",
        function()
          native_provider.open("claude", {}, config)
        end,
      },
      {
        "simple_toggle",
        function()
          native_provider.simple_toggle("claude", {}, config)
        end,
      },
      {
        "focus_toggle",
        function()
          native_provider.focus_toggle("claude", {}, config)
        end,
      },
    }
    for _, entry in ipairs(entries) do
      local entry_name, start = entry[1], entry[2]
      it("should not adopt an unrelated terminal whose name contains claude (" .. entry_name .. ")", function()
        local mock_state = _G.get_mock_state()
        local shell_bufnr, shell_winid, shell_jobid = 50, 500, 5000
        mock_state.buffers[shell_bufnr] = {
          name = "term://~/src/claudecode.nvim//4242:/bin/zsh",
          options = { buftype = "terminal" },
          vars = { terminal_job_id = shell_jobid },
          jobid = shell_jobid,
        }
        mock_state.windows[shell_winid] = { bufnr = shell_bufnr }
        mock_state.running_jobs[shell_jobid] = true

        start()
        local active = native_provider.get_active_bufnr()
        assert.are_not.equal(shell_bufnr, active)
        assert.are.equal(1, windows_showing(active))

        native_provider.close()
        assert.is_true(mock_state.running_jobs[shell_jobid])
        assert.are.equal(1, windows_showing(shell_bufnr))
        assert.is_nil(native_provider.get_active_bufnr())
      end)
    end

    it("should not start a second terminal when a TermOpen autocmd calls open", function()
      local mock_state = _G.get_mock_state()
      mock_vim.api.nvim_create_autocmd("TermOpen", {
        callback = function()
          native_provider.open("claude", {}, config)
        end,
      })

      native_provider.open("claude", {}, config)

      local running = {}
      for id in pairs(mock_state.running_jobs) do
        table.insert(running, id)
      end
      assert.are.equal(1, #running)
      assert.are.equal(running[1], mock_state.buffers[native_provider.get_active_bufnr()].jobid)
    end)

    it("should start a new terminal instead of adopting one whose job exited", function()
      local mock_state = _G.get_mock_state()
      local keep_open = { split_side = "right", split_width_percentage = 0.3, auto_close = false }
      native_provider.open("claude", {}, keep_open)
      local exited_bufnr = native_provider.get_active_bufnr()
      mock_state.exit_job(exited_bufnr)
      assert.are.equal(1, windows_showing(exited_bufnr))

      native_provider.open("claude", {}, keep_open)

      local active = native_provider.get_active_bufnr()
      assert.are_not.equal(exited_bufnr, active)
      assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
    end)

    local function keep_only_window_of(bufnr)
      local mock_state = _G.get_mock_state()
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr ~= bufnr then
          mock_state.windows[winid] = nil
        end
      end
    end

    it("should keep the only window without an error when the job exits on its own", function()
      local mock_state = _G.get_mock_state()
      local auto_close = { split_side = "right", split_width_percentage = 0.3, auto_close = true }
      native_provider.open("claude", {}, auto_close)
      local terminal_bufnr = native_provider.get_active_bufnr()
      keep_only_window_of(terminal_bufnr)

      mock_state.exit_job(terminal_bufnr)

      assert.are.equal(1, windows_showing(terminal_bufnr))
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    it("should stop the job of a terminal it adopts after a module reload, even in the only window", function()
      local mock_state = _G.get_mock_state()
      -- The module instance that started the job still runs its on_exit, and auto_close closes the window.
      local auto_close = { split_side = "right", split_width_percentage = 0.3, auto_close = true }
      native_provider.open("claude", {}, auto_close)
      local terminal_bufnr = native_provider.get_active_bufnr()
      local terminal_jobid = mock_state.buffers[terminal_bufnr].jobid
      keep_only_window_of(terminal_bufnr)
      package.loaded["claudecode.terminal.native"] = nil
      native_provider = require("claudecode.terminal.native")
      require("tests.helpers.plain_placement").install()
      native_provider.setup({})

      native_provider.open("claude", {}, auto_close)
      assert.are.equal(terminal_bufnr, native_provider.get_active_bufnr())

      native_provider.close()
      assert.is_nil(mock_state.running_jobs[terminal_jobid])
      assert.is_nil(mock_state.buffers[terminal_bufnr])
      local remaining = {}
      for winid in pairs(mock_state.windows) do
        table.insert(remaining, winid)
      end
      assert.are.equal(1, #remaining)
      assert.is_nil(native_provider.get_active_bufnr())
    end)

    -- The reloaded module gets the same terminal config from setup that the plugin passes in.
    local function start_then_reload_and_adopt(term_config)
      native_provider.open("claude", {}, term_config)
      local terminal_bufnr = native_provider.get_active_bufnr()
      package.loaded["claudecode.terminal.native"] = nil
      native_provider = require("claudecode.terminal.native")
      require("tests.helpers.plain_placement").install()
      native_provider.setup({ auto_close = term_config.auto_close })
      native_provider.open("claude", {}, term_config)
      assert.are.equal(terminal_bufnr, native_provider.get_active_bufnr())
      return terminal_bufnr
    end

    for _, auto_close in ipairs({ true, false }) do
      it(
        "should start a new terminal after a terminal it adopted after a module reload exits (auto_close="
          .. tostring(auto_close)
          .. ")",
        function()
          local mock_state = _G.get_mock_state()
          local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = auto_close }
          local exited_bufnr = start_then_reload_and_adopt(term_config)

          mock_state.exit_job(exited_bufnr)
          native_provider.simple_toggle("claude", {}, term_config)

          local active = native_provider.get_active_bufnr()
          assert.are_not.equal(exited_bufnr, active)
          assert.are.equal(1, windows_showing(active))
          assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
        end
      )
    end

    for _, auto_close in ipairs({ true, false }) do
      it(
        "should start a new terminal when a TermClose autocmd opens it after a module reload (auto_close="
          .. tostring(auto_close)
          .. ")",
        function()
          local mock_state = _G.get_mock_state()
          local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = auto_close }
          native_provider.open("claude", {}, term_config)
          local exited_bufnr = native_provider.get_active_bufnr()
          package.loaded["claudecode.terminal.native"] = nil
          native_provider = require("claudecode.terminal.native")
          require("tests.helpers.plain_placement").install()
          native_provider.setup({ auto_close = auto_close })
          -- The reloaded module opens for the first time here, after the exit and before the old on_exit runs.
          mock_vim.api.nvim_create_autocmd("TermClose", {
            callback = function(args)
              if args.buf == exited_bufnr then
                native_provider.open("claude", {}, term_config)
              end
            end,
          })

          mock_state.exit_job(exited_bufnr)

          local active = native_provider.get_active_bufnr()
          assert.are_not.equal(exited_bufnr, active)
          assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
        end
      )
    end

    it("should not start a second terminal when a BufEnter autocmd calls open before termopen runs", function()
      local mock_state = _G.get_mock_state()
      local reentered = false
      mock_state.bufenter_autocmd = function(_, bufnr)
        if not reentered and bufnr ~= 0 then
          reentered = true
          native_provider.open("claude", {}, config)
        end
      end

      native_provider.open("claude", {}, config)

      local running = {}
      for id in pairs(mock_state.running_jobs) do
        table.insert(running, id)
      end
      assert.is_true(reentered)
      assert.are.equal(1, #running)
      assert.are.equal(running[1], mock_state.buffers[native_provider.get_active_bufnr()].jobid)
    end)

    -- An autocmd that fires while Claude starts can close the new split. A focus_toggle hides the window that it finds
    -- focused, a second simple_toggle hides it too, and a plain close ends it. The start must then leave Claude running
    -- in no window, as a hidden terminal, and raise nothing.
    describe("when an autocmd of the start closes the new split", function()
      local mock_state

      before_each(function()
        mock_state = _G.get_mock_state()
        -- Neovim raises for a window that is gone, where the mock ignores it.
        local set_current_win = mock_vim.api.nvim_set_current_win
        mock_vim.api.nvim_set_current_win = function(winid)
          if not mock_state.windows[winid] then
            error("Invalid window id: " .. tostring(winid))
          end
          set_current_win(winid)
        end
      end)

      local function close_current_window()
        mock_vim.api.nvim_win_close(mock_state.current_win, false)
      end

      local function focus_toggle()
        native_provider.focus_toggle("claude", {}, config)
      end

      local function simple_toggle_twice()
        native_provider.simple_toggle("claude", {}, config)
        native_provider.simple_toggle("claude", {}, config)
      end

      -- Runs `action` once, from the first BufEnter of a buffer that is no start buffer (before termopen runs).
      local function on_bufenter(action)
        local fired = false
        mock_state.bufenter_autocmd = function(_, bufnr)
          if not fired and bufnr ~= 0 then
            fired = true
            action()
          end
        end
        return function()
          return fired
        end
      end

      -- Runs `action` once, from TermOpen (inside termopen).
      local function on_termopen(action)
        local fired = false
        mock_vim.api.nvim_create_autocmd("TermOpen", {
          callback = function()
            if not fired then
              fired = true
              action()
            end
          end,
        })
        return function()
          return fired
        end
      end

      local autocmds = {
        { "a BufEnter autocmd", on_bufenter },
        { "a TermOpen autocmd", on_termopen },
      }
      local actions = {
        { "calls focus_toggle", focus_toggle },
        { "calls simple_toggle twice", simple_toggle_twice },
        { "closes the window", close_current_window },
      }
      for _, autocmd in ipairs(autocmds) do
        for _, action in ipairs(actions) do
          it("should leave Claude running in no window when " .. autocmd[1] .. " " .. action[1], function()
            local fired = autocmd[2](action[2])

            local ok, err = pcall(native_provider.open, "claude", {}, config, true)

            assert.is_true(ok, tostring(err))
            assert.is_true(fired())
            local running = {}
            for id in pairs(mock_state.running_jobs) do
              table.insert(running, id)
            end
            assert.are.equal(1, #running)
            local active = native_provider.get_active_bufnr()
            assert.is_not_nil(active)
            assert.are.equal(running[1], mock_state.buffers[active].jobid)
            assert.are.equal(0, windows_showing(active))
            assert.is_not_nil(mock_state.windows[mock_state.current_win])

            -- Claude is tracked as a hidden terminal, so the next toggle shows it, and no second one starts.
            mock_state.bufenter_autocmd = nil
            native_provider.simple_toggle("claude", {}, config)
            assert.are.equal(1, windows_showing(active))
            assert.are.equal(active, native_provider.get_active_bufnr())
            local still_running = 0
            for _ in pairs(mock_state.running_jobs) do
              still_running = still_running + 1
            end
            assert.are.equal(1, still_running)
          end)
        end
      end
    end)

    -- A toggle of the start can also show the terminal again, in a window of its own, after another one hid it. That is
    -- the window of Claude then: the start focuses it, and the exit of the job closes it with auto_close.
    describe("when autocmds of the start hide the new terminal and show it again", function()
      local mock_state
      local auto_close_config = { split_side = "right", split_width_percentage = 0.3, auto_close = true }

      before_each(function()
        mock_state = _G.get_mock_state()
        native_provider.setup(auto_close_config) -- the adoption in the autocmd exits with the module's config
        -- Neovim raises for a window that is gone, where the mock ignores it.
        local set_current_win = mock_vim.api.nvim_set_current_win
        mock_vim.api.nvim_set_current_win = function(winid)
          if not mock_state.windows[winid] then
            error("Invalid window id: " .. tostring(winid))
          end
          set_current_win(winid)
        end
      end)

      local function hide_and_show()
        native_provider.simple_toggle("claude", {}, config) -- adopts the terminal that starts
        native_provider.simple_toggle("claude", {}, config) -- hides it
        native_provider.simple_toggle("claude", {}, config) -- shows it in another window
      end

      local function from_bufenter(action)
        local fired = false
        mock_state.bufenter_autocmd = function(_, bufnr)
          if not fired and bufnr ~= 0 then
            fired = true
            action()
          end
        end
        return function()
          return fired
        end
      end

      local function from_termopen(action)
        local fired = false
        mock_vim.api.nvim_create_autocmd("TermOpen", {
          callback = function()
            if not fired then
              fired = true
              action()
            end
          end,
        })
        return function()
          return fired
        end
      end

      local autocmds = { { "a BufEnter autocmd", from_bufenter }, { "a TermOpen autocmd", from_termopen } }
      for _, autocmd in ipairs(autocmds) do
        it("should track, focus and close the window that shows it again (" .. autocmd[1] .. ")", function()
          local fired = autocmd[2](hide_and_show)

          native_provider.open("claude", {}, auto_close_config, true)

          assert.is_true(fired())
          local active = native_provider.get_active_bufnr()
          assert.is_not_nil(active)
          assert.are.equal(1, windows_showing(active))
          assert.are.equal(active, mock_state.windows[mock_state.current_win].bufnr)

          mock_state.exit_job(active)
          assert.are.equal(0, windows_showing(active))
          assert.is_nil(native_provider.get_active_bufnr())
        end)
      end
    end)

    -- An autocmd of the start can change the buffer's bufhidden (a terminal cleanup autocmd sets wipe). A hide of the
    -- terminal must still keep the job, so the start sets hide again when the autocmds are done.
    it("should keep bufhidden=hide on the terminal when an autocmd of the start sets another value", function()
      local mock_state = _G.get_mock_state()
      mock_vim.api.nvim_create_autocmd("TermOpen", {
        callback = function(args)
          mock_vim.bo[args.buf].bufhidden = "wipe"
        end,
      })

      native_provider.open("claude", {}, config, true)

      local active = native_provider.get_active_bufnr()
      assert.is_not_nil(active)
      assert.are.equal("hide", mock_state.buffers[active].options.bufhidden)
    end)

    -- An autocmd of the user's can set bufhidden after the start (a TermEnter autocmd that sets wipe). The next hide closes
    -- the window, which would then end Claude, so the hide sets bufhidden=hide again.
    it("should keep Claude running when a hide follows a change of bufhidden to wipe", function()
      local mock_state = _G.get_mock_state()
      native_provider.open("claude", {}, config, true)
      local active = native_provider.get_active_bufnr()
      mock_vim.bo[active].bufhidden = "wipe"

      native_provider.simple_toggle("claude", {}, config)

      assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
      assert.are.equal(active, native_provider.get_active_bufnr())
      assert.are.equal(0, windows_showing(active))
      native_provider.simple_toggle("claude", {}, config)
      assert.are.equal(1, windows_showing(active))
    end)

    -- The write of bufhidden fires OptionSet inside the hide. An autocmd of that event can end, hide or show the
    -- terminal, and the hide must not use the window it read before the write.
    describe("when an OptionSet autocmd of bufhidden runs during a hide", function()
      local mock_state

      before_each(function()
        mock_state = _G.get_mock_state()
        mock_vim.notify = function() end
        mock_vim.log = { levels = { ERROR = 4, WARN = 3, INFO = 2 } }
      end)

      -- Starts Claude, lets an autocmd of yours set wipe (so the hide writes hide again), and arms the OptionSet autocmd.
      local function arm(action)
        native_provider.open("claude", {}, config, true)
        local active = native_provider.get_active_bufnr()
        mock_vim.bo[active].bufhidden = "wipe"
        local fired = 0
        mock_state.bufhidden_autocmd = function()
          fired = fired + 1
          action(active)
        end
        return active, function()
          return fired
        end
      end

      it("should raise nothing and leave Claude stopped when the autocmd calls close", function()
        local active, fired = arm(function()
          native_provider.close()
        end)

        assert.has_no.errors(function()
          native_provider.simple_toggle("claude", {}, config)
        end)

        assert.are.equal(1, fired())
        assert.is_nil(native_provider.get_active_bufnr())
        assert.is_nil(mock_state.buffers[active])
        assert.is_nil(next(mock_state.running_jobs))
      end)

      it("should raise nothing when the autocmd closes the window of Claude itself", function()
        local active, fired = arm(function(terminal_bufnr)
          for winid, win in pairs(mock_state.windows) do
            if win.bufnr == terminal_bufnr then
              mock_state.windows[winid] = nil
            end
          end
        end)

        assert.has_no.errors(function()
          native_provider.simple_toggle("claude", {}, config)
        end)

        assert.are.equal(1, fired())
        assert.are.equal(active, native_provider.get_active_bufnr())
        assert.are.equal(0, windows_showing(active))
        assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
      end)

      it("should leave the window of Claude when the autocmd closes every other window", function()
        local active, fired = arm(function(terminal_bufnr)
          for winid, win in pairs(mock_state.windows) do
            if win.bufnr ~= terminal_bufnr then
              mock_state.windows[winid] = nil
            end
          end
        end)

        assert.has_no.errors(function()
          native_provider.simple_toggle("claude", {}, config)
        end)

        assert.are.equal(1, fired())
        assert.are.equal(1, windows_showing(active))
        assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
      end)

      -- The autocmd hides Claude and shows it again, which gives it a new window. That window is not the one this hide read.
      it("should leave the new window of Claude when the autocmd hides and shows it again", function()
        local active, fired = arm(function()
          native_provider.simple_toggle("claude", {}, config)
          native_provider.simple_toggle("claude", {}, config)
        end)

        assert.has_no.errors(function()
          native_provider.simple_toggle("claude", {}, config)
        end)

        assert.are.equal(1, fired())
        assert.are.equal(active, native_provider.get_active_bufnr())
        assert.are.equal(1, windows_showing(active))
        assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
      end)

      -- The autocmd shows a file of yours in Claude's window. The window id stays the same, and it is your window now.
      it(
        "should leave the window that shows a file of yours when the autocmd swaps the file into Claude's window",
        function()
          local file_bufnr = mock_vim.api.nvim_create_buf(true, false)
          local swapped_winid
          local active, fired = arm(function(terminal_bufnr)
            for winid, win in pairs(mock_state.windows) do
              if win.bufnr == terminal_bufnr then
                swapped_winid = winid
                win.bufnr = file_bufnr
              end
            end
          end)

          assert.has_no.errors(function()
            native_provider.simple_toggle("claude", {}, config)
          end)

          assert.are.equal(1, fired())
          assert.is_not_nil(mock_state.windows[swapped_winid])
          assert.are.equal(file_bufnr, mock_state.windows[swapped_winid].bufnr)
          assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
        end
      )

      local nested = {
        {
          "simple_toggle",
          function()
            native_provider.simple_toggle("claude", {}, config)
          end,
        },
        {
          "focus_toggle",
          function()
            native_provider.focus_toggle("claude", {}, config)
          end,
        },
      }
      for _, entry in ipairs(nested) do
        it("should raise nothing and keep Claude hidden when the autocmd calls " .. entry[1], function()
          local active, fired = arm(entry[2])

          assert.has_no.errors(function()
            native_provider.simple_toggle("claude", {}, config)
          end)

          assert.are.equal(1, fired())
          assert.are.equal(active, native_provider.get_active_bufnr())
          assert.are.equal(0, windows_showing(active))
          assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
        end)
      end
    end)

    -- A write of the same value fires OptionSet, so a hide writes bufhidden only when it is not hide.
    it("should not write bufhidden when a hide finds it already hide", function()
      native_provider.open("claude", {}, config, true)
      local writes = {}
      local inner = mock_vim.bo
      mock_vim.bo = setmetatable({}, {
        __index = function(_, bufnr)
          local buffer_options = inner[bufnr]
          return setmetatable({}, {
            __index = function(_, option)
              return buffer_options[option]
            end,
            __newindex = function(_, option, value)
              if option == "bufhidden" then
                table.insert(writes, value)
              end
              buffer_options[option] = value
            end,
          })
        end,
      })

      native_provider.simple_toggle("claude", {}, config)

      assert.are.same({}, writes)
      assert.are.equal(0, windows_showing(native_provider.get_active_bufnr()))
    end)

    -- With 'nohidden', a window that closes during the start unloads a buffer that is not bufhidden=hide. Before termopen,
    -- Neovim loads it again, and on 0.8 its term:// reader starts a second terminal in it (a bare `claude`, with no
    -- arguments, no plugin env and no IDE connection, which then gets the sends). In TermOpen the job ends with it.
    describe("with 'nohidden' when an autocmd of the start closes the new split", function()
      local mock_state
      local notified

      before_each(function()
        mock_state = _G.get_mock_state()
        mock_state.nohidden = true
        notified = {}
        mock_vim.notify = function(msg, level)
          table.insert(notified, { msg = msg, level = level })
        end
        mock_vim.log = { levels = { ERROR = 4, WARN = 3, INFO = 2 } }
      end)

      local function running_jobs()
        local count = 0
        for _ in pairs(mock_state.running_jobs) do
          count = count + 1
        end
        return count
      end

      local function assert_hidden_and_tracked()
        assert.are.equal(1, running_jobs())
        assert.are.same({}, notified)
        local active = native_provider.get_active_bufnr()
        assert.is_not_nil(active)
        assert.are.equal(mock_state.buffers[active].jobid, next(mock_state.running_jobs))
        assert.are.equal(0, windows_showing(active))
      end

      it("should run one Claude when a BufEnter autocmd closes the split before termopen", function()
        local fired = false
        mock_state.bufenter_autocmd = function(_, bufnr)
          if not fired and bufnr ~= 0 then
            fired = true
            mock_vim.api.nvim_win_close(mock_state.current_win, false)
            mock_state.current_win = 1
          end
        end

        native_provider.open("claude", {}, config, true)

        assert.is_true(fired)
        assert_hidden_and_tracked()
      end)

      it("should run one Claude when a TermOpen autocmd hides it", function()
        local fired = false
        mock_vim.api.nvim_create_autocmd("TermOpen", {
          callback = function()
            if not fired then
              fired = true
              native_provider.focus_toggle("claude", {}, config)
            end
          end,
        })

        native_provider.open("claude", {}, config, true)

        assert.is_true(fired)
        assert_hidden_and_tracked()
      end)
    end)

    -- The vsplit of a start runs the autocmds of the user's (WinLeave, WinNew, WinEnter) before the plugin has a buffer for
    -- Claude, and so does creating that buffer (BufNew, BufAdd). An entry that one of them calls must not start a second
    -- Claude. A close() that a BufEnter or TermOpen autocmd calls cannot wait in the middle of termopen (on Neovim 0.8 that
    -- aborts it).
    describe("when the split of a start is created", function()
      local mock_state
      local notified

      before_each(function()
        mock_state = _G.get_mock_state()
        notified = {}
        mock_vim.notify = function(msg, level)
          table.insert(notified, { msg = msg, level = level })
        end
        mock_vim.log = { levels = { ERROR = 4, WARN = 3, INFO = 2 } }
      end)

      local function running_jobs()
        local count = 0
        for _ in pairs(mock_state.running_jobs) do
          count = count + 1
        end
        return count
      end

      local function terminal_buffers()
        local count = 0
        for _, buf in pairs(mock_state.buffers) do
          if buf.options and buf.options.buftype == "terminal" then
            count = count + 1
          end
        end
        return count
      end

      -- Before Claude has a buffer with a mark, an entry that an autocmd calls finds no terminal to adopt. The vsplit
      -- fires WinLeave, WinNew and WinEnter, and creating the buffer fires BufNew and BufAdd. The start makes the one
      -- Claude, so those entries do nothing.
      local early_entries = {
        {
          "open",
          function()
            native_provider.open("claude", {}, config)
          end,
        },
        {
          "simple_toggle",
          function()
            native_provider.simple_toggle("claude", {}, config)
          end,
        },
        {
          "focus_toggle",
          function()
            native_provider.focus_toggle("claude", {}, config)
          end,
        },
      }
      local early_autocmds = {
        {
          "a WinLeave, WinNew or WinEnter autocmd of the split",
          function(action)
            mock_state.vsplit_autocmd = action
          end,
        },
        {
          "a BufNew or BufAdd autocmd of the new buffer",
          function(action)
            mock_state.bufnew_autocmd = action
          end,
        },
      }
      for _, autocmd in ipairs(early_autocmds) do
        for _, entry in ipairs(early_entries) do
          it("should start one Claude when " .. autocmd[1] .. " calls " .. entry[1], function()
            local fired = 0
            autocmd[2](function()
              fired = fired + 1
              if fired == 1 then
                entry[2]()
              end
            end)

            native_provider.open("claude", {}, config, true)

            assert.are.equal(1, fired)
            assert.are.equal(1, running_jobs())
            assert.are.equal(1, terminal_buffers())
            local active = native_provider.get_active_bufnr()
            assert.is_not_nil(active)
            assert.are.equal(1, windows_showing(active))
            local open_windows = 0
            for _ in pairs(mock_state.windows) do
              open_windows = open_windows + 1
            end
            assert.are.equal(2, open_windows)
            assert.are.same({}, notified)
          end)
        end
      end

      it("should not stay in the start after the vsplit raised", function()
        local original_cmd = mock_vim.cmd
        mock_vim.cmd = function(command)
          if command:match("vsplit") then
            error("Vim(vsplit):E36: Not enough room")
          end
          return original_cmd(command)
        end

        local ok = pcall(native_provider.open, "claude", {}, config, true)
        mock_vim.cmd = original_cmd
        assert.is_false(ok)

        native_provider.open("claude", {}, config, true)

        assert.are.equal(1, running_jobs())
        assert.is_not_nil(native_provider.get_active_bufnr())
        native_provider.close()
        assert.are.equal(0, running_jobs())
      end)

      -- A start that raises after the job started leaves Claude running and tracked. A close must still stop it, not wait
      -- for a start that is over.
      it("should close a Claude whose start raised after the job started", function()
        local set_current_win = mock_vim.api.nvim_set_current_win
        mock_vim.api.nvim_set_current_win = function(winid)
          if next(mock_state.running_jobs) then
            error("raised after termopen")
          end
          return set_current_win(winid)
        end

        local ok = pcall(native_provider.open, "claude", {}, config, true)
        mock_vim.api.nvim_set_current_win = set_current_win
        assert.is_false(ok)
        assert.are.equal(1, running_jobs())

        native_provider.close()

        assert.are.equal(0, running_jobs())
      end)

      local function from_bufenter(action)
        local fired = false
        mock_state.bufenter_autocmd = function(_, bufnr)
          if not fired and bufnr ~= 0 then
            fired = true
            action()
          end
        end
        return function()
          return fired
        end
      end

      local function from_termopen(action)
        local fired = false
        mock_vim.api.nvim_create_autocmd("TermOpen", {
          callback = function()
            if not fired then
              fired = true
              action()
            end
          end,
        })
        return function()
          return fired
        end
      end

      -- The close was asked for, and a later step of the start raised after the job started. The open fails, and the close
      -- still runs: Claude does not stay running against the request.
      it("should run a deferred close when the start raises after the job started", function()
        from_termopen(function()
          native_provider.close()
        end)
        local set_current_win = mock_vim.api.nvim_set_current_win
        mock_vim.api.nvim_set_current_win = function(winid)
          if next(mock_state.running_jobs) then
            error("raised after termopen")
          end
          return set_current_win(winid)
        end

        local ok = pcall(native_provider.open, "claude", {}, config, true)
        mock_vim.api.nvim_set_current_win = set_current_win

        assert.is_false(ok)
        assert.are.equal(0, running_jobs())
        assert.is_nil(native_provider.get_active_bufnr())
      end)

      -- The start raised and the close that it ran raised too: the caller gets the error of the start, which is the cause.
      it("should raise the error of the start when the deferred close raises as well", function()
        from_termopen(function()
          native_provider.close()
        end)
        local set_current_win = mock_vim.api.nvim_set_current_win
        mock_vim.api.nvim_set_current_win = function(winid)
          if next(mock_state.running_jobs) then
            error("the start raised after termopen", 0)
          end
          return set_current_win(winid)
        end
        local jobstop = mock_vim.fn.jobstop
        mock_vim.fn.jobstop = function()
          error("the close raised", 0)
        end

        local ok, err = pcall(native_provider.open, "claude", {}, config, true)
        mock_vim.api.nvim_set_current_win = set_current_win
        mock_vim.fn.jobstop = jobstop

        assert.is_false(ok)
        assert.are.equal("the start raised after termopen", err)
      end)

      -- The start went well, and the close that an autocmd asked for raised: the caller gets the error of the close, because
      -- no error of the start is there to report.
      it("should raise the error of the deferred close when the start itself went well", function()
        from_bufenter(function()
          native_provider.close()
        end)
        local jobstop = mock_vim.fn.jobstop
        mock_vim.fn.jobstop = function()
          error("the close raised", 0)
        end

        local ok, err = pcall(native_provider.open, "claude", {}, config, true)
        mock_vim.fn.jobstop = jobstop

        assert.is_false(ok)
        assert.are.equal("the close raised", err)
      end)

      local closers = { { "a BufEnter autocmd", from_bufenter }, { "a TermOpen autocmd", from_termopen } }
      for _, closer in ipairs(closers) do
        it("should close Claude after the start when " .. closer[1] .. " calls close", function()
          local fired = closer[2](function()
            native_provider.close()
          end)

          local ok, err = pcall(native_provider.open, "claude", {}, config, true)

          assert.is_true(ok, tostring(err))
          assert.is_true(fired())
          assert.are.equal(0, running_jobs())
          assert.are.equal(0, terminal_buffers())
          assert.is_nil(native_provider.get_active_bufnr())
          assert.are.same({}, notified)
          local open_windows = 0
          for _ in pairs(mock_state.windows) do
            open_windows = open_windows + 1
          end
          assert.are.equal(1, open_windows)
        end)
      end

      it("should start Claude again after a close that waited for the start", function()
        from_bufenter(function()
          native_provider.close()
        end)
        native_provider.open("claude", {}, config, true)
        mock_state.bufenter_autocmd = nil

        native_provider.open("claude", {}, config, true)

        assert.are.equal(1, running_jobs())
        assert.is_not_nil(native_provider.get_active_bufnr())
      end)
    end)

    it("should keep one exit handler on a terminal it adopts again after each reload", function()
      local mock_state = _G.get_mock_state()
      local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = true }
      local terminal_bufnr = start_then_reload_and_adopt(term_config)
      for _ = 1, 2 do
        package.loaded["claudecode.terminal.native"] = nil
        native_provider = require("claudecode.terminal.native")
        require("tests.helpers.plain_placement").install()
        native_provider.setup({ auto_close = true })
        native_provider.open("claude", {}, term_config)
        assert.are.equal(terminal_bufnr, native_provider.get_active_bufnr())
      end

      local handlers = 0
      for _, autocmd in ipairs(mock_state.autocmds) do
        if autocmd.event == "TermClose" and autocmd.buffer == terminal_bufnr then
          handlers = handlers + 1
        end
      end
      assert.are.equal(1, handlers)

      mock_state.exit_job(terminal_bufnr)
      assert.is_nil(native_provider.get_active_bufnr())
      assert.are.equal(0, windows_showing(terminal_bufnr))
    end)

    it("should close the window of an adopted terminal it showed again when the job exits with auto_close", function()
      local mock_state = _G.get_mock_state()
      local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = true }
      local exited_bufnr = start_then_reload_and_adopt(term_config)
      native_provider.simple_toggle("claude", {}, term_config)
      native_provider.simple_toggle("claude", {}, term_config)
      assert.are.equal(1, windows_showing(exited_bufnr))

      mock_state.exit_job(exited_bufnr)

      assert.are.equal(0, windows_showing(exited_bufnr))
      assert.is_nil(native_provider.get_active_bufnr())
    end)
  end)

  describe("tracked terminal whose job or window changed behind the plugin's back", function()
    local function windows_showing(bufnr)
      local count = 0
      for _, win in pairs(_G.get_mock_state().windows) do
        if win.bufnr == bufnr then
          count = count + 1
        end
      end
      return count
    end

    local function window_showing(bufnr)
      for winid, win in pairs(_G.get_mock_state().windows) do
        if win.bufnr == bufnr then
          return winid
        end
      end
      return nil
    end

    local function running_count()
      local count = 0
      for _ in pairs(_G.get_mock_state().running_jobs) do
        count = count + 1
      end
      return count
    end

    local function keep_only_window_of(bufnr)
      local mock_state = _G.get_mock_state()
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr ~= bufnr then
          mock_state.windows[winid] = nil
        end
      end
      mock_state.current_win = window_showing(bufnr)
    end

    -- Shows another buffer in a window, as `:e notes.txt` does. The terminal buffer stays loaded and hidden.
    local function show_notes_in(winid)
      local notes_bufnr = mock_vim.api.nvim_create_buf(true, false)
      mock_vim.api.nvim_win_set_buf(winid, notes_bufnr)
      return notes_bufnr
    end

    -- Queues vim.schedule callbacks. The returned function runs them, as the event loop does on its next turn.
    local function defer_scheduled()
      local queued = {}
      mock_vim.schedule = function(callback)
        table.insert(queued, callback)
      end
      return function()
        local callbacks = queued
        queued = {}
        for _, callback in ipairs(callbacks) do
          callback()
        end
      end
    end

    local entries = {
      {
        "open",
        function(term_config)
          native_provider.open("claude", {}, term_config)
        end,
      },
      {
        "open without focus",
        function(term_config)
          native_provider.open("claude", {}, term_config, false)
        end,
      },
      {
        "simple_toggle",
        function(term_config)
          native_provider.simple_toggle("claude", {}, term_config)
        end,
      },
      {
        "focus_toggle",
        function(term_config)
          native_provider.focus_toggle("claude", {}, term_config)
        end,
      },
    }

    for _, auto_close in ipairs({ true, false }) do
      for _, entry in ipairs(entries) do
        local entry_name, start = entry[1], entry[2]
        it(
          "should start Claude when "
            .. entry_name
            .. " runs after the job exited and before the exit cleanup (auto_close="
            .. tostring(auto_close)
            .. ")",
          function()
            local mock_state = _G.get_mock_state()
            local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = auto_close }
            native_provider.open("claude", {}, term_config)
            local exited_bufnr = native_provider.get_active_bufnr()
            local run_scheduled = defer_scheduled()

            mock_state.exit_job(exited_bufnr)
            assert.is_nil(native_provider.get_active_bufnr())
            start(term_config)
            run_scheduled()

            local active = native_provider.get_active_bufnr()
            assert.is_not_nil(active)
            assert.are_not.equal(exited_bufnr, active)
            assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
            assert.are.equal(1, running_count())
            assert.are.equal(1, windows_showing(active))
            -- auto_close closes the exited terminal's window. Without it, its output stays visible.
            assert.are.equal(auto_close and 0 or 1, windows_showing(exited_bufnr))
          end
        )
      end
    end

    -- The exit cleanup follows the auto_close of the config that started the job, as the scheduled on_exit does.
    for _, started_with in ipairs({ true, false }) do
      it(
        "should use the auto_close the job started with when open runs in the exit gap with auto_close="
          .. tostring(not started_with),
        function()
          local mock_state = _G.get_mock_state()
          local start_config = { split_side = "right", split_width_percentage = 0.3, auto_close = started_with }
          native_provider.open("claude", {}, start_config)
          local exited_bufnr = native_provider.get_active_bufnr()
          local run_scheduled = defer_scheduled()

          mock_state.exit_job(exited_bufnr)
          native_provider.open(
            "claude",
            {},
            { split_side = "right", split_width_percentage = 0.3, auto_close = not started_with }
          )
          run_scheduled()

          assert.are.equal(started_with and 0 or 1, windows_showing(exited_bufnr))
        end
      )
    end

    -- A terminal that a reloaded module adopted follows the auto_close of that module's setup. Showing it again moves
    -- it to a new window, so the window that the module copy that started it tracks is gone, and only the eager
    -- cleanup of the adopting copy can close the exited terminal's window.
    for _, auto_close in ipairs({ true, false }) do
      it(
        "should use the auto_close of the adopting module when open runs in the exit gap (auto_close="
          .. tostring(auto_close)
          .. ")",
        function()
          local mock_state = _G.get_mock_state()
          local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = auto_close }
          native_provider.open("claude", {}, term_config)
          local exited_bufnr = native_provider.get_active_bufnr()
          package.loaded["claudecode.terminal.native"] = nil
          native_provider = require("claudecode.terminal.native")
          require("tests.helpers.plain_placement").install()
          native_provider.setup({ auto_close = auto_close })
          native_provider.open("claude", {}, term_config)
          assert.are.equal(exited_bufnr, native_provider.get_active_bufnr())
          native_provider.simple_toggle("claude", {}, term_config)
          native_provider.simple_toggle("claude", {}, term_config)
          assert.are.equal(1, windows_showing(exited_bufnr))
          local run_scheduled = defer_scheduled()

          mock_state.exit_job(exited_bufnr)
          native_provider.open("claude", {}, term_config)
          run_scheduled()

          local active = native_provider.get_active_bufnr()
          assert.are_not.equal(exited_bufnr, active)
          assert.is_true(mock_state.running_jobs[mock_state.buffers[active].jobid])
          assert.are.equal(auto_close and 0 or 1, windows_showing(exited_bufnr))
        end
      )
    end

    for _, focus in ipairs({ true, false }) do
      it(
        "should show Claude when open (focus=" .. tostring(focus) .. ") runs after you showed a file in its window",
        function()
          local mock_state = _G.get_mock_state()
          local term_config = { split_side = "right", split_width_percentage = 0.3 }
          native_provider.open("claude", {}, term_config)
          local claude_bufnr = native_provider.get_active_bufnr()
          local claude_winid = window_showing(claude_bufnr)
          local notes_bufnr = show_notes_in(claude_winid)
          mock_state.current_win = 1

          native_provider.open("claude", {}, term_config, focus)

          assert.are.equal(claude_bufnr, native_provider.get_active_bufnr())
          assert.are.equal(1, windows_showing(claude_bufnr))
          assert.are.equal(1, running_count())
          -- The window that shows your file keeps it.
          assert.are.equal(notes_bufnr, mock_state.windows[claude_winid].bufnr)
          local current_bufnr = mock_state.windows[mock_state.current_win].bufnr
          assert.are.equal(focus and claude_bufnr or 0, current_bufnr)
        end
      )
    end

    for _, entry in ipairs({ entries[3], entries[4] }) do
      local entry_name, toggle = entry[1], entry[2]
      it("should keep Claude running and raise no error when " .. entry_name .. " hides its only window", function()
        local mock_state = _G.get_mock_state()
        local term_config = { split_side = "right", split_width_percentage = 0.3 }
        native_provider.open("claude", {}, term_config)
        local claude_bufnr = native_provider.get_active_bufnr()
        keep_only_window_of(claude_bufnr)

        assert.has_no.errors(function()
          toggle(term_config)
        end)

        assert.are.equal(claude_bufnr, native_provider.get_active_bufnr())
        assert.are.equal(1, windows_showing(claude_bufnr))
        assert.is_true(mock_state.running_jobs[mock_state.buffers[claude_bufnr].jobid])
      end)
    end

    it("should leave a window that shows another buffer open when the job exits after a wipe (auto_close)", function()
      local mock_state = _G.get_mock_state()
      local term_config = { split_side = "right", split_width_percentage = 0.3, auto_close = true }
      native_provider.open("claude", {}, term_config)
      local claude_bufnr = native_provider.get_active_bufnr()
      local claude_winid = window_showing(claude_bufnr)
      local on_exit, claude_jobid = mock_state.buffers[claude_bufnr].on_exit, mock_state.buffers[claude_bufnr].jobid
      local notes_bufnr = show_notes_in(claude_winid)
      -- A buffer-delete plugin wipes Claude's buffer. The wipe ends the job, and the job's on_exit runs later.
      mock_vim.api.nvim_buf_delete(claude_bufnr, { force = true })
      assert.is_nil(mock_state.buffers[claude_bufnr])

      on_exit(claude_jobid, 0, "exit")

      assert.is_not_nil(mock_state.windows[claude_winid])
      assert.are.equal(notes_bufnr, mock_state.windows[claude_winid].bufnr)
      assert.is_nil(native_provider.get_active_bufnr())
    end)
  end)

  describe("after a module reload", function()
    local config = { split_side = "right", split_width_percentage = 0.3 }

    local function windows_showing(bufnr)
      local count = 0
      for _, win in pairs(_G.get_mock_state().windows) do
        if win.bufnr == bufnr then
          count = count + 1
        end
      end
      return count
    end

    local function running_count()
      local count = 0
      for _ in pairs(_G.get_mock_state().running_jobs) do
        count = count + 1
      end
      return count
    end

    -- :Lazy reload clears the plugin's modules and runs setup again. The new copy tracks nothing.
    local function reload_native()
      package.loaded["claudecode.terminal.native"] = nil
      native_provider = require("claudecode.terminal.native")
      require("tests.helpers.plain_placement").install()
      native_provider.setup({})
    end

    local entries = {
      {
        "open",
        function()
          native_provider.open("claude", {}, config)
        end,
      },
      {
        "simple_toggle",
        function()
          native_provider.simple_toggle("claude", {}, config)
        end,
      },
      {
        "focus_toggle",
        function()
          native_provider.focus_toggle("claude", {}, config)
        end,
      },
    }

    for _, entry in ipairs(entries) do
      local entry_name, start = entry[1], entry[2]
      it("should show the hidden terminal instead of starting a second one when " .. entry_name .. " runs", function()
        native_provider.open("claude", {}, config)
        local claude_bufnr = native_provider.get_active_bufnr()
        native_provider.simple_toggle("claude", {}, config)
        assert.are.equal(0, windows_showing(claude_bufnr))
        reload_native()

        start()

        assert.are.equal(1, running_count())
        assert.are.equal(claude_bufnr, native_provider.get_active_bufnr())
        assert.are.equal(1, windows_showing(claude_bufnr))
      end)
    end

    for _, hidden in ipairs({ false, true }) do
      it("should report the terminal as active before any command runs (hidden=" .. tostring(hidden) .. ")", function()
        native_provider.open("claude", {}, config)
        local claude_bufnr = native_provider.get_active_bufnr()
        if hidden then
          native_provider.simple_toggle("claude", {}, config)
        end
        reload_native()

        assert.are.equal(claude_bufnr, native_provider.get_active_bufnr())
      end)
    end

    it("should look for a terminal to adopt once when none runs", function()
      local scans = 0
      local list_bufs = mock_vim.api.nvim_list_bufs
      mock_vim.api.nvim_list_bufs = function()
        scans = scans + 1
        return list_bufs()
      end

      assert.is_nil(native_provider.get_active_bufnr())
      assert.is_nil(native_provider.get_active_bufnr())

      assert.are.equal(1, scans)
    end)

    for _, hidden in ipairs({ false, true }) do
      it("should stop the job and delete the buffer when close runs (hidden=" .. tostring(hidden) .. ")", function()
        local mock_state = _G.get_mock_state()
        native_provider.open("claude", {}, config)
        local claude_bufnr = native_provider.get_active_bufnr()
        local claude_jobid = mock_state.buffers[claude_bufnr].jobid
        if hidden then
          native_provider.simple_toggle("claude", {}, config)
        end
        reload_native()

        native_provider.close()

        assert.is_nil(mock_state.running_jobs[claude_jobid])
        assert.is_nil(mock_state.buffers[claude_bufnr])
        assert.is_nil(native_provider.get_active_bufnr())
      end)
    end

    describe("a Claude that a pane provider started", function()
      local stops

      before_each(function()
        stops = {}
        package.loaded["claudecode.terminal.pane"] = {
          stop_saved = function(in_use)
            table.insert(stops, { in_use = in_use, running = running_count() })
            return false
          end,
        }
        reload_native()
      end)

      after_each(function()
        package.loaded["claudecode.terminal.pane"] = nil
        reload_native()
      end)

      it("is closed before the native provider starts its own", function()
        native_provider.open("claude", {}, config)

        assert.are.same({ { in_use = "native", running = 0 } }, stops)
        assert.are.equal(1, running_count())
      end)

      it("is closed when close runs and the native provider tracks no terminal", function()
        native_provider.close()

        assert.are.same({ { in_use = "native", running = 0 } }, stops)
      end)
    end)

    describe("a Claude that the snacks provider started", function()
      local snacks_bufnr, snacks_winid, snacks_jobid = 50, 500, 5000
      local snacks_closed, notices, snacks_available

      before_each(function()
        local mock_state = _G.get_mock_state()
        snacks_closed = 0
        snacks_available = true
        notices = {}
        mock_vim.log = { levels = { WARN = 3, ERROR = 4 } }
        mock_vim.notify = function(message, level)
          table.insert(notices, { message = message, level = level })
        end
        mock_state.buffers[snacks_bufnr] = {
          name = "term://claude",
          options = { buftype = "terminal", channel = snacks_jobid },
          vars = { claudecode_snacks_terminal = true },
          jobid = snacks_jobid,
        }
        mock_state.windows[snacks_winid] = { bufnr = snacks_bufnr }
        mock_state.running_jobs[snacks_jobid] = true
        -- The snacks provider stops its own Claude and wipes the buffer.
        package.loaded["claudecode.terminal.snacks"] = {
          is_available = function()
            return snacks_available
          end,
          close = function()
            snacks_closed = snacks_closed + 1
            mock_state.running_jobs[snacks_jobid] = nil
            mock_state.buffers[snacks_bufnr] = nil
            mock_state.windows[snacks_winid] = nil
          end,
        }
      end)

      after_each(function()
        package.loaded["claudecode.terminal.snacks"] = nil
        package.preload["claudecode.terminal.snacks"] = nil
      end)

      for _, entry in ipairs(entries) do
        local entry_name, start = entry[1], entry[2]
        it("should be stopped before the native provider starts its own when " .. entry_name .. " runs", function()
          local mock_state = _G.get_mock_state()

          start()

          assert.are.equal(1, snacks_closed)
          assert.are.equal(1, #notices)
          assert.are.equal(mock_vim.log.levels.WARN, notices[1].level)
          assert.is_nil(mock_state.running_jobs[snacks_jobid])
          assert.are.equal(1, running_count())
          assert.is_not_nil(native_provider.get_active_bufnr())
        end)
      end

      -- The snacks provider cannot stop a Claude that it cannot find or load. The native provider stops the marked
      -- buffer itself.
      local function assert_stopped_directly()
        local mock_state = _G.get_mock_state()
        assert.is_nil(mock_state.running_jobs[snacks_jobid])
        assert.is_nil(mock_state.buffers[snacks_bufnr])
        assert.are.equal(1, #notices)
        assert.are.equal(mock_vim.log.levels.WARN, notices[1].level)
        assert.are.equal(1, running_count())
        assert.is_not_nil(native_provider.get_active_bufnr())
      end

      it("should be stopped directly when the snacks provider is not available", function()
        snacks_available = false

        native_provider.open("claude", {}, config)

        assert.are.equal(0, snacks_closed)
        assert_stopped_directly()
      end)

      it("should be stopped directly when the snacks provider cannot load", function()
        package.loaded["claudecode.terminal.snacks"] = nil
        package.preload["claudecode.terminal.snacks"] = function()
          error("module 'claudecode.terminal.snacks' cannot load")
        end

        native_provider.open("claude", {}, config)

        assert_stopped_directly()
      end)

      it("should be stopped directly when the snacks provider finds no terminal to stop", function()
        package.loaded["claudecode.terminal.snacks"].close = function()
          snacks_closed = snacks_closed + 1
        end

        native_provider.open("claude", {}, config)

        assert.are.equal(1, snacks_closed)
        assert_stopped_directly()
      end)

      it("should not be reported as stopped when its buffer survives the stop", function()
        local mock_state = _G.get_mock_state()
        snacks_available = false
        local delete = mock_vim.api.nvim_buf_delete
        mock_vim.api.nvim_buf_delete = function(bufnr, opts)
          if bufnr ~= snacks_bufnr then
            delete(bufnr, opts)
          end
        end
        local logged_errors = {}
        package.loaded["claudecode.logger"].error = function(_, message)
          table.insert(logged_errors, message)
        end

        native_provider.open("claude", {}, config)

        assert.is_not_nil(mock_state.buffers[snacks_bufnr])
        assert.are.same({}, notices)
        assert.are.same({ "Could not stop the Claude that the snacks provider started." }, logged_errors)
      end)

      -- Stopping a Claude waits for its job to exit, which runs scheduled callbacks and TermClose autocmds. An open()
      -- among them starts Claude, and the open that started the stop must not start another.
      it("should not start a second terminal when an open runs while the snacks provider stops its Claude", function()
        local mock_state = _G.get_mock_state()
        local close = package.loaded["claudecode.terminal.snacks"].close
        package.loaded["claudecode.terminal.snacks"].close = function()
          close()
          native_provider.open("claude", {}, config)
        end

        native_provider.open("claude", {}, config)

        assert.are.equal(1, running_count())
        assert.is_not_nil(native_provider.get_active_bufnr())
        assert.is_nil(mock_state.running_jobs[snacks_jobid])
      end)

      it("should not start a second terminal when a TermClose autocmd opens while the stop waits", function()
        snacks_available = false
        local opened = false
        mock_vim.api.nvim_create_autocmd("TermClose", {
          callback = function()
            if not opened then
              opened = true
              native_provider.open("claude", {}, config)
            end
          end,
        })

        native_provider.open("claude", {}, config)

        assert.is_true(opened)
        assert.are.equal(1, running_count())
        assert.is_not_nil(native_provider.get_active_bufnr())
      end)

      -- With focus the terminal window is current afterwards. Without focus (ensure_visible) the user's window stays.
      for _, focus in ipairs({ true, false }) do
        it(
          "should show the terminal that an open created and a toggle hid while the stop waited (focus="
            .. tostring(focus)
            .. ")",
          function()
            local mock_state = _G.get_mock_state()
            snacks_available = false
            local user_winid = mock_state.current_win
            local opened = false
            mock_vim.api.nvim_create_autocmd("TermClose", {
              callback = function()
                if not opened then
                  opened = true
                  native_provider.open("claude", {}, config)
                  native_provider.simple_toggle("claude", {}, config)
                  -- Neovim moves the focus back to the user's window when the terminal window closes.
                  mock_state.current_win = user_winid
                end
              end,
            })

            assert.has_no.errors(function()
              native_provider.open("claude", {}, config, focus)
            end)

            local active = native_provider.get_active_bufnr()
            assert.is_true(opened)
            assert.is_not_nil(active)
            assert.are.equal(1, running_count())
            assert.are.equal(1, windows_showing(active))
            local current_bufnr = mock_state.windows[mock_state.current_win].bufnr
            assert.are.equal(focus, current_bufnr == active)
            assert.are.equal(not focus, mock_state.current_win == user_winid)
          end
        )
      end

      it("should be stopped when close runs and the native provider tracks no terminal", function()
        local mock_state = _G.get_mock_state()

        native_provider.close()

        assert.are.equal(1, snacks_closed)
        assert.are.equal(1, #notices)
        assert.is_nil(mock_state.running_jobs[snacks_jobid])
      end)

      it("should be left alone when the native provider adopts its own terminal", function()
        local mock_state = _G.get_mock_state()
        -- The native Claude starts while no snacks Claude runs. The snacks Claude appears after the reload.
        mock_state.buffers[snacks_bufnr].vars.claudecode_snacks_terminal = nil
        native_provider.open("claude", {}, config)
        local claude_bufnr = native_provider.get_active_bufnr()
        reload_native()
        mock_state.buffers[snacks_bufnr].vars.claudecode_snacks_terminal = true

        native_provider.open("claude", {}, config)

        assert.are.equal(0, snacks_closed)
        assert.are.equal(claude_bufnr, native_provider.get_active_bufnr())
        assert.are.equal(2, running_count())
      end)
    end)
  end)

  describe("simple_toggle behavior", function()
    it("should always hide terminal when visible, regardless of focus", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Create a terminal
      native_provider.open(cmd_string, env_table, config)
      local initial_bufnr = native_provider.get_active_bufnr()
      local mock_state = _G.get_mock_state()

      -- Find the terminal window
      local terminal_winid = nil
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr == initial_bufnr then
          terminal_winid = winid
          break
        end
      end

      -- Test 1: Not in terminal window - simple_toggle should still hide
      mock_state.current_win = 1 -- Different window
      native_provider.simple_toggle(cmd_string, env_table, config)

      -- Should have hidden the terminal (closed window)
      assert.is_nil(mock_state.windows[terminal_winid])
    end)

    it("should always show terminal when not visible", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Start with no terminal
      assert.is_nil(native_provider.get_active_bufnr())

      -- Simple toggle should create new terminal
      native_provider.simple_toggle(cmd_string, env_table, config)

      -- Should have created terminal
      assert.is_not_nil(native_provider.get_active_bufnr())
    end)

    it("should show hidden terminal when toggled", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Create and then hide a terminal
      native_provider.open(cmd_string, env_table, config)
      local initial_bufnr = native_provider.get_active_bufnr()
      native_provider.simple_toggle(cmd_string, env_table, config) -- Hide it

      -- Mock window creation for showing hidden terminal
      local vsplit_called = false
      local original_cmd = mock_vim.cmd
      mock_vim.cmd = function(command)
        if command:match("vsplit") then
          vsplit_called = true
        end
        original_cmd(command)
      end

      -- Simple toggle should show the hidden terminal
      native_provider.simple_toggle(cmd_string, env_table, config)

      -- Should have shown the existing terminal
      assert.are.equal(initial_bufnr, native_provider.get_active_bufnr())
      assert.is_true(vsplit_called)
    end)
  end)

  describe("focus_toggle behavior", function()
    it("should focus terminal when visible but not focused", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Create a terminal
      native_provider.open(cmd_string, env_table, config)
      local initial_bufnr = native_provider.get_active_bufnr()
      local mock_state = _G.get_mock_state()

      -- Find the terminal window
      local terminal_winid = nil
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr == initial_bufnr then
          terminal_winid = winid
          break
        end
      end

      -- Mock that we're NOT in the terminal window
      mock_state.current_win = 1 -- Some other window

      local set_current_win_called = false
      local focused_winid = nil
      local original_set_current_win = mock_vim.api.nvim_set_current_win
      mock_vim.api.nvim_set_current_win = function(winid)
        set_current_win_called = true
        focused_winid = winid
        return original_set_current_win(winid)
      end

      -- Focus toggle should focus the terminal
      native_provider.focus_toggle(cmd_string, env_table, config)

      -- Should have focused the terminal window
      assert.is_true(set_current_win_called)
      assert.are.equal(terminal_winid, focused_winid)
    end)

    it("should hide terminal when focused and toggle called", function()
      local cmd_string = "claude"
      local env_table = { TEST = "value" }
      local config = { split_side = "right", split_width_percentage = 0.3 }

      -- Create a terminal
      native_provider.open(cmd_string, env_table, config)
      local initial_bufnr = native_provider.get_active_bufnr()
      local mock_state = _G.get_mock_state()

      -- Find the terminal window
      local terminal_winid = nil
      for winid, win in pairs(mock_state.windows) do
        if win.bufnr == initial_bufnr then
          terminal_winid = winid
          break
        end
      end

      -- Mock being in the terminal window
      mock_state.current_win = terminal_winid

      -- Focus toggle should hide the terminal
      native_provider.focus_toggle(cmd_string, env_table, config)

      -- Should have hidden the terminal
      assert.is_nil(mock_state.windows[terminal_winid])
    end)
  end)
end)
