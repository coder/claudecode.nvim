if vim == nil or vim.fn.has("nvim") ~= 1 then
  describe("$TMUX in the native Claude terminal", function()
    pending("needs a real Neovim")
  end)
  return
end

if vim.fn.has("win32") == 1 then
  describe("$TMUX in the native Claude terminal", function()
    pending("needs a POSIX shell")
  end)
  return
end

-- With $TMUX set, Claude wraps its OSC 52 copy in tmux's DCS passthrough. Neovim's terminal emulator does not know the
-- wrapper and prints the base64 over the prompt. A real child process reports here which $TMUX it got.
describe("$TMUX in the native Claude terminal", function()
  local terminal = require("claudecode.terminal")
  local root, saved_tmux

  before_each(function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    saved_tmux = vim.env.TMUX
  end)

  after_each(function()
    terminal.close()
    vim.env.TMUX = saved_tmux
    terminal.setup({ provider = "native" }, nil, {})
    vim.cmd("silent! only!")
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(root, "rf")
  end)

  --- Opens the terminal with a script in place of Claude, and returns what the script saw.
  ---@param user_env table The user's `env` option
  ---@return string
  local function tmux_in_child(user_env)
    local script, report = root .. "/claude", root .. "/report"
    vim.fn.writefile({
      "#!/bin/sh",
      'printf "%s\\n" "TMUX=${TMUX-unset}" > "$0.tmp"',
      'mv "$0.tmp" "' .. report .. '"',
      "exec sleep 30",
    }, script)
    vim.fn.setfperm(script, "rwx------")
    terminal.setup({ provider = "native" }, script, user_env)
    terminal.open()
    assert.is_true(
      vim.wait(5000, function()
        return vim.fn.filereadable(report) == 1
      end, 10),
      "the child reported its environment"
    )
    return vim.fn.readfile(report)[1]
  end

  it("is empty when Neovim runs inside tmux", function()
    vim.env.TMUX = "/tmp/tmux-1000/default,1,0"
    assert.are.equal("TMUX=", tmux_in_child({}))
    assert.are.equal("/tmp/tmux-1000/default,1,0", vim.env.TMUX)
  end)

  it("stays unset when Neovim runs outside tmux", function()
    vim.env.TMUX = nil
    assert.are.equal("TMUX=unset", tmux_in_child({}))
  end)

  it("takes the value of the user's env option", function()
    vim.env.TMUX = "/tmp/tmux-1000/default,1,0"
    assert.are.equal("TMUX=/tmp/other,2,0", tmux_in_child({ TMUX = "/tmp/other,2,0" }))
  end)
end)
