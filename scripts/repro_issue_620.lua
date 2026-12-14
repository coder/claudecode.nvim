-- Reproduction for issue #620: the rex provider needs REX_SESSION, which Rex no longer sets in new terminals.
-- https://github.com/coder/claudecode.nvim/issues/620
--
-- Run by scripts/repro_issue_620.sh, in a Rex terminal:
--   nvim --headless -u NONE -l scripts/repro_issue_620.lua
--
-- It sets up the plugin with provider "rex" (REPRO620_PROVIDER overrides it), opens the Claude terminal without
-- focus, and asks Rex whether a block labeled "claudecode:<pid>" now runs beside Neovim's block. The command is
-- `sleep 60`, not Claude. When it does, it hides the block, shows it again and types into it, and checks each step
-- with Rex. It closes what it opened and prints:
--   RESULT=rex-pane   the provider opened a Rex block, and hid, showed and typed into it
--   RESULT=fallback   no Rex block: the plugin fell back to another terminal
--   RESULT=broken     a Rex block opened, but a later step failed
-- and every warning the plugin gave. It exits 0 for rex-pane, 1 otherwise.

local script_path = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(script_path, ":p:h:h")
vim.opt.runtimepath:prepend(repo_root)

local warnings = {}
local notify = vim.notify
vim.notify = function(msg, level, opts)
  if level and level >= vim.log.levels.WARN then
    warnings[#warnings + 1] = msg
  end
  return notify(msg, level, opts)
end

require("claudecode").setup({
  auto_start = false,
  terminal_cmd = "sleep 60",
  log_level = "warn",
  terminal = {
    provider = vim.env.REPRO620_PROVIDER or "rex",
    split_side = "right",
    split_width_percentage = 0.3,
  },
})

---Rex's answer about the block, asked through Neovim's block, never through REX_SESSION.
local function placement(block)
  local out = vim.fn.system({ "rex", "--autostart=false", "block", "inspect", block, "--json" })
  local ok, info = pcall(vim.json.decode, out)
  return ok and type(info) == "table" and info.block and info.block.placement or ("unknown: " .. out)
end

---The Rex blocks labeled as this Neovim's Claude. Rex is asked through the block, never through REX_SESSION.
local function claude_blocks()
  local inspect = vim.fn.system({ "rex", "--autostart=false", "block", "inspect", vim.env.REX_BLOCK, "--json" })
  local ok, info = pcall(vim.json.decode, inspect)
  if not ok or type(info) ~= "table" or type(info.session_id) ~= "string" then
    error("rex block inspect failed: " .. inspect)
  end
  local ls = vim.fn.system({ "rex", "--autostart=false", "block", "ls", "-s", info.session_id, "--json" })
  local listed = vim.json.decode(ls)
  local wanted = "claudecode:" .. vim.fn.getpid()
  local found = {}
  for _, block in ipairs(listed.blocks) do
    if block.label == wanted then
      found[#found + 1] = block.block_id
    end
  end
  return found
end

local terminal = require("claudecode.terminal")
print("REX_SESSION=" .. tostring(vim.env.REX_SESSION))
print("REX_BLOCK=" .. tostring(vim.env.REX_BLOCK))

terminal.ensure_visible()
local opened = claude_blocks()
local steps = {}
if #opened > 0 then
  local block = opened[1]
  steps[#steps + 1] = "open: " .. placement(block)
  terminal.simple_toggle()
  local hidden = placement(block)
  steps[#steps + 1] = "hide: " .. hidden
  terminal.simple_toggle()
  local shown = placement(block)
  steps[#steps + 1] = "show: " .. shown
  local sent = terminal.send_to_terminal("echo from repro 620", { submit = false })
  steps[#steps + 1] = "send: " .. tostring(sent)
  if hidden ~= "detached" or shown ~= "placed" or sent ~= true then
    steps.failed = true
  end
end

terminal.close()
-- Close a block that the plugin's own close missed, so a failed run leaves nothing behind.
for _, block in ipairs(claude_blocks()) do
  vim.fn.system({ "rex", "--autostart=false", "block", "close", block })
end

for _, warning in ipairs(warnings) do
  print("WARNING: " .. warning)
end
for _, step in ipairs(steps) do
  print("STEP " .. step)
end
if steps.failed then
  print("RESULT=broken")
  vim.cmd("cquit 1")
elseif #opened > 0 then
  print("RESULT=rex-pane " .. table.concat(opened, " "))
  vim.cmd("qall!")
else
  print("RESULT=fallback")
  vim.cmd("cquit 1")
end
