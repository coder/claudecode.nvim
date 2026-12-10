-- Plugin-manager-free variant of the pane-providers fixture, for scripted runs that should not fetch plugins.
-- `vv pane-providers` is the usual way in. Claude Code runs in a Rex block or a Ghostty split beside Neovim.
--
-- Usage (from the repo root), in a Rex terminal or a Ghostty window on macOS:
--   nvim -u fixtures/pane-providers/minimal.lua                       -- provider "rex"
--   CLAUDECODE_PROVIDER=ghostty nvim -u fixtures/pane-providers/minimal.lua
--
-- Keys: <leader>ac toggle, <leader>af focus, <leader>aq close, <leader>as send the selection,
-- <leader>at send a test line, <leader>ab add the current buffer. CLAUDECODE_LOG_LEVEL=debug logs each pane command (see :messages).

local script_path = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(script_path, ":h:h:h")
vim.opt.runtimepath:prepend(repo_root)

vim.g.mapleader = " "
vim.o.number = true
vim.o.laststatus = 2

require("claudecode").setup({
  -- "debug" logs every pane command, but its first lines stop a fresh Neovim at a hit-enter prompt.
  log_level = vim.env.CLAUDECODE_LOG_LEVEL or "info",
  terminal = {
    provider = vim.env.CLAUDECODE_PROVIDER or "rex",
    split_side = "right",
    split_width_percentage = 0.40,
  },
})

local map = vim.keymap.set
map("n", "<leader>ac", "<cmd>ClaudeCode<cr>", { desc = "Toggle Claude" })
map("n", "<leader>af", "<cmd>ClaudeCodeFocus<cr>", { desc = "Focus Claude" })
map("n", "<leader>aq", "<cmd>ClaudeCodeClose<cr>", { desc = "Close Claude" })
map("v", "<leader>as", "<cmd>ClaudeCodeSend<cr>", { desc = "Send selection to Claude" })
map("n", "<leader>ab", "<cmd>ClaudeCodeAdd %<cr>", { desc = "Add buffer to Claude" })
map(
  "n",
  "<leader>at",
  "<cmd>ClaudeCodeSendText! hello from the pane-providers fixture<cr>",
  { desc = "Type a test line" }
)
