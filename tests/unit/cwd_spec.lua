require("tests.busted_setup")

describe("The git root lookup", function()
  local cwd, temp_dir, dir
  local saved = {}
  local git_calls, git_runs

  -- Stands in for vim.fn.systemlist. `outcome` is what git printed and how it ended. A run is a call that did not raise:
  -- the real function starts the process only then.
  local function stub_git(outcome)
    vim.fn.systemlist = function(command)
      git_calls[#git_calls + 1] = command
      git_runs = git_runs + 1
      vim.v.shell_error = outcome.exit_code
      return outcome.lines
    end
  end

  before_each(function()
    package.loaded["claudecode.cwd"] = nil
    cwd = require("claudecode.cwd")
    temp_dir = require("tests.helpers.temp_dir")
    dir = temp_dir.new()
    git_calls, git_runs = {}, 0
    saved.systemlist, saved.shell_error, saved.finddir = vim.fn.systemlist, vim.v.shell_error, vim.fn.finddir
    saved.shellescape = vim.fn.shellescape
  end)

  after_each(function()
    vim.fn.systemlist, vim.v.shell_error, vim.fn.finddir = saved.systemlist, saved.shell_error, saved.finddir
    vim.fn.shellescape = saved.shellescape
    temp_dir.remove(dir)
  end)

  it("runs git rev-parse once and returns the root it printed", function()
    stub_git({ lines = { dir }, exit_code = 0 })

    assert.equals(dir, cwd.git_root(dir))

    assert.equals(1, git_runs, vim.inspect(git_calls))
    assert.same({ "git", "-C", dir, "rev-parse", "--show-toplevel" }, git_calls[1])
  end)

  it("runs git rev-parse once for a folder that is not in a repository, then walks up to find a .git folder", function()
    stub_git({ lines = { "fatal: not a git repository" }, exit_code = 128 })
    assert(os.execute("mkdir -p " .. temp_dir.quote(dir .. "/sub/deeper")))

    -- A TMPDIR that sits inside a repository (a checkout, say) has a `.git` folder above `dir`, and the walk finds it.
    -- So the lookup may find that repository, but never one inside `dir`.
    local found = cwd.git_root(dir .. "/sub/deeper")
    assert.is_true(
      found == nil or found:sub(1, #dir) ~= dir,
      "no repository inside " .. dir .. ", found " .. tostring(found)
    )
    assert.equals(1, git_runs, vim.inspect(git_calls))

    assert(os.execute("mkdir -p " .. temp_dir.quote(dir .. "/.git")))
    assert.equals(dir, cwd.git_root(dir .. "/sub/deeper"))
    assert.equals(2, git_runs, vim.inspect(git_calls))
  end)

  it("runs git rev-parse as a shell string, once, when systemlist refuses a list", function()
    vim.fn.shellescape = function(text)
      return "'" .. text .. "'"
    end
    vim.fn.systemlist = function(command)
      git_calls[#git_calls + 1] = command
      if type(command) == "table" then
        error("E475: Invalid argument: expected String")
      end
      git_runs = git_runs + 1
      vim.v.shell_error = 0
      return { dir }
    end

    assert.equals(dir, cwd.git_root(dir))

    assert.equals(1, git_runs, vim.inspect(git_calls))
    assert.equals("string", type(git_calls[#git_calls]))
  end)

  it("does not run git for a folder that does not exist", function()
    stub_git({ lines = { dir }, exit_code = 0 })

    assert.is_nil(cwd.git_root(dir .. "/missing"))

    assert.equals(0, #git_calls)
  end)

  describe("with text that names no folder and holds backticks", function()
    local saved_expand, expanded

    before_each(function()
      saved_expand, expanded = vim.fn.expand, {}
      -- `vim.fn.expand` runs text between backticks as a shell command, so none of this text may reach it.
      vim.fn.expand = function(text)
        expanded[#expanded + 1] = text
        return text
      end
    end)

    after_each(function()
      vim.fn.expand = saved_expand
    end)

    it("does not expand or run git for a start folder from a terminal buffer name", function()
      stub_git({ lines = { dir }, exit_code = 0 })

      assert.is_nil(cwd.git_root("term://" .. dir .. "/`touch pwned`//123:"))

      assert.same({}, expanded)
      assert.equals(0, #git_calls)
    end)

    it("does not expand a root that git printed and that names no folder", function()
      stub_git({ lines = { dir .. "/`touch pwned`" }, exit_code = 0 })

      local found = cwd.git_root(dir)

      assert.same({}, expanded)
      assert.is_true(found == nil or vim.fn.isdirectory(found) == 1, tostring(found))
      assert.is_nil(found and found:find("`", 1, true))
    end)
  end)

  it("expands a leading ~, $VAR or ${VAR} and leaves the rest as written", function()
    local home = os.getenv("HOME")
    local path = os.getenv("PATH")
    assert.equals(home, cwd.expand_leading("~"))
    assert.equals(home .. "/`id`", cwd.expand_leading("~/`id`"))
    assert.equals(path .. "/x", cwd.expand_leading("$PATH/x"))
    assert.equals(path .. "/x", cwd.expand_leading("${PATH}/x"))
    assert.equals("/a/`id`/$PATH/*", cwd.expand_leading("/a/`id`/$PATH/*"))
    assert.equals("~user/x", cwd.expand_leading("~user/x"))
    assert.equals("$CLAUDECODE_UNSET_VAR_FOR_TEST/x", cwd.expand_leading("$CLAUDECODE_UNSET_VAR_FOR_TEST/x"))
  end)

  it("runs git rev-parse once for each lookup that resolve makes with git_repo_cwd", function()
    stub_git({ lines = { dir }, exit_code = 0 })

    assert.equals(dir, cwd.resolve({ git_repo_cwd = true }, { file_dir = dir, cwd = dir }))

    assert.equals(1, git_runs, vim.inspect(git_calls))
  end)
end)
