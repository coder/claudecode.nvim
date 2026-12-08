--- Working directory resolution helpers for ClaudeCode.nvim
---@module 'claudecode.cwd'

local M = {}

---Tell whether a path names an existing directory, as written: no expansion.
---@param path string
---@return boolean
local function is_directory(path)
  return vim.fn.isdirectory(path) == 1
end

---Expand a leading `~`, `~/`, `$VAR` or `${VAR}` and leave the rest of the text as written. It never calls
---`vim.fn.expand`: that runs the text between backticks as a shell command and reads `[`, `{`, `*`, `?` and `\` as
---patterns, and these paths can come from a buffer name or from git. An unset variable leaves the text unchanged.
---@param path string
---@return string
function M.expand_leading(path)
  local name, rest = path:match("^%$([%w_]+)(.*)$")
  if not name then
    name, rest = path:match("^%${([%w_]+)}(.*)$")
  end
  if not name and (path == "~" or path:sub(1, 2) == "~/") then
    name, rest = "HOME", path:sub(2)
  end
  if not name then
    return path
  end
  local value = (vim.env and vim.env[name]) or os.getenv(name)
  if (value == nil or value == "") and name == "HOME" and vim.loop and vim.loop.os_homedir then
    value = vim.loop.os_homedir()
  end
  if type(value) == "string" and value ~= "" then
    return value .. rest
  end
  return path
end

---Normalize and validate a directory path
---@param dir string|nil
---@return string|nil
local function normalize_dir(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  -- Text that starts with `~` or `$` asks for expansion, as in a shell and in `:cd`, so it is expanded before the check:
  -- `is_directory` does not expand, and a stray folder named `~` in Neovim's current folder must not take the place of
  -- the home folder. Any other text is taken as written, and text that names no directory gives nil.
  dir = M.expand_leading(dir)
  if is_directory(dir) then
    return dir
  end
  return nil
end

---Find the git repository root starting from a directory
---@param start_dir string|nil
---@return string|nil
function M.git_root(start_dir)
  start_dir = normalize_dir(start_dir)
  if not start_dir then
    return nil
  end

  -- Prefer running without shell by passing a list
  local result
  if vim.fn.systemlist then
    local ok, output = pcall(vim.fn.systemlist, { "git", "-C", start_dir, "rev-parse", "--show-toplevel" })
    if ok then
      result = output
    else
      -- Fallback to string command if needed
      local cmd = "git -C " .. vim.fn.shellescape(start_dir) .. " rev-parse --show-toplevel"
      result = vim.fn.systemlist(cmd)
    end
  end

  if vim.v.shell_error == 0 and result and #result > 0 then
    local root = normalize_dir(result[1])
    if root then
      return root
    end
  end

  -- Fallback: search for .git directory upward. The walk tests each folder as written. `vim.fn.finddir` reads its path
  -- as a list ('path' option syntax), so a space or a comma in the path split it, and a `;` ended it. It starts from the
  -- full path, so a relative `start_dir` also reaches the folders above the current one.
  -- The walk follows the physical path, as `git rev-parse --show-toplevel` does: a start folder that is a link answers
  -- the repository of its target, not the one its name sits in. `fs_realpath` is nil for a path whose folder is gone,
  -- and the lexical walk answers for it then.
  -- Before Neovim 0.11, `:p` keeps a last `..`, and `:h` of `a/b/..` is `a/b`: simplify first.
  local uv = vim.uv or vim.loop
  local dir = uv and uv.fs_realpath and uv.fs_realpath(start_dir)
  if not dir then
    dir = vim.fn.fnamemodify(vim.fn.simplify(vim.fn.fnamemodify(start_dir, ":p")), ":h")
  end
  while true do
    if vim.fn.isdirectory(dir .. "/.git") == 1 then
      return dir
    end
    local parent = vim.fn.fnamemodify(dir, ":h")
    if parent == dir then
      return nil
    end
    dir = parent
  end
end

---Resolve the effective working directory based on terminal config and context
---@param term_cfg ClaudeCodeTerminalConfig
---@param ctx ClaudeCodeCwdContext
---@return string|nil
function M.resolve(term_cfg, ctx)
  if type(term_cfg) ~= "table" then
    return nil
  end

  -- 1) Custom provider takes precedence
  local provider = term_cfg.cwd_provider
  local provider_type = type(provider)
  if provider_type == "function" then
    local ok, res = pcall(provider, ctx)
    if ok then
      local p = normalize_dir(res)
      if p then
        return p
      end
    end
  end

  -- 2) Static cwd
  local static_cwd = normalize_dir(term_cfg.cwd)
  if static_cwd then
    return static_cwd
  end

  -- 3) Git repository root
  if term_cfg.git_repo_cwd then
    local start_dir = ctx and (ctx.file_dir or ctx.cwd) or vim.fn.getcwd()
    local root = M.git_root(start_dir)
    if root then
      return root
    end
  end

  -- 4) No override
  return nil
end

return M
