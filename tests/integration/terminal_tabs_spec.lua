if vim == nil or vim.fn.has("nvim") ~= 1 then
  describe("terminal session tabs", function()
    pending("needs a real Neovim")
  end)
  return
end

local assert = require("luassert")

describe("terminal session tabs", function()
  local temp_file

  local function reset_modules()
    for mod_name, _ in pairs(package.loaded) do
      if mod_name == "claudecode" or mod_name:match("^claudecode%.") or mod_name == "snacks" then
        package.loaded[mod_name] = nil
      end
    end
  end

  local function cleanup_all_terminals()
    local ok, terminal = pcall(require, "claudecode.terminal")
    if ok and terminal and type(terminal.close_all) == "function" then
      pcall(terminal.close_all)
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == "terminal" then
        local chan = vim.bo[buf].channel
        if chan and chan > 0 then
          pcall(vim.fn.jobstop, chan)
        end
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    while #vim.api.nvim_list_wins() > 1 do
      pcall(vim.api.nvim_win_close, vim.api.nvim_list_wins()[#vim.api.nvim_list_wins()], true)
    end
  end

  local function eval_winbar(win)
    local wb = vim.wo[win].winbar
    if wb == "" then
      return { str = "", width = 0 }
    end
    vim.g.statusline_winid = win
    local res = vim.api.nvim_eval_statusline(wb, { winid = win, use_winbar = true })
    vim.g.statusline_winid = nil
    return res
  end

  local function install_mock_snacks()
    local fixbuf_triggers = 0
    local auto_insert_triggers = 0
    local map_calls = 0

    local function make_snacks_win(opts)
      opts = opts or {}
      local position = opts.position or "right"
      local is_float = position == "float"
      local buf = opts.buf or vim.api.nvim_create_buf(false, false)
      local win

      if is_float then
        win = vim.api.nvim_open_win(buf, opts.enter ~= false, {
          relative = "editor",
          row = 2,
          col = 4,
          width = 50,
          height = 12,
          border = "rounded",
        })
      else
        vim.cmd("botright 40vsplit")
        win = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(win, buf)
      end

      if vim.fn.has("nvim-0.10") == 1 then
        pcall(vim.api.nvim_set_option_value, "winfixbuf", true, { win = win })
      end
      if opts.wo then
        for k, v in pairs(opts.wo) do
          pcall(vim.api.nvim_set_option_value, k, v, { win = win })
        end
      end
      if opts.bo then
        for k, v in pairs(opts.bo) do
          pcall(vim.api.nvim_set_option_value, k, v, { buf = buf })
        end
      end

      local inst
      inst = {
        id = math.random(1000, 99999),
        buf = buf,
        scratch_buf = buf,
        win = win,
        opts = vim.deepcopy(opts),
        buf_valid = function(self)
          return self.buf ~= nil and vim.api.nvim_buf_is_valid(self.buf)
        end,
        win_valid = function(self)
          return self.win ~= nil and vim.api.nvim_win_is_valid(self.win)
        end,
        map = function(self)
          map_calls = map_calls + 1
          if self.buf and vim.api.nvim_buf_is_valid(self.buf) then
            vim.keymap.set("n", "q", function()
              self:hide()
            end, { buffer = self.buf, silent = true })
          end
        end,
        hide = function(self)
          if self.win and vim.api.nvim_win_is_valid(self.win) then
            pcall(vim.api.nvim_win_close, self.win, true)
          end
          self.win = nil
        end,
        show = function(self)
          if is_float then
            self.win = vim.api.nvim_open_win(self.buf, self.opts.enter ~= false, {
              relative = "editor",
              row = 2,
              col = 4,
              width = 50,
              height = 12,
              border = "rounded",
            })
            if vim.fn.has("nvim-0.10") == 1 then
              pcall(vim.api.nvim_set_option_value, "winfixbuf", true, { win = self.win })
            end
          end
          return self
        end,
        toggle = function(self)
          return self
        end,
        close = function(self, close_opts)
          if self.win and vim.api.nvim_win_is_valid(self.win) then
            pcall(vim.api.nvim_win_close, self.win, true)
          end
          self.win = nil
          if close_opts and close_opts.buf and self.buf and vim.api.nvim_buf_is_valid(self.buf) then
            pcall(vim.api.nvim_buf_delete, self.buf, { force = true })
          end
        end,
        fixbuf = function(self)
          if self.win and vim.api.nvim_win_is_valid(self.win) then
            local cur = vim.api.nvim_win_get_buf(self.win)
            if cur ~= self.buf then
              fixbuf_triggers = fixbuf_triggers + 1
              if self.buf and vim.api.nvim_buf_is_valid(self.buf) then
                vim.api.nvim_win_set_buf(self.win, self.buf)
              end
            end
          end
        end,
      }

      inst.augroup = vim.api.nvim_create_augroup("mock_snacks_win_" .. inst.id, { clear = true })
      vim.api.nvim_create_autocmd("BufWinEnter", {
        group = inst.augroup,
        callback = function()
          inst:fixbuf()
        end,
      })
      vim.api.nvim_create_autocmd("BufWipeout", {
        group = inst.augroup,
        buffer = buf,
        once = true,
        callback = function()
          inst:close()
        end,
      })
      vim.api.nvim_create_autocmd("BufEnter", {
        group = inst.augroup,
        buffer = buf,
        callback = function()
          if inst.win and vim.api.nvim_get_current_win() == inst.win then
            auto_insert_triggers = auto_insert_triggers + 1
          end
        end,
      })

      inst:map()
      return inst
    end

    package.loaded["snacks"] = {
      util = {
        wo = function(win, wo)
          for k, v in pairs(wo or {}) do
            pcall(vim.api.nvim_set_option_value, k, v, { win = win })
          end
        end,
      },
      win = function(opts)
        return make_snacks_win(opts)
      end,
      terminal = {
        open = function(cmd, opts)
          local inst = make_snacks_win(opts.win or {})
          vim.api.nvim_buf_call(inst.buf, function()
            vim.fn.termopen(cmd, { env = opts.env, cwd = opts.cwd })
          end)
          return inst
        end,
      },
    }

    return {
      get_fixbuf_triggers = function()
        return fixbuf_triggers
      end,
      get_auto_insert_triggers = function()
        return auto_insert_triggers
      end,
      reset_auto_insert_triggers = function()
        auto_insert_triggers = 0
      end,
      get_map_calls = function()
        return map_calls
      end,
    }
  end

  before_each(function()
    reset_modules()
    temp_file = vim.fn.tempname()
    vim.fn.writefile({ "line 1", "line 2" }, temp_file)
  end)

  after_each(function()
    cleanup_all_terminals()
    if temp_file and vim.fn.filereadable(temp_file) == 1 then
      vim.fn.delete(temp_file)
    end
    reset_modules()
  end)

  describe("native provider", function()
    it("manages multiple sessions in one split window with switching, rename, toggle, and close", function()
      local terminal = require("claudecode.terminal")
      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
        tabs = {
          show_when_single = true,
          keymaps = true,
          unlist_buffers = true,
        },
      }, "sh -c 'sleep 60' _", {})

      local editor_win = vim.api.nvim_get_current_win()
      assert.are.equal(1, #vim.api.nvim_list_wins())

      terminal.open()
      assert.are.equal(2, #vim.api.nvim_list_wins())
      local sessions1 = terminal.list_sessions()
      assert.are.equal(1, #sessions1)
      local buf1 = sessions1[1].bufnr
      assert.is_false(vim.bo[buf1].buflisted)
      assert.are.equal("hide", vim.bo[buf1].bufhidden)
      assert.are.equal("claudecode", vim.bo[buf1].filetype)

      local wb1 = eval_winbar(vim.api.nvim_get_current_win())
      assert.is_truthy(wb1.str:find("1: Claude", 1, true))
      assert.is_truthy(wb1.str:find("+", 1, true))

      terminal.new_session()
      assert.are.equal(2, #vim.api.nvim_list_wins())
      local sessions2 = terminal.list_sessions()
      assert.are.equal(2, #sessions2)
      assert.is_true(sessions2[2].active)
      assert.is_true(sessions2[1].alive)

      terminal.new_session({}, "--resume")
      assert.are.equal(2, #vim.api.nvim_list_wins())
      local sessions3 = terminal.list_sessions()
      assert.are.equal(3, #sessions3)
      assert.are.equal("resume", sessions3[3].name)

      for _, s in ipairs(sessions3) do
        vim.api.nvim_buf_call(s.bufnr, function()
          assert.are.equal(1, vim.fn.maparg("H", "n", false, true).buffer)
          assert.are.equal(1, vim.fn.maparg("L", "n", false, true).buffer)
          assert.are.equal(1, vim.fn.maparg("[b", "n", false, true).buffer)
          assert.are.equal(1, vim.fn.maparg("]b", "n", false, true).buffer)
          assert.is_nil(vim.fn.maparg("H", "t", false, true).buffer)
          assert.are.equal(1, vim.fn.maparg("<C-z>", "t", false, true).buffer)
        end)
      end

      assert.is_true(terminal.next_session({ preserve_mode = true }))
      assert.are.equal(1, terminal.get_active_session().index)
      assert.are.equal(buf1, vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()))
      local mode_after = vim.api.nvim_get_mode().mode
      assert.is_true(mode_after == "n" or mode_after == "nt")

      assert.is_true(terminal.prev_session({ preserve_mode = true }))
      assert.are.equal(3, terminal.get_active_session().index)

      assert.is_true(terminal.select_session(2, { preserve_mode = true }))
      assert.are.equal(2, terminal.get_active_session().index)

      assert.is_true(terminal.rename_session("100% done"))
      assert.are.equal("100% done", terminal.get_active_session().name)
      local wb_renamed = eval_winbar(vim.api.nvim_get_current_win())
      assert.is_truthy(wb_renamed.str:find("2: 100% done", 1, true))

      terminal.simple_toggle()
      assert.are.equal(1, #vim.api.nvim_list_wins())
      assert.are.equal(3, #terminal.list_sessions())
      assert.are.equal(2, terminal.get_active_session().index)

      terminal.simple_toggle()
      assert.are.equal(2, #vim.api.nvim_list_wins())
      assert.are.equal(sessions3[2].bufnr, vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()))

      assert.is_true(terminal.close_session(1))
      assert.are.equal(2, #vim.api.nvim_list_wins())
      assert.are.equal(2, #terminal.list_sessions())
      assert.are.equal(1, terminal.get_active_session().index)
      assert.are.equal("100% done", terminal.get_active_session().name)

      assert.is_true(terminal.close_session(nil))
      assert.are.equal(2, #vim.api.nvim_list_wins())
      assert.are.equal(1, #terminal.list_sessions())
      assert.are.equal("resume", terminal.get_active_session().name)

      assert.is_true(terminal.close_session(nil))
      assert.are.equal(1, #vim.api.nvim_list_wins())
      assert.are.equal(0, #terminal.list_sessions())
      assert.are.equal(editor_win, vim.api.nvim_get_current_win())
    end)

    it("hides winbar when show_when_single=false and truncates overflow cleanly in narrow windows", function()
      local terminal = require("claudecode.terminal")
      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
        tabs = { show_when_single = false },
      }, "sh -c 'sleep 60' _", {})

      terminal.open()
      local pane_win = vim.api.nvim_get_current_win()
      assert.are.equal("", vim.wo[pane_win].winbar)
      assert.are.equal(0, vim.fn.getwininfo(pane_win)[1].winbar)

      terminal.new_session({ name = "second" })
      assert.are_not.equal("", vim.wo[pane_win].winbar)
      assert.are.equal(1, vim.fn.getwininfo(pane_win)[1].winbar)

      terminal.new_session({ name = "third-session" })
      terminal.new_session({ name = "fourth-session" })
      terminal.new_session({ name = "fifth-session" })
      terminal.select_session(3, { preserve_mode = true })

      vim.api.nvim_win_set_width(pane_win, 32)
      local narrow_wb = eval_winbar(pane_win)
      assert.is_truthy(narrow_wb.str:find("3: third-session", 1, true))
      assert.is_truthy(narrow_wb.str:find("‹", 1, true))
      assert.is_truthy(narrow_wb.str:find("›", 1, true))
      assert.is_truthy(narrow_wb.str:find("+", 1, true))

      vim.api.nvim_win_set_width(pane_win, 20)
      local tiny_wb = eval_winbar(pane_win)
      assert.is_true(tiny_wb.width <= 20)
      assert.is_truthy(tiny_wb.str:find("3: ", 1, true))
      assert.is_truthy(tiny_wb.str:find("…", 1, true))
      assert.is_truthy(tiny_wb.str:find("+", 1, true))

      terminal.close_all()
      assert.are.equal(0, #terminal.list_sessions())
    end)

    it("removes only the exited session when a tab exits on its own", function()
      local terminal = require("claudecode.terminal")
      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
      }, "sh -c 'sleep 60' _", {})

      terminal.open()
      assert.are.equal(1, #terminal.list_sessions())

      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
      }, "sh -c 'sleep 0.1'", {})
      terminal.new_session({ name = "ephemeral" })
      assert.are.equal(2, #terminal.list_sessions())

      local ok = vim.wait(3000, function()
        return #terminal.list_sessions() == 1
      end, 10)
      assert.is_true(ok)
      assert.are.equal(2, #vim.api.nvim_list_wins())
      assert.are.equal("Claude", terminal.get_active_session().name)
    end)

    it("adopts all live sessions in ID order with custom names after module reload", function()
      local terminal = require("claudecode.terminal")
      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
      }, "sh -c 'sleep 60' _", {})

      terminal.open()
      terminal.rename_session("alpha")
      terminal.new_session({ name = "beta" })
      terminal.new_session({ name = "gamma" })

      for mod_name, _ in pairs(package.loaded) do
        if mod_name == "claudecode.terminal" or mod_name:match("^claudecode%.terminal%.") then
          package.loaded[mod_name] = nil
        end
      end

      local reloaded = require("claudecode.terminal")
      reloaded.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
      }, "sh -c 'sleep 60' _", {})

      local adopted = reloaded.list_sessions()
      assert.are.equal(3, #adopted)
      assert.are.equal("alpha", adopted[1].name)
      assert.are.equal("beta", adopted[2].name)
      assert.are.equal("gamma", adopted[3].name)
      assert.are.equal(3, reloaded.get_active_session().index)
    end)

    it("syncs tab name from Claude Code terminal title (/rename) and respects manual overrides", function()
      local terminal = require("claudecode.terminal")
      local tabs = require("claudecode.terminal.tabs")
      assert.is_nil(tabs.parse_term_title("term:///work//123:claude"))
      assert.is_nil(tabs.parse_term_title("✳ Claude Code"))
      assert.are.equal("auth-fix", tabs.parse_term_title("✳ auth-fix"))
      assert.are.equal("auth-fix", tabs.parse_term_title("⠐ auth-fix"))

      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
        tabs = { show_when_single = true, use_term_title = true },
      }, "sh -c 'printf \"\\033]0;✳ auth-fix\\007\"; sleep 60' _", {})

      terminal.open()
      local pane_win = vim.api.nvim_get_current_win()
      local ok = vim.wait(2000, function()
        local active = terminal.get_active_session()
        return active ~= nil and active.name == "auth-fix"
      end, 10)
      assert.is_true(ok, "tab name should sync with OSC 0 terminal title")
      local wb = eval_winbar(pane_win)
      assert.is_truthy(wb.str:find("1: auth-fix", 1, true))

      -- Explicit manual rename overrides OSC title; clearing it falls back to OSC title.
      assert.is_true(terminal.rename_session("manual-name"))
      assert.are.equal("manual-name", terminal.get_active_session().name)
      assert.is_true(terminal.rename_session(""))
      assert.are.equal("auth-fix", terminal.get_active_session().name)
    end)
  end)

  describe("snacks provider", function()
    it("switches tabs cleanly with winfixbuf, fixbuf, BufWipeout guard, and Normal mode preserved", function()
      local stats = install_mock_snacks()
      local terminal = require("claudecode.terminal")
      terminal.setup({
        provider = "snacks",
        auto_close = true,
        auto_insert = false,
        tabs = { show_when_single = true, keymaps = true },
      }, "sh -c 'sleep 60' _", {})

      terminal.open()
      local pane = terminal._get_managed_terminal_for_test()
      assert.is_not_nil(pane)
      assert.is_true(vim.api.nvim_win_is_valid(pane.win))
      if vim.fn.has("nvim-0.10") == 1 then
        assert.is_true(vim.api.nvim_get_option_value("winfixbuf", { win = pane.win }))
      end

      terminal.new_session({ name = "work-2" })
      assert.are.equal(2, #terminal.list_sessions())
      assert.are.equal(0, stats.get_fixbuf_triggers())
      if vim.fn.has("nvim-0.10") == 1 then
        assert.is_true(vim.api.nvim_get_option_value("winfixbuf", { win = pane.win }))
      end
      assert.is_true(stats.get_map_calls() >= 2)

      stats.reset_auto_insert_triggers()
      assert.is_true(terminal.prev_session({ preserve_mode = true }))
      assert.are.equal(1, terminal.get_active_session().index)
      assert.are.equal(0, stats.get_fixbuf_triggers())
      assert.are.equal(0, stats.get_auto_insert_triggers())

      assert.is_true(terminal.next_session({ preserve_mode = true }))
      assert.is_true(terminal.close_session(1))
      assert.is_true(vim.api.nvim_win_is_valid(pane.win))
      assert.are.equal(1, #terminal.list_sessions())
      assert.are.equal("work-2", terminal.get_active_session().name)

      terminal.simple_toggle()
      assert.are.equal(1, #vim.api.nvim_list_wins())
      terminal.simple_toggle()
      assert.are.equal(2, #vim.api.nvim_list_wins())
      local restored_pane = terminal._get_managed_terminal_for_test()
      local wb = eval_winbar(restored_pane.win)
      assert.is_truthy(wb.str:find("1: work-2", 1, true))
    end)

    it("syncs float buffer when switching tabs while hidden", function()
      install_mock_snacks()
      local terminal = require("claudecode.terminal")
      terminal.setup({
        provider = "snacks",
        auto_close = true,
        auto_insert = false,
        snacks_win_opts = { position = "float" },
        tabs = { show_when_single = true },
      }, "sh -c 'sleep 60' _", {})

      terminal.open()
      terminal.new_session({ name = "float-2" })
      local pane = terminal._get_managed_terminal_for_test()
      local float_win = pane.win
      assert.are_not.equal("", vim.api.nvim_win_get_config(float_win).relative)

      terminal.simple_toggle()
      if vim.fn.has("nvim-0.10") == 1 then
        assert.is_true(vim.api.nvim_win_is_valid(float_win))
        assert.is_true(vim.api.nvim_win_get_config(float_win).hide == true)
      end

      assert.is_true(terminal.select_session(1))
      local active_win = terminal._get_managed_terminal_for_test().win
      assert.is_true(vim.api.nvim_win_is_valid(active_win))
      if vim.fn.has("nvim-0.10") == 1 then
        assert.is_not_true(vim.api.nvim_win_get_config(active_win).hide)
      end
      local s1 = terminal.list_sessions()[1]
      assert.are.equal(s1.bufnr, vim.api.nvim_win_get_buf(active_win))
    end)
  end)

  describe("selection, routing, and commands", function()
    it("recognizes all session buffers in selection tracking", function()
      local terminal = require("claudecode.terminal")
      local selection = require("claudecode.selection")
      terminal.setup({
        provider = "native",
        auto_close = true,
        auto_insert = false,
        show_native_term_exit_tip = false,
      }, "sh -c 'sleep 60' _", {})

      terminal.open()
      terminal.new_session()
      terminal.new_session()
      local sessions = terminal.list_sessions()
      assert.are.equal(3, #sessions)
      for _, s in ipairs(sessions) do
        assert.is_true(selection.is_claude_terminal_buffer(s.bufnr))
      end
    end)

    it("routes @mentions exclusively to active session client by PID with broadcast fallback", function()
      local claudecode = require("claudecode")
      local server = require("claudecode.server.init")
      local client_mod = require("claudecode.server.client")
      local terminal = require("claudecode.terminal")

      claudecode.setup({
        auto_start = false,
        disable_broadcast_debouncing = true,
        terminal_cmd = "sh -c 'sleep 60' _",
        terminal = {
          provider = "native",
          auto_close = true,
          auto_insert = false,
          show_native_term_exit_tip = false,
        },
      })

      terminal.open()
      terminal.new_session()
      local sessions = terminal.list_sessions()
      local pid1 = vim.fn.jobpid(vim.bo[sessions[1].bufnr].channel)
      local pid2 = vim.fn.jobpid(vim.bo[sessions[2].bufnr].channel)
      assert.is_true(pid1 > 0 and pid2 > 0 and pid1 ~= pid2)

      server.register_handlers()
      local fake_client = {
        id = "c_test",
        state = "connected",
        handshake_complete = true,
        buffer = "",
        last_ping = 0,
        last_pong = 0,
      }
      server.state.handlers["ide_connected"](fake_client, { pid = pid2 })
      assert.are.equal(pid2, fake_client.pid)
      assert.are.equal(pid2, client_mod.get_client_info(fake_client).pid)

      local targeted_calls = {}
      local broadcast_calls = {}
      local clients_list = {
        { id = "client_1", state = "connected", handshake_complete = true, connected_at = 100, pid = pid1 },
        { id = "client_2", state = "connected", handshake_complete = true, connected_at = 200, pid = pid2 },
      }
      claudecode.state.server = {
        get_status = function()
          return { running = true, client_count = #clients_list, clients = clients_list }
        end,
        send_to_client_id = function(cid, method, params)
          table.insert(targeted_calls, { cid = cid, method = method, params = params })
          return true
        end,
        broadcast = function(method, params)
          table.insert(broadcast_calls, { method = method, params = params })
          return true
        end,
      }
      server.get_status = claudecode.state.server.get_status

      assert.is_true(claudecode._broadcast_at_mention(temp_file, 0, 1))
      assert.are.equal(1, #targeted_calls)
      assert.are.equal("client_2", targeted_calls[1].cid)
      assert.are.equal(0, #broadcast_calls)

      terminal.select_session(1, { preserve_mode = true })
      assert.is_true(claudecode._broadcast_at_mention(temp_file, 0, 1))
      assert.are.equal(2, #targeted_calls)
      assert.are.equal("client_1", targeted_calls[2].cid)
      assert.are.equal(0, #broadcast_calls)

      clients_list = {
        { id = "client_ext", state = "connected", handshake_complete = true, connected_at = 300, pid = nil },
      }
      assert.is_true(claudecode._broadcast_at_mention(temp_file, 0, 1))
      assert.are.equal(1, #broadcast_calls)

      claudecode.state.server = nil
    end)

    it("registers session commands and statusline click handlers", function()
      local claudecode = require("claudecode")
      claudecode.setup({
        auto_start = false,
        terminal_cmd = "sh -c 'sleep 60' _",
        terminal = { provider = "native", auto_insert = false, show_native_term_exit_tip = false },
      })

      local cmds = vim.api.nvim_get_commands({})
      for _, name in ipairs({
        "ClaudeCodeNewSession",
        "ClaudeCodeNextSession",
        "ClaudeCodePrevSession",
        "ClaudeCodeSelectSession",
        "ClaudeCodeListSessions",
        "ClaudeCodeRenameSession",
        "ClaudeCodeCloseSession",
        "ClaudeCodeCloseAll",
      }) do
        assert.is_not_nil(cmds[name], "command :" .. name .. " registered")
      end

      assert.are.equal(1, vim.fn.exists("*v:lua.ClaudeCodeTabs.click"))
      assert.are.equal(1, vim.fn.exists("*v:lua.ClaudeCodeTabs.close"))
      assert.are.equal(1, vim.fn.exists("*v:lua.ClaudeCodeTabs.new"))

      vim.cmd("ClaudeCodeNewSession")
      vim.cmd("ClaudeCodeNewSession")
      assert.are.equal(2, #require("claudecode.terminal").list_sessions())
      vim.cmd("ClaudeCodeRenameSession api-work")
      assert.are.equal("api-work", require("claudecode.terminal").get_active_session().name)
      vim.cmd("ClaudeCodeSelectSession 1")
      assert.are.equal(1, require("claudecode.terminal").get_active_session().index)
      vim.cmd("ClaudeCodeNextSession")
      assert.are.equal(2, require("claudecode.terminal").get_active_session().index)
      vim.cmd("ClaudeCodePrevSession")
      assert.are.equal(1, require("claudecode.terminal").get_active_session().index)
      vim.cmd("ClaudeCodeCloseSession 2")
      assert.are.equal(1, #require("claudecode.terminal").list_sessions())
      vim.cmd("ClaudeCodeCloseAll")
      assert.are.equal(0, #require("claudecode.terminal").list_sessions())
    end)
  end)
end)
