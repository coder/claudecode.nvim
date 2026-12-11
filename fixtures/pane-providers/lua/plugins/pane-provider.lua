-- Runs Claude Code in a native pane beside Neovim: a Rex block (default) or, with CLAUDECODE_PROVIDER=ghostty, a
-- Ghostty split on macOS. Start Neovim in that terminal: `vv pane-providers`.
return {
  "coder/claudecode.nvim",
  opts = {
    terminal = {
      provider = vim.env.CLAUDECODE_PROVIDER or "rex",
      split_side = "right",
      split_width_percentage = 0.40,
    },
  },
  keys = {
    {
      "<leader>at",
      "<cmd>ClaudeCodeSendText! hello from the pane-providers fixture<cr>",
      desc = "Type a test line into Claude",
    },
  },
}
