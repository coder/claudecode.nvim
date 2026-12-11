-- States in which Neovim refuses window changes, for the real-Neovim specs: the command-line window (E11) and textlock
-- (E565). A headless Neovim has no keyboard, so each state starts from nvim_feedkeys in "x" mode and runs the function
-- inside it: in a CmdwinEnter handler for the command-line window, in an <expr> mapping for textlock. Each function
-- raises what `fn` raised once Neovim is out of the state again. Neovim 0.13 lets window changes happen in the
-- command-line window, so there only textlock is such a state, and `in_open_command_line_window` runs a function in the
-- command-line window that allows them.
local M = {}

local function keys(text)
  return vim.api.nvim_replace_termcodes(text, true, false, true)
end

local function run_refused(fn)
  assert(not pcall(vim.api.nvim_set_current_win, vim.api.nvim_get_current_win()), "Neovim refuses window changes here")
  fn()
end

local function run_allowed(fn)
  assert(pcall(vim.api.nvim_set_current_win, vim.api.nvim_get_current_win()), "Neovim allows window changes here")
  fn()
end

---Opens the command-line window and runs `run(fn)` in it. Neovim 0.12 closes the window when the keys run out. Neovim
---0.13 leaves it open, so this closes it.
local function in_cmdwin(run, fn)
  local failure, cmdwin
  vim.api.nvim_create_autocmd("CmdwinEnter", {
    once = true,
    callback = function()
      cmdwin = vim.api.nvim_get_current_win()
      local ok, err = pcall(run, fn)
      failure = not ok and err or nil
    end,
  })
  vim.api.nvim_feedkeys(keys("q:"), "x", false)
  if vim.fn.getcmdwintype() ~= "" then
    vim.api.nvim_win_close(cmdwin, true)
  end
  assert(not failure, failure)
end

function M.in_command_line_window(fn)
  in_cmdwin(run_refused, fn)
end

---For Neovim 0.13 and later, whose command-line window allows window changes.
function M.in_open_command_line_window(fn)
  in_cmdwin(run_allowed, fn)
end

function M.in_textlock(fn)
  local failure
  local mapping = "<Plug>(claudecode-test-textlock)"
  vim.keymap.set("n", mapping, function()
    local ok, err = pcall(run_refused, fn)
    failure = not ok and err or nil
    return ""
  end, { expr = true })
  vim.api.nvim_feedkeys(keys(mapping), "x", false)
  vim.keymap.del("n", mapping)
  assert(not failure, failure)
end

---Whether Neovim refuses window changes in the command-line window, asked the way the plugin's window gate asks:
---setting the current window to itself (utils.lua `when_windows_allowed`). Neovim 0.12 refuses (E11), 0.13 does not.
local command_line_window_refuses

---@return boolean
function M.command_line_window_refuses()
  if command_line_window_refuses == nil then
    local refuses
    in_cmdwin(function()
      refuses = not pcall(vim.api.nvim_set_current_win, vim.api.nvim_get_current_win())
    end, function() end)
    command_line_window_refuses = refuses == true
  end
  return command_line_window_refuses
end

M.states = {}
if M.command_line_window_refuses() then
  table.insert(M.states, { name = "the command-line window is open", enter = M.in_command_line_window })
end
table.insert(M.states, { name = "text is locked", enter = M.in_textlock })

return M
