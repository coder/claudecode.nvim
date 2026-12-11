-- States in which Neovim refuses window changes, for the real-Neovim specs: the command-line window (E11) and textlock
-- (E565). A headless Neovim has no keyboard, so each state starts from nvim_feedkeys in "x" mode and runs the function
-- inside it: in a CmdwinEnter handler for the command-line window, in an <expr> mapping for textlock. Each function
-- raises what `fn` raised once Neovim is out of the state again. Neovim 0.13 lets window changes happen in the
-- command-line window, so there only textlock is such a state.
local M = {}

local function keys(text)
  return vim.api.nvim_replace_termcodes(text, true, false, true)
end

local function run_refused(fn)
  assert(not pcall(vim.api.nvim_set_current_win, vim.api.nvim_get_current_win()), "Neovim refuses window changes here")
  fn()
end

function M.in_command_line_window(fn)
  local failure
  vim.api.nvim_create_autocmd("CmdwinEnter", {
    once = true,
    callback = function()
      local ok, err = pcall(run_refused, fn)
      failure = not ok and err or nil
    end,
  })
  vim.api.nvim_feedkeys(keys("q:"), "x", false)
  assert(not failure, failure)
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
---@return boolean
function M.command_line_window_refuses()
  if M._command_line_window_refuses == nil then
    local refuses
    vim.api.nvim_create_autocmd("CmdwinEnter", {
      once = true,
      callback = function()
        refuses = not pcall(vim.api.nvim_set_current_win, vim.api.nvim_get_current_win())
      end,
    })
    vim.api.nvim_feedkeys(keys("q:"), "x", false)
    M._command_line_window_refuses = refuses == true
  end
  return M._command_line_window_refuses
end

M.states = {}
if M.command_line_window_refuses() then
  table.insert(M.states, { name = "the command-line window is open", enter = M.in_command_line_window })
end
table.insert(M.states, { name = "text is locked", enter = M.in_textlock })

return M
