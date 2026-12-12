describe("claudecode.terminal (wrapper for Snacks.nvim)", function()
  local terminal_wrapper
  local spy
  local mock_snacks_module
  local mock_snacks_terminal
  local mock_claudecode_config_module
  local mock_snacks_provider
  local mock_native_provider
  local mock_rex_provider
  local mock_ghostty_provider
  local last_created_mock_term_instance
  local create_mock_terminal_instance

  create_mock_terminal_instance = function(cmd, opts)
    --- Internal deepcopy for the mock's own use.
    --- Avoids recursion with spied vim.deepcopy.
    local function internal_deepcopy(tbl)
      if type(tbl) ~= "table" then
        return tbl
      end
      local status, plenary_tablex = pcall(require, "plenary.tablex")
      if status and plenary_tablex and plenary_tablex.deepcopy then
        return plenary_tablex.deepcopy(tbl)
      end
      local lookup_table = {}
      local function _copy(object)
        if type(object) ~= "table" then
          return object
        elseif lookup_table[object] then
          return lookup_table[object]
        end
        local new_table = {}
        lookup_table[object] = new_table
        for index, value in pairs(object) do
          new_table[_copy(index)] = _copy(value)
        end
        return setmetatable(new_table, getmetatable(object))
      end
      return _copy(tbl)
    end

    local instance = {
      winid = 1000 + math.random(100),
      buf = 2000 + math.random(100),
      _is_valid = true,
      _cmd_received = cmd,
      _opts_received = internal_deepcopy(opts),
      _on_close_callback = nil,

      valid = spy.new(function(self)
        return self._is_valid
      end),
      focus = spy.new(function(self) end),
      close = spy.new(function(self)
        if self._is_valid and self._on_close_callback then
          self._on_close_callback({ winid = self.winid })
        end
        self._is_valid = false
      end),
    }
    instance.win = instance.winid
    if opts and opts.win and opts.win.on_close then
      instance._on_close_callback = opts.win.on_close
    end
    last_created_mock_term_instance = instance
    return instance
  end

  before_each(function()
    package.loaded["tests.mocks.vim"] = nil
    _G.vim = require("tests.mocks.vim")

    local spy_instance_methods = {}
    local spy_instance_mt = { __index = spy_instance_methods }

    local function internal_deepcopy_for_spy_calls(tbl)
      if type(tbl) ~= "table" then
        return tbl
      end
      local status_plenary, plenary_tablex_local = pcall(require, "plenary.tablex")
      if status_plenary and plenary_tablex_local and plenary_tablex_local.deepcopy then
        return plenary_tablex_local.deepcopy(tbl)
      end
      local lookup_table_local = {}
      local function _copy_local(object)
        if type(object) ~= "table" then
          return object
        elseif lookup_table_local[object] then
          return lookup_table_local[object]
        end
        local new_table_local = {}
        lookup_table_local[object] = new_table_local
        for index, value in pairs(object) do
          new_table_local[_copy_local(index)] = _copy_local(value)
        end
        return setmetatable(new_table_local, getmetatable(object))
      end
      return _copy_local(tbl)
    end

    spy_instance_mt.__call = function(self, ...)
      table.insert(self.calls, { refs = internal_deepcopy_for_spy_calls({ ... }) })
      if self.fake_fn then
        return self.fake_fn(unpack({ ... }))
      end
    end

    function spy_instance_methods:reset()
      self.calls = {}
    end

    function spy_instance_methods:clear()
      self:reset()
    end

    function spy_instance_methods:was_called(count)
      local actual_count = #self.calls
      if count then
        assert(
          actual_count == count,
          string.format("Expected spy to be called %d time(s), but was called %d time(s).", count, actual_count)
        )
      else
        assert(actual_count > 0, "Expected spy to be called at least once, but was not called.")
      end
    end

    function spy_instance_methods:was_not_called()
      assert(#self.calls == 0, string.format("Expected spy not to be called, but was called %d time(s).", #self.calls))
    end

    function spy_instance_methods:was_called_with(...)
      local expected_args = { ... }
      local found_match = false
      local calls_repr = ""
      for i, call_info in ipairs(self.calls) do
        calls_repr = calls_repr .. "\n  Call " .. i .. ": {"
        for j, arg_ref in ipairs(call_info.refs) do
          calls_repr = calls_repr .. tostring(arg_ref) .. (j < #call_info.refs and ", " or "")
        end
        calls_repr = calls_repr .. "}"
      end

      if #self.calls == 0 and #expected_args == 0 then
        found_match = true
      elseif #self.calls > 0 then
        for _, call_info in ipairs(self.calls) do
          local actual_args = call_info.refs
          if #actual_args == #expected_args then
            local current_match = true
            for i = 1, #expected_args do
              if
                type(expected_args[i]) == "table"
                and getmetatable(expected_args[i])
                and getmetatable(expected_args[i]).__is_matcher
              then
                if not expected_args[i](actual_args[i]) then
                  current_match = false
                  break
                end
              elseif actual_args[i] ~= expected_args[i] then
                current_match = false
                break
              end
            end
            if current_match then
              found_match = true
              break
            end
          end
        end
      end
      local expected_repr = ""
      for i, arg in ipairs(expected_args) do
        expected_repr = expected_repr .. tostring(arg) .. (i < #expected_args and ", " or "")
      end
      assert(
        found_match,
        "Spy was not called with the expected arguments.\nExpected: {"
          .. expected_repr
          .. "}\nActual Calls:"
          .. calls_repr
      )
    end

    function spy_instance_methods:get_call(index)
      return self.calls[index]
    end

    spy = {
      new = function(fake_fn)
        local s = { calls = {}, fake_fn = fake_fn }
        setmetatable(s, spy_instance_mt)
        return s
      end,
      on = function(tbl, key)
        local original_fn = tbl[key]
        local spy_obj = spy.new(original_fn)
        tbl[key] = spy_obj
        return spy_obj
      end,
      restore = function() end,
      matching = {
        is_type = function(expected_type)
          local matcher_table = { __is_matcher = true }
          matcher_table.__call = function(self, val)
            return type(val) == expected_type
          end
          setmetatable(matcher_table, matcher_table)
          return matcher_table
        end,
        string = {
          match = function(pattern)
            local matcher_table = { __is_matcher = true }
            matcher_table.__call = function(self, actual_str)
              if type(actual_str) ~= "string" then
                return false
              end
              return actual_str:match(pattern) ~= nil
            end
            setmetatable(matcher_table, matcher_table)
            return matcher_table
          end,
        },
      },
    }

    package.loaded["claudecode.terminal"] = nil
    package.loaded["claudecode.terminal.snacks"] = nil
    package.loaded["claudecode.terminal.native"] = nil
    package.loaded["claudecode.server.init"] = nil
    package.loaded["snacks"] = nil
    package.loaded["claudecode.config"] = nil
    package.loaded["claudecode.logger"] = nil

    -- Mock logger
    package.loaded["claudecode.logger"] = {
      debug = function() end,
      warn = function(context, message)
        vim.notify(message, vim.log.levels.WARN)
      end,
      error = function(context, message)
        vim.notify(message, vim.log.levels.ERROR)
      end,
    }

    -- Mock the server module
    local mock_server_module = {
      state = { port = 12345 },
    }
    package.loaded["claudecode.server.init"] = mock_server_module

    mock_claudecode_config_module = {
      apply = spy.new(function(user_conf)
        local base_config = { terminal_cmd = "claude" }
        if user_conf and user_conf.terminal_cmd then
          base_config.terminal_cmd = user_conf.terminal_cmd
        end
        return base_config
      end),
    }
    package.loaded["claudecode.config"] = mock_claudecode_config_module

    -- Mock the provider modules
    mock_snacks_provider = {
      setup = spy.new(function() end),
      open = spy.new(create_mock_terminal_instance),
      close = spy.new(function() end),
      toggle = spy.new(function(cmd, env_table, config, opts_override)
        return create_mock_terminal_instance(cmd, { env = env_table })
      end),
      simple_toggle = spy.new(function(cmd, env_table, config, opts_override)
        return create_mock_terminal_instance(cmd, { env = env_table })
      end),
      focus_toggle = spy.new(function(cmd, env_table, config, opts_override)
        return create_mock_terminal_instance(cmd, { env = env_table })
      end),
      get_active_bufnr = spy.new(function()
        return nil
      end),
      is_available = spy.new(function()
        return true
      end),
      _get_terminal_for_test = spy.new(function()
        return last_created_mock_term_instance
      end),
    }
    package.loaded["claudecode.terminal.snacks"] = mock_snacks_provider

    mock_native_provider = {
      setup = spy.new(function() end),
      open = spy.new(function() end),
      close = spy.new(function() end),
      toggle = spy.new(function() end),
      simple_toggle = spy.new(function() end),
      focus_toggle = spy.new(function() end),
      get_active_bufnr = spy.new(function()
        return nil
      end),
      is_available = spy.new(function()
        return true
      end),
    }
    package.loaded["claudecode.terminal.native"] = mock_native_provider

    -- The pane providers read the terminal's environment, which the mock vim lacks: neither is available unless a
    -- test says so.
    local function mock_pane_provider()
      return {
        setup = spy.new(function() end),
        open = spy.new(function() end),
        close = spy.new(function() end),
        simple_toggle = spy.new(function() end),
        focus_toggle = spy.new(function() end),
        get_active_bufnr = spy.new(function()
          return nil
        end),
        is_available = spy.new(function()
          return false
        end),
      }
    end
    mock_rex_provider = mock_pane_provider()
    package.loaded["claudecode.terminal.rex"] = mock_rex_provider
    mock_ghostty_provider = mock_pane_provider()
    package.loaded["claudecode.terminal.ghostty"] = mock_ghostty_provider

    mock_snacks_terminal = {
      open = spy.new(create_mock_terminal_instance),
      toggle = spy.new(function(cmd, opts)
        local existing_term = terminal_wrapper
          and terminal_wrapper._get_managed_terminal_for_test
          and terminal_wrapper._get_managed_terminal_for_test()
        if existing_term and existing_term._cmd_received == cmd then
          if existing_term._on_close_callback then
            existing_term._on_close_callback({ winid = existing_term.winid })
          end
          return nil
        end
        return create_mock_terminal_instance(cmd, opts)
      end),
    }
    mock_snacks_module = { terminal = mock_snacks_terminal }
    package.loaded["snacks"] = mock_snacks_module

    vim.g.claudecode_user_config = {}

    local original_mock_vim_deepcopy = _G.vim.deepcopy
    _G.vim.deepcopy = spy.new(function(tbl)
      if original_mock_vim_deepcopy then
        return original_mock_vim_deepcopy(tbl)
      else
        if type(tbl) ~= "table" then
          return tbl
        end
        local status_plenary, plenary_tablex_local = pcall(require, "plenary.tablex")
        if status_plenary and plenary_tablex_local and plenary_tablex_local.deepcopy then
          return plenary_tablex_local.deepcopy(tbl)
        end
        local lookup_table_local = {}
        local function _copy_local(object)
          if type(object) ~= "table" then
            return object
          elseif lookup_table_local[object] then
            return lookup_table_local[object]
          end
          local new_table_local = {}
          lookup_table_local[object] = new_table_local
          for index, value in pairs(object) do
            new_table_local[_copy_local(index)] = _copy_local(value)
          end
          return setmetatable(new_table_local, getmetatable(object))
        end
        return _copy_local(tbl)
      end
    end)
    vim.api.nvim_buf_get_option = spy.new(function(_bufnr, opt_name)
      if opt_name == "buftype" then
        return "terminal"
      end
      return nil
    end)
    vim.api.nvim_win_call = spy.new(function(_winid, func)
      func()
    end)
    vim.cmd = spy.new(function(_cmd_str) end)
    vim.notify = spy.new(function(_msg, _level) end)

    terminal_wrapper = require("claudecode.terminal")
    -- Don't call setup({}) here to allow custom provider tests to work
  end)

  after_each(function()
    package.loaded["claudecode.terminal"] = nil
    package.loaded["claudecode.terminal.snacks"] = nil
    package.loaded["claudecode.terminal.native"] = nil
    package.loaded["claudecode.terminal.rex"] = nil
    package.loaded["claudecode.terminal.ghostty"] = nil
    package.loaded["claudecode.server.init"] = nil
    package.loaded["snacks"] = nil
    package.loaded["claudecode.config"] = nil
    package.loaded["claudecode.logger"] = nil
    if _G.vim and _G.vim._mock and _G.vim._mock.reset then
      _G.vim._mock.reset()
    end
    _G.vim = nil
    last_created_mock_term_instance = nil
  end)

  describe("terminal.setup", function()
    it("should store valid split_side and split_width_percentage", function()
      terminal_wrapper.setup({ split_side = "left", split_width_percentage = 0.5 })
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal("left", config_arg.split_side)
      assert.are.equal(0.5, config_arg.split_width_percentage)
    end)
    it("should ignore invalid split_side and use default", function()
      terminal_wrapper.setup({ split_side = "invalid_side", split_width_percentage = 0.5 })
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal("right", config_arg.split_side)
      assert.are.equal(0.5, config_arg.split_width_percentage)
      vim.notify:was_called_with(spy.matching.string.match("Invalid value for split_side"), vim.log.levels.WARN)
    end)

    it("should ignore invalid split_width_percentage and use default", function()
      terminal_wrapper.setup({ split_side = "left", split_width_percentage = 2.0 })
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal("left", config_arg.split_side)
      assert.are.equal(0.30, config_arg.split_width_percentage)
      vim.notify:was_called_with(
        spy.matching.string.match("Invalid value for split_width_percentage"),
        vim.log.levels.WARN
      )
    end)

    it("should store a valid diff_split_width_percentage", function()
      terminal_wrapper.setup({ diff_split_width_percentage = 0.2 })
      assert.are.equal(0.2, terminal_wrapper.defaults.diff_split_width_percentage)
    end)

    it("should ignore an invalid diff_split_width_percentage and warn", function()
      terminal_wrapper.setup({ diff_split_width_percentage = 2.0 })
      assert.is_nil(terminal_wrapper.defaults.diff_split_width_percentage)
      vim.notify:was_called_with(
        spy.matching.string.match("Invalid value for diff_split_width_percentage"),
        vim.log.levels.WARN
      )
    end)

    it("should ignore unknown keys", function()
      terminal_wrapper.setup({ unknown_key = "some_value", split_side = "left" })
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal("left", config_arg.split_side)
      vim.notify:was_called_with(
        spy.matching.string.match("Unknown configuration key: unknown_key"),
        vim.log.levels.WARN
      )
    end)

    it("should store valid auto_insert setting", function()
      terminal_wrapper.setup({ auto_insert = false })
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal(false, config_arg.auto_insert)
    end)

    it("should default auto_insert to true", function()
      terminal_wrapper.setup({})
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal(true, config_arg.auto_insert)
    end)

    it("should ignore invalid auto_insert and use default", function()
      terminal_wrapper.setup({ auto_insert = "invalid" })
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal(true, config_arg.auto_insert)
      vim.notify:was_called_with(spy.matching.string.match("Invalid value for auto_insert"), vim.log.levels.WARN)
    end)

    it("should use defaults if user_term_config is not a table and notify", function()
      terminal_wrapper.setup("not_a_table")
      terminal_wrapper.open()
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal("right", config_arg.split_side)
      assert.are.equal(0.30, config_arg.split_width_percentage)
      vim.notify:was_called_with(
        "claudecode.terminal.setup expects a table or nil for user_term_config",
        vim.log.levels.WARN
      )
    end)
  end)

  describe("provider 'auto'", function()
    local function available(provider)
      provider.is_available = spy.new(function()
        return true
      end)
    end
    local function unavailable(provider)
      provider.is_available = spy.new(function()
        return false
      end)
    end

    ---Sets up "auto", opens Claude, and returns the provider that opened it.
    local function opened_by()
      terminal_wrapper.setup({ provider = "auto" })
      terminal_wrapper.open()
      local opened = {}
      for name, provider in pairs({
        rex = mock_rex_provider,
        ghostty = mock_ghostty_provider,
        snacks = mock_snacks_provider,
        native = mock_native_provider,
      }) do
        if #provider.open.calls > 0 then
          table.insert(opened, name)
        end
      end
      assert.are.equal(1, #opened, "expected one provider to open Claude")
      return opened[1]
    end

    it("picks rex first", function()
      available(mock_rex_provider)
      available(mock_ghostty_provider)
      assert.are.equal("rex", opened_by())
      mock_rex_provider.setup:was_called(1)
    end)

    it("checks a pane provider once, so a later failed check does not close its pane", function()
      available(mock_rex_provider)
      assert.are.equal("rex", opened_by())
      unavailable(mock_rex_provider) -- e.g. a direnv hook took rex off PATH
      terminal_wrapper.open()
      mock_rex_provider.open:was_called(2)
      mock_rex_provider.is_available:was_not_called()
      mock_snacks_provider.open:was_not_called()
    end)

    it("picks ghostty when rex is not available", function()
      available(mock_ghostty_provider)
      assert.are.equal("ghostty", opened_by())
    end)

    it("picks snacks when neither pane provider is available", function()
      assert.are.equal("snacks", opened_by())
    end)

    it("falls back to native without a warning", function()
      unavailable(mock_snacks_provider)
      assert.are.equal("native", opened_by())
      vim.notify:was_not_called()
    end)
  end)

  describe("terminal.open", function()
    it(
      "should call Snacks.terminal.open with default 'claude' command if terminal_cmd is not set in main config",
      function()
        vim.g.claudecode_user_config = {}
        mock_claudecode_config_module.apply = spy.new(function()
          return { terminal_cmd = "claude" }
        end)
        package.loaded["claudecode.config"] = mock_claudecode_config_module
        package.loaded["claudecode.terminal"] = nil
        terminal_wrapper = require("claudecode.terminal")
        terminal_wrapper.setup({})

        terminal_wrapper.open()

        mock_snacks_provider.open:was_called(1)
        local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
        local env_arg = mock_snacks_provider.open:get_call(1).refs[2]
        local config_arg = mock_snacks_provider.open:get_call(1).refs[3]

        assert.are.equal("claude", cmd_arg)
        assert.is_table(env_arg)
        assert.are.equal("true", env_arg.ENABLE_IDE_INTEGRATION)
        assert.is_table(config_arg)
        assert.are.equal("right", config_arg.split_side)
        assert.are.equal(0.30, config_arg.split_width_percentage)
      end
    )

    it("should add loopback hosts to no_proxy and NO_PROXY (issue #70)", function()
      terminal_wrapper.open()

      mock_snacks_provider.open:was_called(1)
      local env_arg = mock_snacks_provider.open:get_call(1).refs[2]

      assert.is_table(env_arg)
      for _, host in ipairs({ "localhost", "127.0.0.1", "::1" }) do
        assert.is_truthy(env_arg.no_proxy:find(host, 1, true))
        assert.is_truthy(env_arg.NO_PROXY:find(host, 1, true))
      end
    end)

    it("should preserve and dedupe a pre-existing no_proxy exclusion (issue #70)", function()
      local ffi = require("ffi")
      -- pcall: setenv/unsetenv may already be declared by a sibling test in this Lua state.
      pcall(
        ffi.cdef,
        [[
        int setenv(const char *name, const char *value, int overwrite);
        int unsetenv(const char *name);
      ]]
      )
      -- Control BOTH vars: production reads no_proxy AND NO_PROXY, so an inherited NO_PROXY on
      -- the host (e.g. "127.0.0.10") must not bleed into the exact-count assertion below.
      local prev_lower, prev_upper = os.getenv("no_proxy"), os.getenv("NO_PROXY")
      ffi.C.setenv("no_proxy", "corp.internal,127.0.0.1", 1)
      ffi.C.unsetenv("NO_PROXY")

      local ok, err = pcall(function()
        terminal_wrapper.open()

        mock_snacks_provider.open:was_called(1)
        local env_arg = mock_snacks_provider.open:get_call(1).refs[2]

        assert.is_table(env_arg)
        assert.is_truthy(env_arg.no_proxy:find("corp.internal", 1, true))
        assert.is_truthy(env_arg.no_proxy:find("localhost", 1, true))

        -- 127.0.0.1 must appear exactly once even though it was already present. Count exact
        -- comma-delimited entries, not a substring match (which would also catch 127.0.0.10).
        local count = 0
        for entry in env_arg.no_proxy:gmatch("[^,]+") do
          if entry == "127.0.0.1" then
            count = count + 1
          end
        end
        assert.are.equal(1, count)
      end)

      -- Restore both vars so this test cannot leak into others or delete a real no_proxy.
      if prev_lower then
        ffi.C.setenv("no_proxy", prev_lower, 1)
      else
        ffi.C.unsetenv("no_proxy")
      end
      if prev_upper then
        ffi.C.setenv("NO_PROXY", prev_upper, 1)
      else
        ffi.C.unsetenv("NO_PROXY")
      end

      assert.is_true(ok, tostring(err))
    end)

    it("should merge exclusions from BOTH no_proxy and NO_PROXY when they differ (issue #70)", function()
      local ffi = require("ffi")
      pcall(
        ffi.cdef,
        [[
        int setenv(const char *name, const char *value, int overwrite);
        int unsetenv(const char *name);
      ]]
      )
      local prev_lower, prev_upper = os.getenv("no_proxy"), os.getenv("NO_PROXY")
      ffi.C.setenv("no_proxy", "lower.example", 1)
      ffi.C.setenv("NO_PROXY", "upper.example", 1)

      local ok, err = pcall(function()
        terminal_wrapper.open()

        mock_snacks_provider.open:was_called(1)
        local env_arg = mock_snacks_provider.open:get_call(1).refs[2]

        assert.is_table(env_arg)
        -- An exclusion set in EITHER variable must survive (not just the one we happened to read).
        assert.is_truthy(env_arg.no_proxy:find("lower.example", 1, true))
        assert.is_truthy(env_arg.no_proxy:find("upper.example", 1, true))
        assert.is_truthy(env_arg.no_proxy:find("localhost", 1, true))
      end)

      if prev_lower then
        ffi.C.setenv("no_proxy", prev_lower, 1)
      else
        ffi.C.unsetenv("no_proxy")
      end
      if prev_upper then
        ffi.C.setenv("NO_PROXY", prev_upper, 1)
      else
        ffi.C.unsetenv("NO_PROXY")
      end

      assert.is_true(ok, tostring(err))
    end)

    it("should keep loopback hosts even when no_proxy is set via the env config (issue #70)", function()
      -- A user routing their own no_proxy through the plugin's `env` config must NOT lose the
      -- loopback exclusion (that would silently re-break #70). The injection runs after the
      -- config merge and folds the config-supplied value in rather than being overwritten by it.
      terminal_wrapper.setup({}, nil, { no_proxy = "config.example" })

      local ok, err = pcall(function()
        terminal_wrapper.open()

        mock_snacks_provider.open:was_called(1)
        local env_arg = mock_snacks_provider.open:get_call(1).refs[2]

        assert.is_table(env_arg)
        assert.is_truthy(env_arg.no_proxy:find("config.example", 1, true))
        for _, host in ipairs({ "localhost", "127.0.0.1", "::1" }) do
          assert.is_truthy(env_arg.no_proxy:find(host, 1, true))
          assert.is_truthy(env_arg.NO_PROXY:find(host, 1, true))
        end
      end)

      -- Reset defaults.env so this config cannot leak into sibling tests.
      terminal_wrapper.setup({})

      assert.is_true(ok, tostring(err))
    end)

    it("should call Snacks.terminal.open with terminal_cmd from main config", function()
      vim.g.claudecode_user_config = { terminal_cmd = "my_claude_cli" }
      mock_claudecode_config_module.apply = spy.new(function()
        return { terminal_cmd = "my_claude_cli" }
      end)
      package.loaded["claudecode.config"] = mock_claudecode_config_module
      package.loaded["claudecode.terminal"] = nil
      terminal_wrapper = require("claudecode.terminal")
      terminal_wrapper.setup({}, "my_claude_cli")

      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)
      local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
      assert.are.equal("my_claude_cli", cmd_arg)
    end)

    it("should call provider open twice when terminal exists", function()
      terminal_wrapper.open()
      local first_instance = last_created_mock_term_instance
      assert.is_not_nil(first_instance)

      -- Provider manages its own state, so we expect open to be called again
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(2) -- Called twice: once to create, once for existing check
    end)

    it("should apply opts_override to snacks_opts when opening a new terminal", function()
      terminal_wrapper.open({ split_side = "left", split_width_percentage = 0.6 })
      mock_snacks_provider.open:was_called(1)
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]
      assert.are.equal("left", config_arg.split_side)
      assert.are.equal(0.6, config_arg.split_width_percentage)
    end)

    it("should call provider open and handle nil return gracefully", function()
      mock_snacks_provider.open = spy.new(function()
        -- Simulate provider handling its own failure notification
        vim.notify("Failed to open Claude terminal using Snacks.", vim.log.levels.ERROR)
        return nil
      end)
      vim.notify:reset()
      terminal_wrapper.open()
      vim.notify:was_called_with("Failed to open Claude terminal using Snacks.", vim.log.levels.ERROR)
      mock_snacks_provider.open:reset()
      mock_snacks_provider.open = spy.new(function()
        vim.notify("Failed to open Claude terminal using Snacks.", vim.log.levels.ERROR)
        return nil
      end)
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)
    end)

    it("should call provider open and handle invalid instance gracefully", function()
      local invalid_instance = { valid = spy.new(function()
        return false
      end) }
      mock_snacks_provider.open = spy.new(function()
        -- Simulate provider handling its own failure notification
        vim.notify("Failed to open Claude terminal using Snacks.", vim.log.levels.ERROR)
        return invalid_instance
      end)
      vim.notify:reset()
      terminal_wrapper.open()
      vim.notify:was_called_with("Failed to open Claude terminal using Snacks.", vim.log.levels.ERROR)
      mock_snacks_provider.open:reset()
      mock_snacks_provider.open = spy.new(function()
        vim.notify("Failed to open Claude terminal using Snacks.", vim.log.levels.ERROR)
        return invalid_instance
      end)
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)
    end)
  end)

  describe("terminal.close", function()
    it("should call managed_terminal:close() if valid terminal exists", function()
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)

      terminal_wrapper.close()
      mock_snacks_provider.close:was_called(1)
    end)

    it("should call provider close even if no managed terminal", function()
      terminal_wrapper.close()
      mock_snacks_provider.close:was_called(1)
      mock_snacks_provider.open:was_not_called()
    end)

    it("should not call close if managed terminal is invalid", function()
      terminal_wrapper.open()
      local current_managed_term = last_created_mock_term_instance
      assert.is_not_nil(current_managed_term)
      current_managed_term._is_valid = false

      current_managed_term.close:reset()
      terminal_wrapper.close()
      current_managed_term.close:was_not_called()
    end)
  end)

  describe("terminal.toggle", function()
    it("should call Snacks.terminal.toggle with correct command and options", function()
      vim.g.claudecode_user_config = { terminal_cmd = "toggle_claude" }
      mock_claudecode_config_module.apply = spy.new(function()
        return { terminal_cmd = "toggle_claude" }
      end)
      package.loaded["claudecode.config"] = mock_claudecode_config_module
      package.loaded["claudecode.terminal"] = nil
      terminal_wrapper = require("claudecode.terminal")
      terminal_wrapper.setup({ split_side = "left", split_width_percentage = 0.4 }, "toggle_claude")

      terminal_wrapper.toggle({ split_width_percentage = 0.45 })

      mock_snacks_provider.simple_toggle:was_called(1)
      local cmd_arg = mock_snacks_provider.simple_toggle:get_call(1).refs[1]
      local config_arg = mock_snacks_provider.simple_toggle:get_call(1).refs[3]
      assert.are.equal("toggle_claude", cmd_arg)
      assert.are.equal("left", config_arg.split_side)
      assert.are.equal(0.45, config_arg.split_width_percentage)
    end)

    it("should call provider toggle and manage state", function()
      local mock_toggled_instance = create_mock_terminal_instance("toggled_cmd", {})
      mock_snacks_provider.simple_toggle = spy.new(function()
        return mock_toggled_instance
      end)

      terminal_wrapper.toggle({})
      mock_snacks_provider.simple_toggle:was_called(1)

      -- After toggle, subsequent open should work with provider state
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)
    end)

    it("should set managed_snacks_terminal to nil if toggle returns nil", function()
      mock_snacks_terminal.toggle = spy.new(function()
        return nil
      end)
      terminal_wrapper.toggle({})
      mock_snacks_provider.open:reset()
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)
    end)
  end)

  describe("provider callback handling", function()
    it("should handle terminal closure through provider", function()
      terminal_wrapper.open()
      local opened_instance = last_created_mock_term_instance
      assert.is_not_nil(opened_instance)

      -- Simulate terminal closure via provider's close method
      terminal_wrapper.close()
      mock_snacks_provider.close:was_called(1)
    end)

    it("should create new terminal after closure", function()
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)

      terminal_wrapper.close()
      mock_snacks_provider.close:was_called(1)

      mock_snacks_provider.open:reset()
      terminal_wrapper.open()
      mock_snacks_provider.open:was_called(1)
    end)
  end)

  describe("command arguments support", function()
    it("should append cmd_args to base command when provided to open", function()
      terminal_wrapper.open({}, "--resume")

      mock_snacks_provider.open:was_called(1)
      local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
      assert.are.equal("claude --resume", cmd_arg)
    end)

    it("should append cmd_args to base command when provided to toggle", function()
      terminal_wrapper.toggle({}, "--resume --verbose")

      mock_snacks_provider.simple_toggle:was_called(1)
      local cmd_arg = mock_snacks_provider.simple_toggle:get_call(1).refs[1]
      assert.are.equal("claude --resume --verbose", cmd_arg)
    end)

    it("should work with custom terminal_cmd and arguments", function()
      terminal_wrapper.setup({}, "my_claude_binary")
      terminal_wrapper.open({}, "--flag")

      mock_snacks_provider.open:was_called(1)
      local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
      assert.are.equal("my_claude_binary --flag", cmd_arg)
    end)

    it("should fallback gracefully when cmd_args is nil", function()
      terminal_wrapper.open({}, nil)

      mock_snacks_provider.open:was_called(1)
      local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
      assert.are.equal("claude", cmd_arg)
    end)

    it("should fallback gracefully when cmd_args is empty string", function()
      terminal_wrapper.toggle({}, "")

      mock_snacks_provider.simple_toggle:was_called(1)
      local cmd_arg = mock_snacks_provider.simple_toggle:get_call(1).refs[1]
      assert.are.equal("claude", cmd_arg)
    end)

    it("should work with both opts_override and cmd_args", function()
      terminal_wrapper.open({ split_side = "left" }, "--resume")

      mock_snacks_provider.open:was_called(1)
      local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
      local config_arg = mock_snacks_provider.open:get_call(1).refs[3]

      assert.are.equal("claude --resume", cmd_arg)
      assert.are.equal("left", config_arg.split_side)
    end)

    it("should handle special characters in arguments", function()
      terminal_wrapper.open({}, "--message='hello world'")

      mock_snacks_provider.open:was_called(1)
      local cmd_arg = mock_snacks_provider.open:get_call(1).refs[1]
      assert.are.equal("claude --message='hello world'", cmd_arg)
    end)

    it("should maintain backward compatibility when no cmd_args provided", function()
      terminal_wrapper.open()

      mock_snacks_provider.open:was_called(1)
      local open_cmd = mock_snacks_provider.open:get_call(1).refs[1]
      assert.are.equal("claude", open_cmd)

      -- Close the existing terminal and reset spies to test toggle in isolation
      terminal_wrapper.close()
      mock_snacks_provider.open:reset()
      mock_snacks_terminal.toggle:reset()

      terminal_wrapper.toggle()

      mock_snacks_provider.simple_toggle:was_called(1)
      local toggle_cmd = mock_snacks_provider.simple_toggle:get_call(1).refs[1]
      assert.are.equal("claude", toggle_cmd)
    end)
  end)

  describe("custom table provider functionality", function()
    describe("valid custom provider", function()
      it("should call setup method during terminal wrapper setup", function()
        local setup_spy = spy.new(function() end)
        local custom_provider = {
          setup = setup_spy,
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = spy.new(function() end),
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            return true
          end),
        }

        terminal_wrapper.setup({ provider = custom_provider })

        setup_spy:was_called(1)
        setup_spy:was_called_with(spy.matching.is_type("table"))
      end)

      it("should check is_available during open operation", function()
        local is_available_spy = spy.new(function()
          return true
        end)
        local open_spy = spy.new(function() end)
        local custom_provider = {
          setup = spy.new(function() end),
          open = open_spy,
          close = spy.new(function() end),
          simple_toggle = spy.new(function() end),
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = is_available_spy,
        }

        terminal_wrapper.setup({ provider = custom_provider })
        terminal_wrapper.open()

        is_available_spy:was_called()
        open_spy:was_called()
      end)

      it("should auto-generate toggle function if missing", function()
        local simple_toggle_spy = spy.new(function() end)
        local custom_provider = {
          setup = spy.new(function() end),
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = simple_toggle_spy,
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            return true
          end),
          -- Note: toggle function is intentionally missing
        }

        terminal_wrapper.setup({ provider = custom_provider })

        -- Verify that toggle function was auto-generated and calls simple_toggle
        assert.is_function(custom_provider.toggle)
        local test_env = {}
        local test_config = {}
        custom_provider.toggle("test_cmd", test_env, test_config)
        simple_toggle_spy:was_called(1)
        -- Check that the first argument (command string) is correct
        local call_args = simple_toggle_spy:get_call(1).refs
        assert.are.equal("test_cmd", call_args[1])
        assert.are.equal(3, #call_args) -- Should have 3 arguments
      end)

      it("should auto-generate _get_terminal_for_test function if missing", function()
        local custom_provider = {
          setup = spy.new(function() end),
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = spy.new(function() end),
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            return true
          end),
          -- Note: _get_terminal_for_test function is intentionally missing
        }

        terminal_wrapper.setup({ provider = custom_provider })

        -- Verify that _get_terminal_for_test function was auto-generated
        assert.is_function(custom_provider._get_terminal_for_test)
        assert.is_nil(custom_provider._get_terminal_for_test())
      end)

      it("should pass correct parameters to custom provider functions", function()
        local open_spy = spy.new(function() end)
        local simple_toggle_spy = spy.new(function() end)
        local focus_toggle_spy = spy.new(function() end)

        local custom_provider = {
          setup = spy.new(function() end),
          open = open_spy,
          close = spy.new(function() end),
          simple_toggle = simple_toggle_spy,
          focus_toggle = focus_toggle_spy,
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            return true
          end),
        }

        terminal_wrapper.setup({ provider = custom_provider })

        -- Test open with parameters
        terminal_wrapper.open({ split_side = "left" }, "test_args")
        open_spy:was_called()
        local open_call = open_spy:get_call(1)
        assert.is_string(open_call.refs[1]) -- cmd_string
        assert.is_table(open_call.refs[2]) -- env_table
        assert.is_table(open_call.refs[3]) -- effective_config

        -- Test simple_toggle with parameters
        terminal_wrapper.simple_toggle({ split_width_percentage = 0.4 }, "toggle_args")
        simple_toggle_spy:was_called()
        local toggle_call = simple_toggle_spy:get_call(1)
        assert.is_string(toggle_call.refs[1]) -- cmd_string
        assert.is_table(toggle_call.refs[2]) -- env_table
        assert.is_table(toggle_call.refs[3]) -- effective_config
      end)
    end)

    describe("fallback behavior", function()
      it("should fallback to native provider when is_available returns false", function()
        local custom_provider = {
          setup = spy.new(function() end),
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = spy.new(function() end),
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            return false
          end), -- Returns false
        }

        terminal_wrapper.setup({ provider = custom_provider })
        terminal_wrapper.open()

        -- Should use native provider instead
        mock_native_provider.open:was_called()
        custom_provider.open:was_not_called()
      end)

      it("should fallback to native provider when is_available throws error", function()
        local custom_provider = {
          setup = spy.new(function() end),
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = spy.new(function() end),
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            error("Availability check failed")
          end),
        }

        terminal_wrapper.setup({ provider = custom_provider })
        terminal_wrapper.open()

        -- Should use native provider instead
        mock_native_provider.open:was_called()
        custom_provider.open:was_not_called()
      end)
    end)

    describe("invalid provider rejection", function()
      it("should reject non-table providers", function()
        -- Make snacks provider unavailable to force fallback to native
        mock_snacks_provider.is_available = spy.new(function()
          return false
        end)
        mock_native_provider.open:reset() -- Reset the spy before the test

        terminal_wrapper.setup({ provider = "invalid_string" })

        -- Check that vim.notify was called with the expected warning about invalid value
        local notify_calls = vim.notify.calls
        local found_warning = false
        for _, call in ipairs(notify_calls) do
          local message = call.refs[1]
          if message and message:match("Invalid value for provider.*invalid_string") then
            found_warning = true
            break
          end
        end
        assert.is_true(found_warning, "Expected warning about invalid provider value")

        terminal_wrapper.open()

        -- Should fallback to native provider (since snacks is unavailable and invalid string was rejected)
        mock_native_provider.open:was_called()
      end)

      -- Snacks is available in these tests. An invalid value must leave the provider as it was, and the warning must
      -- name that provider: the default, "auto", picks Snacks when it is installed.
      describe("with Snacks available", function()
        ---The one warning that `setup` raised about the provider value.
        local function provider_warning()
          local warnings = {}
          for _, call in ipairs(vim.notify.calls) do
            local message = call.refs[1]
            if message and message:match("Invalid value for provider") then
              table.insert(warnings, message)
            end
          end
          assert.are.equal(1, #warnings, "expected one warning about the provider value")
          return warnings[1]
        end

        it("keeps the default provider, and the warning names it", function()
          terminal_wrapper.setup({ provider = "bogus" })
          terminal_wrapper.open()

          mock_snacks_provider.open:was_called(1) -- "auto" picks Snacks
          mock_native_provider.open:was_not_called()
          assert.are.equal(
            "claudecode.terminal.setup: Invalid value for provider: bogus. Keeping 'auto'.",
            provider_warning()
          )
        end)

        it("raises the warning at WARN level", function()
          terminal_wrapper.setup({ provider = "bogus" })

          local levels = {}
          for _, call in ipairs(vim.notify.calls) do
            if call.refs[1]:match("Invalid value for provider") then
              table.insert(levels, call.refs[2])
            end
          end
          assert.are.same({ vim.log.levels.WARN }, levels)
        end)

        it("keeps the provider that an earlier setup chose, and the warning names it", function()
          local mock_none_provider = {
            setup = spy.new(function() end),
            open = spy.new(function() end),
          }
          package.loaded["claudecode.terminal.none"] = mock_none_provider
          finally(function()
            package.loaded["claudecode.terminal.none"] = nil
          end)

          terminal_wrapper.setup({ provider = "none" })
          terminal_wrapper.setup({ provider = "bogus" })
          terminal_wrapper.open()

          mock_none_provider.open:was_called(1)
          mock_snacks_provider.open:was_not_called()
          mock_native_provider.open:was_not_called()
          assert.are.equal(
            "claudecode.terminal.setup: Invalid value for provider: bogus. Keeping 'none'.",
            provider_warning()
          )
        end)

        it("keeps a custom provider table that an earlier setup chose, and the warning says so", function()
          local custom_provider = {
            setup = spy.new(function() end),
            open = spy.new(function() end),
            close = spy.new(function() end),
            simple_toggle = spy.new(function() end),
            focus_toggle = spy.new(function() end),
            get_active_bufnr = spy.new(function()
              return nil
            end),
            is_available = spy.new(function()
              return true
            end),
          }
          terminal_wrapper.setup({ provider = custom_provider })
          terminal_wrapper.setup({ provider = 42 })
          terminal_wrapper.open()

          custom_provider.open:was_called(1)
          mock_snacks_provider.open:was_not_called()
          assert.are.equal(
            "claudecode.terminal.setup: Invalid value for provider: 42. Keeping the custom provider table.",
            provider_warning()
          )
        end)
      end)

      -- `setup` rejects these values, but `terminal.defaults` is public, so a caller can store one. `get_provider` then
      -- warns that it defaults to the native provider, and it must.
      describe("when terminal.defaults.provider holds a value that setup rejects", function()
        ---The warnings raised while `open` picks the provider.
        local function warnings_from_open()
          terminal_wrapper.open()
          local warnings = {}
          for _, call in ipairs(vim.notify.calls) do
            table.insert(warnings, call.refs[1])
          end
          return warnings
        end

        it("defaults to the native provider for an unknown name, as the warning says", function()
          terminal_wrapper.defaults.provider = "bogus"

          assert.are.same({ "Invalid provider configured: bogus. Defaulting to 'native'." }, warnings_from_open())
          mock_native_provider.open:was_called(1)
          mock_snacks_provider.open:was_not_called()
        end)

        it("defaults to the native provider for a value of another type, as the warning says", function()
          terminal_wrapper.defaults.provider = 42

          assert.are.same(
            { "Invalid provider type: number. Must be string or table. Defaulting to 'native'." },
            warnings_from_open()
          )
          mock_native_provider.open:was_called(1)
          mock_snacks_provider.open:was_not_called()
        end)

        it("names a stored value that is not a table by that value, when setup rejects a new one", function()
          terminal_wrapper.defaults.provider = 42
          terminal_wrapper.setup({ provider = "bogus" })

          local setup_warnings = {}
          for _, call in ipairs(vim.notify.calls) do
            if call.refs[1]:match("Invalid value for provider") then
              table.insert(setup_warnings, call.refs[1])
            end
          end
          assert.are.same(
            { "claudecode.terminal.setup: Invalid value for provider: bogus. Keeping '42'." },
            setup_warnings,
            "no custom provider table is stored, and the code uses native"
          )
        end)
      end)

      it("should reject providers missing required functions", function()
        local incomplete_provider = {
          setup = function() end,
          open = function() end,
          -- Missing other required functions
        }

        terminal_wrapper.setup({ provider = incomplete_provider })
        terminal_wrapper.open()

        -- Should fallback to native provider
        mock_native_provider.open:was_called()
      end)

      it("should reject providers with non-function required fields", function()
        local invalid_provider = {
          setup = function() end,
          open = "not_a_function", -- Invalid type
          close = function() end,
          simple_toggle = function() end,
          focus_toggle = function() end,
          get_active_bufnr = function()
            return 123
          end,
          is_available = function()
            return true
          end,
        }

        terminal_wrapper.setup({ provider = invalid_provider })
        terminal_wrapper.open()

        -- Should fallback to native provider
        mock_native_provider.open:was_called()
      end)
    end)

    describe("wrapper function invocations", function()
      it("should properly invoke all wrapper functions with custom provider", function()
        local custom_provider = {
          setup = spy.new(function() end),
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = spy.new(function() end),
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 456
          end),
          is_available = spy.new(function()
            return true
          end),
        }

        terminal_wrapper.setup({ provider = custom_provider })

        -- Test all wrapper functions
        terminal_wrapper.open()
        custom_provider.open:was_called()

        terminal_wrapper.close()
        custom_provider.close:was_called()

        terminal_wrapper.simple_toggle()
        custom_provider.simple_toggle:was_called()

        terminal_wrapper.focus_toggle()
        custom_provider.focus_toggle:was_called()

        local bufnr = terminal_wrapper.get_active_terminal_bufnr()
        custom_provider.get_active_bufnr:was_called()
        assert.are.equal(456, bufnr)
      end)

      describe("hide_float", function()
        local function provider_with(overrides)
          return vim.tbl_extend("force", {
            setup = spy.new(function() end),
            open = spy.new(function() end),
            close = spy.new(function() end),
            simple_toggle = spy.new(function() end),
            focus_toggle = spy.new(function() end),
            get_active_bufnr = spy.new(function()
              return 456
            end),
            is_available = spy.new(function()
              return true
            end),
          }, overrides)
        end

        it("returns what the provider's hide_float returns", function()
          local hide_float = spy.new(function()
            return true
          end)
          terminal_wrapper.setup({ provider = provider_with({ hide_float = hide_float }) })

          assert.is_true(terminal_wrapper.hide_float())
          hide_float:was_called(1)
        end)

        it("passes the tab to the provider", function()
          local hide_float = spy.new(function()
            return true
          end)
          terminal_wrapper.setup({ provider = provider_with({ hide_float = hide_float }) })

          assert.is_true(terminal_wrapper.hide_float(3))
          hide_float:was_called_with(3)
        end)

        it("returns false when the provider hid nothing", function()
          terminal_wrapper.setup({
            provider = provider_with({
              hide_float = function()
                return false
              end,
            }),
          })

          assert.is_false(terminal_wrapper.hide_float())
        end)

        it("returns false for a provider that has no hide_float", function()
          terminal_wrapper.setup({ provider = provider_with({}) })

          assert.is_false(terminal_wrapper.hide_float())
        end)
      end)

      it("should handle toggle function (legacy) correctly", function()
        local simple_toggle_spy = spy.new(function() end)
        local custom_provider = {
          setup = spy.new(function() end),
          open = spy.new(function() end),
          close = spy.new(function() end),
          simple_toggle = simple_toggle_spy,
          focus_toggle = spy.new(function() end),
          get_active_bufnr = spy.new(function()
            return 123
          end),
          is_available = spy.new(function()
            return true
          end),
        }

        terminal_wrapper.setup({ provider = custom_provider })

        -- Legacy toggle should call simple_toggle
        terminal_wrapper.toggle()
        simple_toggle_spy:was_called()
      end)
    end)
  end)

  describe("custom provider validation", function()
    it("should reject provider missing required functions", function()
      local invalid_provider = { setup = function() end } -- missing other functions
      terminal_wrapper.setup({ provider = invalid_provider })
      terminal_wrapper.open()

      -- Verify fallback to native provider
      mock_native_provider.open:was_called()
      -- Check that the warning was logged (vim.notify gets called with logger output)
      local notify_calls = vim.notify.calls
      local found_warning = false
      for _, call in ipairs(notify_calls) do
        local message = call.refs[1]
        if message and message:match("Invalid custom table provider.*missing required function") then
          found_warning = true
          break
        end
      end
      assert.is_true(found_warning, "Expected warning about missing required function")
    end)

    it("should handle provider availability check failures", function()
      local provider_with_error = {
        setup = function() end,
        open = function() end,
        close = function() end,
        simple_toggle = function() end,
        focus_toggle = function() end,
        get_active_bufnr = function()
          return 123
        end,
        is_available = function()
          error("test error")
        end,
      }

      vim.notify:reset()
      terminal_wrapper.setup({ provider = provider_with_error })
      terminal_wrapper.open()

      -- Verify graceful fallback to native provider
      mock_native_provider.open:was_called()

      -- Check that the warning was logged about availability error
      local notify_calls = vim.notify.calls
      local found_warning = false
      for _, call in ipairs(notify_calls) do
        local message = call.refs[1]
        if message and message:match("error checking availability") then
          found_warning = true
          break
        end
      end
      assert.is_true(found_warning, "Expected warning about availability check error")
    end)

    it("should validate provider function types", function()
      local invalid_provider = {
        setup = function() end,
        open = "not_a_function", -- Wrong type
        close = function() end,
        simple_toggle = function() end,
        focus_toggle = function() end,
        get_active_bufnr = function()
          return 123
        end,
        is_available = function()
          return true
        end,
      }

      vim.notify:reset()
      terminal_wrapper.setup({ provider = invalid_provider })
      terminal_wrapper.open()

      -- Should fallback to native provider
      mock_native_provider.open:was_called()

      -- Check for function type validation error
      local notify_calls = vim.notify.calls
      local found_error = false
      for _, call in ipairs(notify_calls) do
        local message = call.refs[1]
        if message and message:match("must be callable.*got.*string") then
          found_error = true
          break
        end
      end
      assert.is_true(found_error, "Expected error about function type validation")
    end)

    it("should verify fallback on availability check failure", function()
      local provider_unavailable = {
        setup = function() end,
        open = function() end,
        close = function() end,
        simple_toggle = function() end,
        focus_toggle = function() end,
        get_active_bufnr = function()
          return 123
        end,
        is_available = function()
          return false
        end, -- Provider says it's not available
      }

      vim.notify:reset()
      terminal_wrapper.setup({ provider = provider_unavailable })
      terminal_wrapper.open()

      -- Should use native provider
      mock_native_provider.open:was_called()

      -- Check for availability warning
      local notify_calls = vim.notify.calls
      local found_warning = false
      for _, call in ipairs(notify_calls) do
        local message = call.refs[1]
        if message and message:match("provider reports not available") then
          found_warning = true
          break
        end
      end
      assert.is_true(found_warning, "Expected warning about provider not available")
    end)

    it("should test auto-generated optional functions with working provider", function()
      local simple_toggle_called = false
      local provider_minimal = {
        setup = function() end,
        open = function() end,
        close = function() end,
        simple_toggle = function()
          simple_toggle_called = true
        end,
        focus_toggle = function() end,
        get_active_bufnr = function()
          return 123
        end,
        is_available = function()
          return true
        end,
        -- Missing toggle and _get_terminal_for_test functions
      }

      terminal_wrapper.setup({ provider = provider_minimal })

      -- Test auto-generated toggle function
      assert.is_function(provider_minimal.toggle)
      provider_minimal.toggle("test_cmd", { TEST = "env" }, { split_side = "left" })
      assert.is_true(simple_toggle_called)

      -- Test auto-generated _get_terminal_for_test function
      assert.is_function(provider_minimal._get_terminal_for_test)
      assert.is_nil(provider_minimal._get_terminal_for_test())
    end)

    it("should handle edge case where provider returns nil for required function", function()
      local provider_with_nil_function = {
        setup = function() end,
        open = function() end,
        close = nil, -- Explicitly nil instead of missing
        simple_toggle = function() end,
        focus_toggle = function() end,
        get_active_bufnr = function()
          return 123
        end,
        is_available = function()
          return true
        end,
      }

      vim.notify:reset()
      terminal_wrapper.setup({ provider = provider_with_nil_function })
      terminal_wrapper.open()

      -- Should fallback to native provider
      mock_native_provider.open:was_called()

      -- Check for missing function error
      local notify_calls = vim.notify.calls
      local found_error = false
      for _, call in ipairs(notify_calls) do
        local message = call.refs[1]
        if message and message:match("missing required function.*close") then
          found_error = true
          break
        end
      end
      assert.is_true(found_error, "Expected error about missing close function")
    end)
  end)
end)
