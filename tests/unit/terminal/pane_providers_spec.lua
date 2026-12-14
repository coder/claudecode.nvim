-- Tests for the multiplexer pane providers (`rex`, `ghostty`) and the pane core they share.
-- Each `rex`, `osascript` or `ps` run goes to a fake process table: the test records its argv and stdin and answers it.
require("tests.busted_setup")

describe("multiplexer pane providers", function()
  local original_vim
  local runs -- every program the provider ran: { argv = {...}, input = "..." }
  local responder -- function(argv, input) -> code, stdout, stderr
  local notifications
  local autocmds
  local warnings
  local stopped -- jobs that were stopped
  local tempfiles -- every file vim.fn.tempname named
  local scheduled -- nil: vim.schedule runs the callback at once; a list: it queues it for `next_tick`
  local in_editor -- provider name -> whether a Claude that it started in a Neovim terminal still runs

  local ENV_LOADER = 'set -a; . "$0"; set +a; rm -f -- "$0"; exec "$@"'

  local function read_file(path)
    local file = io.open(path, "r")
    if not file then
      return nil
    end
    local content = file:read("*a")
    file:close()
    return content
  end

  ---Loads the provider module again, as a plugin reload does.
  local function reload(name)
    for _, module in ipairs({ "pane", "rex", "ghostty" }) do
      package.loaded["claudecode.terminal." .. module] = nil
    end
    return require("claudecode.terminal." .. name)
  end

  ---The env file that the `/bin/sh` wrapper in `argv` loads.
  local function env_file_of(argv)
    for i, arg in ipairs(argv) do
      if arg == "/bin/sh" then
        return argv[i + 3]
      end
    end
  end

  local function joined(run)
    return table.concat(run.argv, " ")
  end

  ---The runs whose argv contains `word` as one element.
  local function runs_with(word)
    local found = {}
    for _, run in ipairs(runs) do
      for _, arg in ipairs(run.argv) do
        if arg == word then
          found[#found + 1] = run
          break
        end
      end
    end
    return found
  end

  local function has_arg(run, value)
    for _, arg in ipairs(run.argv) do
      if arg == value then
        return true
      end
    end
    return false
  end

  ---Runs what vim.schedule queued, as the next turn of the event loop does.
  local function next_tick()
    local queued = scheduled
    scheduled = {}
    for _, callback in ipairs(queued) do
      callback()
    end
  end

  local function split_lines(text)
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
      lines[#lines + 1] = line
    end
    return lines
  end

  before_each(function()
    original_vim = _G.vim
    runs, notifications, autocmds, warnings, stopped, tempfiles = {}, {}, {}, {}, {}, {}
    scheduled = nil
    _G.claudecode_pane_handles = nil
    responder = function()
      return 0, "", ""
    end

    local jobs, next_job = {}, 1
    _G.vim = {
      env = { REX_SESSION = "session:s", REX_BLOCK = "block:nvim", PATH = "/nvim/path", TERM_PROGRAM = "ghostty" },
      log = { levels = { DEBUG = 0, INFO = 1, WARN = 2, ERROR = 3 } },
      notify = function(msg, level)
        notifications[#notifications + 1] = { msg = msg, level = level }
      end,
      schedule = function(callback)
        if scheduled then
          scheduled[#scheduled + 1] = callback
        else
          callback()
        end
      end,
      json = { encode = _G.json_encode, decode = _G.json_decode },
      list_extend = function(dst, src)
        for _, v in ipairs(src) do
          dst[#dst + 1] = v
        end
        return dst
      end,
      tbl_keys = function(t)
        local keys = {}
        for k in pairs(t) do
          keys[#keys + 1] = k
        end
        return keys
      end,
      trim = function(s)
        return (s:gsub("^%s+", ""):gsub("%s+$", ""))
      end,
      api = {
        nvim_create_augroup = function(name)
          return name
        end,
        nvim_create_autocmd = function(event, opts)
          autocmds[#autocmds + 1] = { event = event, opts = opts }
        end,
      },
      fn = {
        getpid = function()
          return 4242
        end,
        getcwd = function()
          return "/project"
        end,
        tempname = function()
          local path = os.tmpname()
          tempfiles[#tempfiles + 1] = path
          return path
        end,
        exepath = function(name)
          return name == "claude" and "/bin/claude" or ""
        end,
        executable = function()
          return 1
        end,
        has = function(feature)
          return feature == "mac" and 1 or 0
        end,
        jobstart = function(argv, opts)
          local id = next_job
          next_job = next_job + 1
          jobs[id] = { argv = argv, opts = opts, input = nil }
          return id
        end,
        chansend = function(id, data)
          jobs[id].input = (jobs[id].input or "") .. data
        end,
        chanclose = function() end,
        jobstop = function(id)
          stopped[#stopped + 1] = id
        end,
        jobwait = function(ids)
          local job = jobs[ids[1]]
          runs[#runs + 1] = { argv = job.argv, input = job.input }
          local code, stdout, stderr = responder(job.argv, job.input)
          if code >= 0 then
            job.opts.on_stdout(ids[1], split_lines(stdout or ""))
            job.opts.on_stderr(ids[1], split_lines(stderr or ""))
          end
          return { code }
        end,
      },
    }

    in_editor = {}
    package.loaded["claudecode.terminal.owned"] = {
      NATIVE_MARK = "claudecode_native_terminal",
      SNACKS_MARK = "claudecode_snacks_terminal",
      stop_other = function(_, provider_name)
        local running = in_editor[provider_name]
        in_editor[provider_name] = nil
        return running == true
      end,
    }
    package.loaded["claudecode.logger"] = {
      debug = function() end,
      info = function() end,
      error = function() end,
      warn = function(_, msg)
        warnings[#warnings + 1] = msg
      end,
    }
    for _, name in ipairs({ "pane", "rex", "ghostty" }) do
      package.loaded["claudecode.terminal." .. name] = nil
    end
  end)

  after_each(function()
    _G.vim = original_vim
    _G.claudecode_pane_handles = nil
    package.loaded["claudecode.logger"] = nil
    package.loaded["claudecode.terminal.owned"] = nil
    for _, path in ipairs(tempfiles) do
      os.remove(path)
    end
  end)

  describe("run", function()
    it("stops a program that Ctrl-C interrupted, and one that timed out", function()
      local pane = require("claudecode.terminal.pane")
      responder = function()
        return -2
      end
      local code, stdout, stderr = pane.run({ "slow" })
      assert.are.same({ -1, "", "slow was interrupted" }, { code, stdout, stderr })
      responder = function()
        return -1
      end
      code, stdout, stderr = pane.run({ "slow" })
      assert.are.same({ -1, "", "slow timed out" }, { code, stdout, stderr })
      assert.are.same({ 1, 2 }, stopped)
    end)
  end)

  local config = { split_side = "right", split_width_percentage = 0.4, auto_close = true, cwd = nil }

  describe("rex", function()
    local rex
    -- The fake Rex server: one block per label, with its placement, and the block zoomed in their window.
    local blocks
    local zoomed
    -- The session that `rex block inspect` gives for Neovim's block, or nil when the lookup fails.
    local session_lookup

    before_each(function()
      blocks, zoomed, session_lookup = {}, nil, "session:looked-up"
      responder = function(argv, input)
        local command = argv[3]
        if command == "split" then
          blocks["block:claude"] = "placed"
          return 0, '{"anchor_id":"block:nvim","block_ids":["block:claude"],"split_ids":["split:1"],"revision":2}'
        elseif command == "block" and argv[4] == "inspect" and argv[5] ~= "-s" then
          -- The session lookup for Neovim's own block, which names no session.
          if session_lookup == nil then
            return 1, "", "no server"
          end
          return 0, '{"session_id":"' .. session_lookup .. '","block":{"block_id":"' .. argv[5] .. '"}}'
        elseif command == "block" and argv[4] == "inspect" then
          local placement = blocks[argv[7]]
          if placement == nil then
            return 1, "", "not found"
          end
          local window = placement == "placed" and '"window:w"' or "null"
          return 0,
            '{"block":{"block_id":"' .. argv[7] .. '","placement":"' .. placement .. '","window_id":' .. window .. "}}"
        elseif command == "window" and argv[4] == "inspect" then
          return 0, '{"window_id":"window:w"' .. (zoomed and (',"zoomed_block_id":"' .. zoomed .. '"') or "") .. "}"
        elseif command == "block" and argv[4] == "ls" then
          local list = {}
          for id in pairs(blocks) do
            list[#list + 1] = '{"block_id":"' .. id .. '","label":"claudecode:4242"}'
          end
          return 0, '{"blocks":[' .. table.concat(list, ",") .. "]}"
        elseif command == "block" and argv[4] == "close" then
          blocks[argv[7]] = nil
        elseif command == "api" then
          local params = _G.json_decode(argv[8])
          if argv[7] == "session.zoom_block" then
            zoomed = params.zoom and params.block_id or nil
            return 0, "", ""
          end
          blocks[params.block_id] = argv[7] == "session.detach_block" and "detached" or "placed"
        end
        return 0, "", ""
      end
      rex = require("claudecode.terminal.rex")
      rex.setup(config)
    end)

    it("is available only inside Rex", function()
      assert.is_true(rex.is_available())
      vim.env.REX_BLOCK = nil
      assert.is_false(rex.is_available())
    end)

    describe("without REX_SESSION, as Rex 1.0 starts a terminal (#620)", function()
      before_each(function()
        vim.env.REX_SESSION = nil
      end)

      ---The session lookups: `rex block inspect` of Neovim's block, without -s.
      local function lookups()
        local found = {}
        for _, run in ipairs(runs) do
          if run.argv[3] == "block" and run.argv[4] == "inspect" and run.argv[5] == "block:nvim" then
            found[#found + 1] = run
          end
        end
        return found
      end

      it("is available from REX_BLOCK alone, without asking Rex", function()
        assert.is_true(rex.is_available())
        assert.are.equal(0, #runs)
        vim.env.REX_BLOCK = ""
        assert.is_false(rex.is_available())
      end)

      it("asks Rex once for the session of Neovim's block and uses it for every command", function()
        rex.open("claude", {}, config, true)
        rex.simple_toggle("claude", {}, config)
        rex.simple_toggle("claude", {}, config)
        assert.is_true(rex.send_text("hello", true))

        local lookup = lookups()
        assert.are.equal(1, #lookup)
        assert.are.equal("rex --autostart=false block inspect block:nvim --json", joined(lookup[1]))
        local split = runs_with("split")[1]
        assert.is_true(has_arg(split, "session:looked-up"))
        assert.is_true(has_arg(split, "block:nvim"))
        for _, run in ipairs(runs) do
          if has_arg(run, "-s") then
            assert.is_true(has_arg(run, "session:looked-up"), joined(run))
          end
        end
      end)

      it("starts nothing and names no session while Rex cannot say, and keeps the session once Rex does", function()
        session_lookup = nil
        rex.open("claude", {}, config, true)
        assert.are.equal(0, #runs_with("split"))
        for _, run in ipairs(runs) do
          assert.is_false(has_arg(run, "-s"), joined(run))
        end
        assert.is_truthy(notifications[#notifications].msg:find("did not name the session of REX_BLOCK", 1, true))

        session_lookup = "session:looked-up"
        rex.open("claude", {}, config, true)
        assert.is_true(has_arg(runs_with("split")[1], "session:looked-up"))
        local asked = #lookups()
        assert.is_true(rex.send_text("hello", true))
        assert.are.equal(asked, #lookups())
        assert.is_true(has_arg(runs_with("send")[1], "session:looked-up"))
      end)

      it("keeps a running pane, and asks Rex only for the session, while Rex cannot name it", function()
        rex.open("claude", {}, config, true)
        package.loaded["claudecode.terminal.rex"] = nil
        package.loaded["claudecode.terminal.pane"] = nil
        rex = require("claudecode.terminal.rex")
        rex.setup(config)
        session_lookup = nil
        local before = #runs

        rex.open("claude", {}, config, true)
        rex.close()
        assert.is_false(rex.send_text("hello", true))

        assert.are.equal("placed", blocks["block:claude"])
        assert.are.equal(1, #runs_with("split"))
        for i = before + 1, #runs do
          assert.is_false(has_arg(runs[i], "-s"), joined(runs[i]))
        end
        assert.are.equal(#runs - before, #lookups() - 1)
      end)
    end)

    it("splits Neovim's block with the placement and runs Neovim's claude with the env from a file", function()
      rex.open("claude --resume", { CLAUDE_CODE_SSE_PORT = "1234", ENABLE_IDE_INTEGRATION = "true" }, config, true)

      local split = runs_with("split")[1]
      local env_file = env_file_of(split.argv)
      assert.are.same({
        "rex",
        "--autostart=false",
        "split",
        "-s",
        "session:s",
        "-b",
        "block:nvim",
        "--split=right",
        "--ratio",
        "40",
        "--focus=true",
        "--label",
        "claudecode:4242",
        "--cwd",
        "/project",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        ENV_LOADER,
        env_file,
        "/bin/claude",
        "--resume",
      }, split.argv)
      assert.are.equal(tempfiles[1], env_file)
      assert.are.equal(
        "CLAUDE_CODE_SSE_PORT='1234'\nENABLE_IDE_INTEGRATION='true'\nPATH='/nvim/path'\n",
        read_file(env_file)
      )
      assert.are.equal("VimLeavePre", autocmds[1].event)
    end)

    it("quotes an apostrophe in an env value for the shell", function()
      rex.open("claude", { NOTE = "it's" }, config, true)
      local env_file = env_file_of(runs_with("split")[1].argv)
      assert.is_truthy(read_file(env_file):find("NOTE='it'\\''s'\n", 1, true))
    end)

    it("refuses an env name the shell cannot set", function()
      rex.open("claude", { ["BAD NAME"] = "x" }, config, true)
      assert.are.equal(0, #runs_with("split"))
      assert.are.equal(vim.log.levels.ERROR, notifications[1].level)
      assert.is_truthy(notifications[1].msg:match("BAD NAME"))
    end)

    it("keeps the block open after Claude exits when auto_close is false", function()
      rex.open("claude", {}, { split_side = "left", split_width_percentage = 0.3, auto_close = false }, false)
      local split = runs_with("split")[1]
      assert.is_true(has_arg(split, "--keep-open"))
      assert.is_true(has_arg(split, "--split=left"))
      assert.is_true(has_arg(split, "--focus=false"))
    end)

    it("focuses a running block instead of starting another", function()
      rex.open("claude", {}, config, true)
      rex.open("claude", {}, config, true)
      assert.are.equal(1, #runs_with("split"))
      assert.are.equal("rex --autostart=false focus -s session:s block:claude", joined(runs_with("focus")[1]))
    end)

    it("detaches the block to hide it and places it beside Neovim again to show it", function()
      rex.open("claude", {}, config, true)
      rex.simple_toggle("claude", {}, config)
      assert.are.equal("detached", blocks["block:claude"])

      rex.simple_toggle("claude", {}, config)
      assert.are.equal("placed", blocks["block:claude"])
      local move = runs_with("session.move_block")[1]
      local params = _G.json_decode(move.argv[8])
      assert.are.equal("block:nvim", params.anchor_block_id)
      assert.are.equal("after", params.side)
      assert.are.equal(0.6, params.ratio)
      assert.are.equal(1, #runs_with("split"))
    end)

    it("puts a left pane before Neovim with its own share as the ratio", function()
      local left = { split_side = "left", split_width_percentage = 0.3, auto_close = true }
      rex.open("claude", {}, left, true)
      rex.simple_toggle("claude", {}, left)
      rex.simple_toggle("claude", {}, left)
      local params = _G.json_decode(runs_with("session.move_block")[1].argv[8])
      assert.are.equal("before", params.side)
      assert.are.equal(0.3, params.ratio)
    end)

    it(
      "leaves ensure_visible to the dispatcher, whose open without focus shows a hidden block or starts one",
      function()
        assert.is_nil(rex.ensure_visible)
        rex.open("claude", {}, config, false)
        assert.is_true(has_arg(runs_with("split")[1], "--focus=false"))
        rex.simple_toggle("claude", {}, config)
        local focus_runs = #runs_with("focus")
        rex.open("claude", {}, config, false)
        assert.are.equal("placed", blocks["block:claude"])
        assert.are.equal(focus_runs, #runs_with("focus"))
        assert.are.equal(1, #runs_with("split"))
      end
    )

    it("keeps the block and starts no other when Rex does not answer", function()
      rex.open("claude", {}, config, true)
      local inner = responder
      responder = function(argv, input)
        if argv[3] == "block" and argv[4] == "inspect" then
          return 1, "", "Error: connect: connection refused"
        end
        return inner(argv, input)
      end
      rex.open("claude", {}, config, true)
      rex.simple_toggle("claude", {}, config)
      assert.are.equal(1, #runs_with("split"))
      assert.are.equal("placed", blocks["block:claude"])
      assert.are.equal(vim.log.levels.WARN, notifications[1].level)
      responder = inner
      rex.simple_toggle("claude", {}, config)
      assert.are.equal("detached", blocks["block:claude"])
    end)

    it("counts a block under Neovim's zoom as hidden, and undoes the zoom to show it", function()
      rex.open("claude", {}, config, true)
      zoomed = "block:nvim"
      rex.open("claude", {}, config, false)
      assert.is_nil(zoomed)
      assert.are.equal("placed", blocks["block:claude"])
      assert.are.equal(0, #runs_with("session.move_block"))
      -- Claude's own zoom does not hide it.
      zoomed = "block:claude"
      rex.simple_toggle("claude", {}, config)
      assert.are.equal("detached", blocks["block:claude"])
    end)

    it("passes Neovim's CLAUDE_CONFIG_DIR, where the lock file is", function()
      vim.env.CLAUDE_CONFIG_DIR = "/home/me/.claude-work"
      rex.open("claude", {}, config, true)
      local env_file = env_file_of(runs_with("split")[1].argv)
      assert.is_truthy(read_file(env_file):find("CLAUDE_CONFIG_DIR='/home/me/.claude-work'\n", 1, true))
    end)

    it("starts a new block when Claude's block is gone", function()
      rex.open("claude", {}, config, true)
      blocks = {}
      rex.open("claude", {}, config, true)
      assert.are.equal(2, #runs_with("split"))
    end)

    it("adopts the block a reloaded plugin started, by its label", function()
      blocks["block:old"] = "placed"
      rex.simple_toggle("claude", {}, config)
      assert.are.equal(0, #runs_with("split"))
      assert.are.equal("detached", blocks["block:old"])
    end)

    it("types the same bytes as the native terminal", function()
      rex.open("claude", {}, config, true)
      assert.is_true(rex.send_text("hello", true))
      assert.is_true(rex.send_text("a\nb", false))
      local sends = runs_with("send")
      assert.are.equal("rex --autostart=false send -s session:s -b block:claude", joined(sends[1]))
      assert.are.equal("hello\r", sends[1].input)
      assert.are.equal("\27[200~a\nb\27[201~", sends[2].input)
    end)

    it("does not send without a running block", function()
      assert.is_false(rex.send_text("hello", true))
      assert.are.equal(0, #runs_with("send"))
      assert.is_truthy(warnings[1]:match("no Claude rex pane"))
    end)

    it("closes the block on close and when Neovim exits", function()
      rex.open("claude", {}, config, true)
      rex.close()
      assert.is_nil(blocks["block:claude"])

      rex.open("claude", {}, config, true)
      autocmds[#autocmds].opts.callback()
      assert.is_nil(blocks["block:claude"])
    end)

    it("keeps the block when Rex does not close it, and closes it on the next close", function()
      rex.open("claude", {}, config, true)
      local inner = responder
      responder = function(argv, input)
        if argv[3] == "block" and argv[4] == "close" then
          return 1, "", "Error: request timed out"
        end
        return inner(argv, input)
      end
      rex.close()
      assert.are.equal("placed", blocks["block:claude"])
      assert.are.equal(vim.log.levels.WARN, notifications[1].level)
      responder = inner
      rex.close()
      assert.is_nil(blocks["block:claude"])
    end)

    it("starts one block when Neovim opens Claude while the first open looks for an adopted block", function()
      local inner = responder
      local reentered = false
      responder = function(argv, input)
        -- The lookup's answer, from before the callback runs.
        local code, stdout, stderr = inner(argv, input)
        if not reentered and argv[3] == "block" and argv[4] == "ls" then
          reentered = true
          rex.open("claude", {}, config, false)
        end
        return code, stdout, stderr
      end
      rex.open("claude", {}, config, true)
      assert.is_true(reentered)
      assert.are.equal(1, #runs_with("split"))
    end)

    it("closes a block that is gone without a status query when Neovim exits", function()
      rex.open("claude", {}, config, true)
      blocks = {}
      local before = #runs_with("inspect")
      autocmds[#autocmds].opts.callback()
      assert.are.equal(before, #runs_with("inspect"))
      assert.are.equal(1, #runs_with("close"))
    end)

    it("stops a Claude that the native or snacks provider started before the provider changed", function()
      in_editor.native = true
      rex.open("claude", {}, config, true)
      assert.is_nil(in_editor.native)
      assert.are.equal(1, #runs_with("split"))
      assert.is_truthy(notifications[1].msg:find("the native provider started, because the rex provider", 1, true))

      -- With no block, close stops one too.
      rex.close()
      in_editor.snacks = true
      rex.close()
      assert.is_nil(in_editor.snacks)
      assert.is_truthy(notifications[2].msg:find("the snacks provider started", 1, true))
    end)

    it("closes its block for another provider after a reload, and only once", function()
      rex.open("claude", {}, config, true)
      reload("rex")
      local pane = require("claudecode.terminal.pane")
      assert.is_true(pane.stop_saved("native"))
      assert.is_nil(blocks["block:claude"])
      assert.is_truthy(notifications[1].msg:find("the rex provider started, because the native provider", 1, true))
      assert.is_false(pane.stop_saved("native"))
      assert.are.equal(1, #runs_with("close"))
      -- The close stops no Claude of the native or snacks provider: that one is starting.
      rex.open("claude", {}, config, true)
      reload("rex")
      in_editor.native = true
      require("claudecode.terminal.pane").stop_saved("native")
      assert.is_true(in_editor.native)
    end)

    it("keeps the handle of a block that Rex did not close for another provider", function()
      rex.open("claude", {}, config, true)
      local inner = responder
      responder = function(argv, input)
        if argv[3] == "block" and argv[4] == "close" then
          return 1, "", "Error: request timed out"
        end
        return inner(argv, input)
      end
      -- It waited on Rex, so it says so, though the block runs on.
      assert.is_true(require("claudecode.terminal.pane").stop_saved("snacks"))
      assert.is_not_nil(_G.claudecode_pane_handles.rex)
      assert.is_nil(notifications[#notifications].msg:find("Stopped the Claude", 1, true))
    end)

    it("leaves Neovim's terminals alone when it shows a block that runs", function()
      rex.open("claude", {}, config, true)
      in_editor.native = true
      rex.open("claude", {}, config, true)
      assert.is_true(in_editor.native)
    end)

    it("reports a failed split", function()
      responder = function(argv)
        if argv[3] == "split" then
          return 1, "", "conflict: too many blocks"
        end
        return 1, "", ""
      end
      rex.open("claude", {}, config, true)
      assert.are.equal(vim.log.levels.ERROR, notifications[1].level)
      assert.is_truthy(notifications[1].msg:match("too many blocks"))
      -- No shell will load and delete the env file.
      assert.is_nil(read_file(tempfiles[1]))
    end)
  end)

  describe("ghostty", function()
    local ghostty
    local terminals -- id -> pid; 0 for a split whose program exited
    local zoom -- whether Neovim's split is zoomed over Claude's
    local spawn_code -- the exit code of the split script
    local layout -- the columns: Neovim alone (full), and Neovim and Claude side by side

    ---The script that runs inside `tell` Ghostty, which the outer script holds as a string for `run script`.
    local function script_of(run)
      local inner = (run.input or ""):match('run script "(.*)" with parameters argv')
      return inner and (inner:gsub("\\(.)", "%1")) or ""
    end

    local function osascript_runs(pattern)
      local found = {}
      for _, run in ipairs(runs_with("osascript")) do
        if script_of(run):find(pattern, 1, true) then
          found[#found + 1] = run
        end
      end
      return found
    end

    before_each(function()
      terminals, zoom, spawn_code = {}, false, 0
      layout = { full = 287, nvim = 143, claude = 143 }
      responder = function(argv, input)
        if argv[1] == "ps" then
          -- Neovim's server has no tty; its parent, the TUI, has one.
          if argv[5] == "4242" then
            return 0, "??       4000\n"
          end
          return 0, "ttys005  3999\n"
        elseif argv[1] == "stty" then
          -- Neovim fills `full` columns alone, and side by side Neovim, the divider and Claude share them. Ghostty does not
          -- resize the split that a zoom hides, so Claude keeps its width while zoomed.
          if argv[3] == "/dev/ttys005" then
            local alone = zoom or terminals["CLAUDE-ID"] == nil
            return 0, "68 " .. (alone and layout.full or layout.nvim) .. "\n"
          end
          return 0, "68 " .. layout.claude .. "\n"
        end
        if input:find("new surface configuration", 1, true) then
          if spawn_code ~= 0 then
            return spawn_code
          end
          terminals["CLAUDE-ID"] = 77
          return 0, "CLAUDE-ID\n/dev/ttys006\nNVIM-ID\n"
        elseif input:find("pid of terminal id", 1, true) then
          local pid = terminals[argv[3]]
          return 0, tostring(pid == nil and -1 or pid) .. "\n"
        elseif input:find("close terminal", 1, true) then
          terminals[argv[3]] = nil
        elseif input:find("toggle_split_zoom", 1, true) then
          zoom = not zoom
        end
        return 0, ""
      end
      ghostty = require("claudecode.terminal.ghostty")
      ghostty.setup(config)
    end)

    it("is available only in Ghostty on macOS", function()
      assert.is_true(ghostty.is_available())
      vim.env.TERM_PROGRAM = "WezTerm"
      assert.is_false(ghostty.is_available())
    end)

    it("is not available inside tmux, zellij, screen or another Neovim, whose tty no Ghostty terminal has", function()
      for _, name in ipairs({ "TMUX", "ZELLIJ", "STY", "NVIM" }) do
        vim.env[name] = "set"
        assert.is_false(ghostty.is_available(), name)
        vim.env[name] = nil
      end
      assert.is_true(ghostty.is_available())
    end)

    it("starts no second split when Neovim opens Claude again while the first split waits", function()
      local inner = responder
      local reentered = false
      responder = function(argv, input)
        if not reentered and (input or ""):find("new surface configuration", 1, true) then
          reentered = true
          ghostty.open("claude", {}, config, false)
        end
        return inner(argv, input)
      end
      ghostty.open("claude", {}, config, true)
      assert.are.equal(1, #osascript_runs("new surface configuration"))
    end)

    it("reads Neovim's pane split again, that split closed, or a nudged window as side by side", function()
      ghostty.open("claude", {}, config, true)
      ghostty.open("claude", {}, config, false)
      layout.nvim = 100
      ghostty.open("claude", {}, config, false)
      layout.nvim = 143
      ghostty.open("claude", {}, config, false)
      layout.nvim = 145
      ghostty.open("claude", {}, config, false)
      assert.is_false(zoom)
      assert.are.equal(0, #osascript_runs("toggle_split_zoom"))
    end)

    it("splits the terminal with Neovim's tty and passes every value as an argument", function()
      ghostty.open("claude --model 'opus 5'", { CLAUDE_CODE_SSE_PORT = "1234" }, config, true)

      local spawn = osascript_runs("new surface configuration")[1]
      local env_file = tempfiles[1]
      assert.are.same({
        "osascript",
        "-",
        "/dev/ttys005",
        "'/bin/sh' '-c' '" .. ENV_LOADER .. "' '" .. env_file .. "' '/bin/claude' '--model' 'opus 5'",
        "/project",
        "right",
        "0",
      }, spawn.argv)
      assert.are.equal("CLAUDE_CODE_SSE_PORT='1234'\nPATH='/nvim/path'\n", read_file(env_file))
      assert.is_truthy(script_of(spawn):find('application id "com.mitchellh.ghostty"', 1, true))
      -- Focus stays in the new split.
      assert.are.equal(0, #osascript_runs("focus terminal"))
    end)

    it("gives focus back to Neovim's terminal when opened without focus", function()
      ghostty.open("claude", {}, config, false)
      local focus = osascript_runs("focus terminal")[1]
      assert.are.equal("NVIM-ID", focus.argv[3])
    end)

    it("refuses an argument with an apostrophe, which Ghostty cannot start", function()
      ghostty.open('claude --append-system-prompt "it\'s"', {}, config, true)
      assert.are.equal(0, #osascript_runs("new surface configuration"))
      assert.is_truthy(notifications[1].msg:match("apostrophe"))
      assert.is_nil(read_file(tempfiles[1]))
    end)

    it("says how to allow the Automation prompt when the split times out", function()
      spawn_code = -1
      ghostty.open("claude", {}, config, true)
      assert.are.equal(vim.log.levels.ERROR, notifications[1].level)
      assert.is_truthy(notifications[1].msg:find("Privacy & Security > Automation", 1, true))
    end)

    it("zooms Neovim's split to hide Claude and zooms back to show it", function()
      ghostty.open("claude", {}, config, true)
      ghostty.simple_toggle("claude", {}, config)
      assert.is_true(zoom)
      ghostty.simple_toggle("claude", {}, config)
      assert.is_false(zoom)
      local zooms = osascript_runs("toggle_split_zoom")
      assert.are.equal(2, #zooms)
      assert.are.equal("NVIM-ID", zooms[1].argv[3])
      assert.are.equal(1, #osascript_runs("new surface configuration"))
    end)

    it("sees a zoom made with Ghostty's own key, and unzooms to show Claude", function()
      ghostty.open("claude", {}, config, true)
      zoom = true
      ghostty.simple_toggle("claude", {}, config)
      assert.is_false(zoom)
      assert.are.equal(1, #osascript_runs("toggle_split_zoom"))

      zoom = true
      ghostty.open("claude", {}, config, false)
      assert.is_false(zoom)
      assert.is_nil(ghostty.ensure_visible)
    end)

    it("follows a window resized while Claude is hidden and while it is shown", function()
      -- open without focus zooms back only a hidden Claude, so it shows which state the provider read.
      ghostty.open("claude", {}, config, true)
      ghostty.simple_toggle("claude", {}, config)
      assert.is_true(zoom)
      -- Narrower while zoomed: Neovim shrinks below its old region, the hidden Claude keeps 143 columns.
      layout = { full = 250, nvim = 124, claude = 143 }
      ghostty.open("claude", {}, config, false)
      assert.is_false(zoom)
      -- Shown again, Ghostty gives Claude its share of the narrower window.
      layout.claude = 125
      -- Much wider while side by side: both grow, Neovim past the old full width. Claude stays shown.
      layout = { full = 701, nvim = 350, claude = 350 }
      ghostty.open("claude", {}, config, false)
      assert.is_false(zoom)
      assert.are.equal(2, #osascript_runs("toggle_split_zoom"))
    end)

    it("keeps the split and starts no other when Ghostty does not answer", function()
      ghostty.open("claude", {}, config, true)
      local inner = responder
      responder = function(argv, input)
        if (input or ""):find("pid of terminal id", 1, true) then
          return 1, "", "execution error: Not authorized to send Apple events to Ghostty."
        end
        return inner(argv, input)
      end
      ghostty.open("claude", {}, config, true)
      ghostty.simple_toggle("claude", {}, config)
      assert.are.equal(1, #osascript_runs("new surface configuration"))
      assert.are.equal(0, #osascript_runs("toggle_split_zoom"))
      assert.are.equal(vim.log.levels.WARN, notifications[1].level)
    end)

    it("keeps its split across a plugin reload, and still closes it when Neovim exits", function()
      ghostty.open("claude", {}, config, true)
      ghostty = reload("ghostty")
      ghostty.setup(config)
      ghostty.simple_toggle("claude", {}, config)
      assert.are.equal(1, #osascript_runs("new surface configuration"))
      assert.is_true(zoom)
      autocmds[#autocmds].opts.callback()
      assert.is_nil(terminals["CLAUDE-ID"])
    end)

    it("forgets a split whose program exited", function()
      ghostty.open("claude", {}, config, true)
      terminals["CLAUDE-ID"] = 0
      ghostty.open("claude", {}, config, true)
      assert.are.equal(2, #osascript_runs("new surface configuration"))
    end)

    it("keeps a split whose program exited when auto_close is false, and closes it", function()
      local keep = { split_side = "right", split_width_percentage = 0.4, auto_close = false }
      ghostty.open("claude", {}, keep, true)
      assert.are.equal("1", osascript_runs("new surface configuration")[1].argv[7])
      terminals["CLAUDE-ID"] = 0
      ghostty.open("claude", {}, keep, true)
      assert.are.equal(1, #osascript_runs("new surface configuration"))
      ghostty.close()
      assert.is_nil(terminals["CLAUDE-ID"])
    end)

    it("sees a zoom over other splits in the tab, where Neovim fills more than its region", function()
      ghostty.open("claude", {}, config, true)
      ghostty.simple_toggle("claude", {}, config)
      responder = (function(inner)
        return function(argv, input)
          if argv[1] == "stty" and argv[3] == "/dev/ttys005" and zoom then
            return 0, "68 400\n"
          end
          return inner(argv, input)
        end
      end)(responder)
      ghostty.simple_toggle("claude", {}, config)
      assert.is_false(zoom)
    end)

    it("forgets a split that was closed", function()
      ghostty.open("claude", {}, config, true)
      terminals["CLAUDE-ID"] = nil
      assert.is_false(ghostty.send_text("hello", true))
    end)

    it("pastes the text and presses Enter only to submit", function()
      ghostty.open("claude", {}, config, true)
      assert.is_true(ghostty.send_text("a\nb", true))
      assert.is_true(ghostty.send_text("c", false))
      local inputs = osascript_runs("input text")
      assert.are.same({ "CLAUDE-ID", "a\nb" }, { inputs[1].argv[3], inputs[1].argv[4] })
      assert.is_truthy(script_of(inputs[1]):find('send key "enter"', 1, true))
      assert.is_nil(script_of(inputs[2]):find('send key "enter"', 1, true))
    end)

    it("does not launch Ghostty: it compiles the script that tells Ghostty only once Ghostty runs", function()
      ghostty.open("claude", {}, config, true)
      for _, run in ipairs(runs_with("osascript")) do
        local raw = run.input
        local check = raw:find('if not (application id "com.mitchellh.ghostty" is running) then error', 1, true)
        assert.is_truthy(check)
        assert.is_true(check < raw:find('run script "', 1, true))
        -- Outside the string, no `tell` names Ghostty.
        assert.is_nil(raw:find('tell application id "com.mitchellh.ghostty"', 1, true))
        assert.is_truthy(script_of(run):find('\ntell application id "com.mitchellh.ghostty"\n', 1, true))
      end
    end)

    it("keeps the split when Ghostty does not close it, and closes it on the next close", function()
      ghostty.open("claude", {}, config, true)
      local inner = responder
      responder = function(argv, input)
        if (input or ""):find("close terminal", 1, true) then
          return 1, "", "execution error: Ghostty got an error: AppleEvent timed out."
        end
        return inner(argv, input)
      end
      ghostty.close()
      assert.are.equal(77, terminals["CLAUDE-ID"])
      assert.are.equal(vim.log.levels.WARN, notifications[1].level)
      responder = inner
      ghostty.close()
      assert.is_nil(terminals["CLAUDE-ID"])
      assert.are.equal(1, #osascript_runs("new surface configuration"))
    end)

    it("closes the split that a close asked for while the split was starting", function()
      local inner = responder
      local closed_early = false
      responder = function(argv, input)
        if not closed_early and (input or ""):find("new surface configuration", 1, true) then
          closed_early = true
          ghostty.close()
        end
        return inner(argv, input)
      end
      ghostty.open("claude", {}, config, true)
      assert.is_nil(terminals["CLAUDE-ID"])
      assert.are.equal(1, #osascript_runs("close terminal"))
      ghostty.open("claude", {}, config, true)
      assert.are.equal(2, #osascript_runs("new surface configuration"))
    end)

    it("starts no split while a close waits, so the close cannot drop the new split's handle", function()
      ghostty.open("claude", {}, config, true)
      local inner = responder
      local reentered = false
      responder = function(argv, input)
        local code, stdout, stderr = inner(argv, input)
        if not reentered and (input or ""):find("close terminal", 1, true) then
          reentered = true
          ghostty.open("claude", {}, config, false)
        end
        return code, stdout, stderr
      end
      ghostty.close()
      assert.is_true(reentered)
      assert.are.equal(1, #osascript_runs("new surface configuration"))
      ghostty.open("claude", {}, config, true)
      assert.are.equal(2, #osascript_runs("new surface configuration"))
      ghostty.close()
      assert.is_nil(terminals["CLAUDE-ID"])
    end)

    it("sends nothing to a split that a close from a callback removed during the send's status query", function()
      ghostty.open("claude", {}, config, true)
      local inner = responder
      local reentered = false
      responder = function(argv, input)
        local code, stdout, stderr = inner(argv, input)
        if not reentered and (input or ""):find("pid of terminal id", 1, true) then
          reentered = true
          ghostty.close()
        end
        return code, stdout, stderr
      end
      assert.is_true(ghostty.send_text("hello", true))
      assert.is_true(reentered)
      -- The close waited for the send, then closed the split.
      assert.is_nil(terminals["CLAUDE-ID"])
      assert.are.equal(1, #osascript_runs("input text"))
      assert.is_false(ghostty.send_text("again", true))
      assert.are.equal(1, #osascript_runs("input text"))
    end)

    it("does not send while a split is starting", function()
      local inner = responder
      local sent
      responder = function(argv, input)
        if sent == nil and (input or ""):find("new surface configuration", 1, true) then
          sent = ghostty.send_text("early", true)
        end
        return inner(argv, input)
      end
      ghostty.open("claude", {}, config, true)
      assert.is_false(sent)
      assert.are.equal(0, #osascript_runs("input text"))
      assert.is_truthy(warnings[#warnings]:match("being opened or closed"))
    end)

    it("asks Ghostty once per turn of the event loop, and shows a hidden split once", function()
      scheduled = {}
      ghostty.open("claude", {}, config, true)
      ghostty.open("claude", {}, config, false)
      assert.are.equal(0, #osascript_runs("pid of terminal id"))
      next_tick()
      ghostty.simple_toggle("claude", {}, config)
      assert.is_true(zoom)
      next_tick()
      -- A tree add of three files: each send opens Claude without focus.
      for _ = 1, 3 do
        ghostty.open("claude", {}, config, false)
      end
      assert.is_false(zoom)
      assert.are.equal(2, #osascript_runs("pid of terminal id"))
      assert.are.equal(2, #osascript_runs("toggle_split_zoom"))
      next_tick()
      ghostty.open("claude", {}, config, false)
      assert.are.equal(3, #osascript_runs("pid of terminal id"))
    end)

    it("warns once per turn of the event loop when Ghostty does not answer", function()
      ghostty.open("claude", {}, config, true)
      scheduled = {}
      local inner = responder
      responder = function(argv, input)
        if (input or ""):find("pid of terminal id", 1, true) then
          return -1
        end
        return inner(argv, input)
      end
      for _ = 1, 3 do
        ghostty.open("claude", {}, config, false)
      end
      assert.are.equal(1, #osascript_runs("pid of terminal id"))
      assert.are.equal(1, #notifications)
    end)

    it("closes a split that the ghostty provider started when the rex provider starts Claude", function()
      ghostty.open("claude", {}, config, true)
      local rex = reload("rex")
      rex.setup(config)
      responder = (function(ghostty_responder)
        return function(argv, input)
          if argv[1] == "rex" then
            if argv[3] == "split" then
              return 0, '{"block_ids":["block:claude"]}'
            end
            return 0, '{"blocks":[]}'
          end
          return ghostty_responder(argv, input)
        end
      end)(responder)
      rex.open("claude", {}, config, true)
      assert.is_nil(terminals["CLAUDE-ID"])
      assert.is_nil(_G.claudecode_pane_handles.ghostty)
      assert.is_truthy(notifications[1].msg:find("the ghostty provider started, because the rex provider", 1, true))
    end)

    it("unzooms before it closes a hidden split", function()
      ghostty.open("claude", {}, config, true)
      ghostty.simple_toggle("claude", {}, config)
      ghostty.close()
      assert.are.equal(2, #osascript_runs("toggle_split_zoom"))
      assert.is_false(zoom)
      assert.is_nil(terminals["CLAUDE-ID"])
    end)
  end)
end)
