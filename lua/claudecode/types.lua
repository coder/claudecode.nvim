---@meta
---@brief [[
--- Centralized type definitions for ClaudeCode.nvim public API.
--- This module contains all user-facing types and configuration structures.
---@brief ]]
---@module 'claudecode.types'

-- Version information type
---@class ClaudeCodeVersion
---@field major integer
---@field minor integer
---@field patch integer
---@field prerelease? string
---@field string fun(self: ClaudeCodeVersion): string

-- Diff behavior configuration
---@class ClaudeCodeDiffOptions
---@field layout ClaudeCodeDiffLayout
---@field open_in_new_tab boolean Open diff in a new tab (false = use current tab)
---@field keep_terminal_focus boolean Keep focus in terminal after opening diff
---@field hide_terminal_in_new_tab boolean Hide Claude terminal in newly created diff tab
---@field on_new_file_reject ClaudeCodeNewFileRejectBehavior Behavior when rejecting a new-file diff
---@field auto_resize_terminal boolean Let the plugin resize the Claude terminal across the diff lifecycle (default true); set false to own width via the ClaudeCodeDiffOpened/Closed User autocmds

-- Model selection option
---@class ClaudeCodeModelOption
---@field name string
---@field value string

-- Log level type alias
---@alias ClaudeCodeLogLevel "trace"|"debug"|"info"|"warn"|"error"

-- Diff layout type alias
---@alias ClaudeCodeDiffLayout "vertical"|"horizontal"|"unified"

-- Behavior when rejecting new-file diffs
---@alias ClaudeCodeNewFileRejectBehavior "keep_empty"|"close_window"

-- Terminal split side positioning
---@alias ClaudeCodeSplitSide "left"|"right"

-- In-tree terminal provider names
---@alias ClaudeCodeTerminalProviderName "auto"|"snacks"|"native"|"external"|"none"|"rex"|"ghostty"

-- Terminal provider-specific options
---@class ClaudeCodeTerminalProviderOptions
---@field external_terminal_cmd string|(fun(cmd: string, env: table): string)|table|nil Command for external terminal (string template with %s or function)

-- Working directory resolution context and provider
---@class ClaudeCodeCwdContext
---@field file string|nil   -- absolute path of current buffer file (if any)
---@field file_dir string|nil -- directory of current buffer file (if any)
---@field cwd string        -- current Neovim working directory

---@alias ClaudeCodeCwdProvider fun(ctx: ClaudeCodeCwdContext): string|nil

-- @ mention queued for Claude Code
---@class ClaudeCodeMention
---@field file_path string The absolute file path to mention
---@field start_line number? Optional start line (0-indexed for Claude compatibility)
---@field end_line number? Optional end line (0-indexed for Claude compatibility)
---@field deadline number When the queue clears the mention with an error (vim.loop.now() time)

-- Payload delivered as `data` to a `User ClaudeCodeSendComplete` autocmd. Fired
-- once per file, synchronously, when a send is accepted while Claude is connected.
-- Lines are 0-indexed (Claude convention, NOT 1-indexed editor lines) and may be
-- nil for whole-file/directory sends. file_path is the absolute path Claude
-- received (a directory ends in /). See README "Events".
---@class ClaudeCodeSendCompleteData
---@field file_path string Absolute path Claude received (a directory ends in /)
---@field start_line number? Start line, 0-indexed for Claude, or nil
---@field end_line number? End line, 0-indexed for Claude, or nil
---@field context string? Internal logging tag (e.g. "ClaudeCodeSend"); best-effort, may change

-- Terminal session tab bar configuration
---@class ClaudeCodeTerminalTabsConfig
---@field enabled boolean Enable multi-session tabs
---@field show_winbar boolean Render session tab bar in the Claude window winbar
---@field show_when_single boolean Show the winbar even when only one session is open
---@field show_close_button boolean Show clickable close button on each tab
---@field show_new_button boolean Show clickable '+' new-session button
---@field show_index boolean Prefix tabs with 1-based index matching <leader>a1..9
---@field max_name_length number Maximum display width of a session tab name
---@field keymaps boolean Register Normal-mode buffer-local H/L and [b/]b tab navigation keys
---@field unlist_buffers boolean Create Claude session buffers with buflisted=false
---@field use_term_title boolean Sync tab name with Claude Code terminal title (e.g. /rename)
---@field route_mentions_to_active boolean Route @mentions only to the active session's client when matched by PID

-- Snapshot describing one open Claude terminal session tab
---@class ClaudeCodeSessionInfo
---@field index integer 1-based tab position
---@field id integer Stable monotonic session ID
---@field bufnr integer Neovim terminal buffer number
---@field name string Display name (custom or derived)
---@field active boolean Whether this session is currently active
---@field alive boolean Whether the underlying terminal job is still running
---@field created_at integer Unix timestamp when the session started
---@field cmd_args string|nil Original CLI arguments passed to Claude

-- Terminal provider interface
---@class ClaudeCodeTerminalProvider
---@field setup fun(config: ClaudeCodeTerminalConfig)
---@field open fun(cmd_string: string, env_table: table, config: ClaudeCodeTerminalConfig, focus: boolean?)
---@field close fun()
---@field toggle fun(cmd_string: string, env_table: table, effective_config: ClaudeCodeTerminalConfig)
---@field simple_toggle fun(cmd_string: string, env_table: table, effective_config: ClaudeCodeTerminalConfig)
---@field focus_toggle fun(cmd_string: string, env_table: table, effective_config: ClaudeCodeTerminalConfig)
---@field get_active_bufnr fun(): number?
---@field is_available fun(): boolean
---@field ensure_visible? function
---@field send_text? fun(text: string, submit: boolean): boolean Type text into a Claude that runs outside Neovim (`text` has "\n" line breaks only); `send_to_terminal` uses it instead of the buffer's channel
---@field hide_float? fun(tab: number?): boolean Hide the terminal when it is a visible float, so that it does not cover a diff; with `tab`, only a float in that tab. True when it hid one
---@field new_session? fun(cmd_string: string, env_table: table, effective_config: ClaudeCodeTerminalConfig, opts: table?): ClaudeCodeSessionInfo?
---@field list_sessions? fun(): ClaudeCodeSessionInfo[]
---@field get_all_bufnrs? fun(): number[]
---@field get_active_session? fun(): ClaudeCodeSessionInfo?
---@field switch_session? fun(index: integer, effective_config: ClaudeCodeTerminalConfig, opts: table?): boolean
---@field switch_session_by_id? fun(id: integer, effective_config: ClaudeCodeTerminalConfig, opts: table?): boolean
---@field next_session? fun(effective_config: ClaudeCodeTerminalConfig, opts: table?): boolean
---@field prev_session? fun(effective_config: ClaudeCodeTerminalConfig, opts: table?): boolean
---@field close_session? fun(index: integer?): boolean
---@field close_session_by_id? fun(id: integer): boolean
---@field close_all? fun()
---@field rename_session? fun(index: integer?, new_name: string?): boolean
---@field _get_terminal_for_test fun(): table?

-- Terminal configuration
---@class ClaudeCodeTerminalConfig
---@field split_side ClaudeCodeSplitSide
---@field split_width_percentage number
---@field diff_split_width_percentage number? -- optional terminal width while a diff is active; defaults to split_width_percentage
---@field provider ClaudeCodeTerminalProviderName|ClaudeCodeTerminalProvider
---@field show_native_term_exit_tip boolean
---@field terminal_cmd string?
---@field provider_opts ClaudeCodeTerminalProviderOptions?
---@field auto_close boolean
---@field auto_insert boolean -- auto-enter terminal mode when the plugin opens/focuses the Claude terminal; snacks also on any window focus, native not on <C-w>l, except after a new-tab diff put the terminal in its tab and until that window closes (#232); false keeps Normal mode + scroll position
---@field env table<string, string>
---@field snacks_win_opts snacks.win.Config
---@field cwd string|nil                 -- static working directory for Claude terminal
---@field git_repo_cwd boolean|nil      -- use git root of current file/cwd as working directory
---@field cwd_provider? ClaudeCodeCwdProvider -- custom function to compute working directory
---@field fix_streamed_paste boolean|"auto"|nil -- work around Neovim <0.12.2 terminal paste fragmentation (#161); "auto" (default) enables only on affected versions
---@field tabs? ClaudeCodeTerminalTabsConfig -- multi-session tab bar and navigation options

-- Port range configuration
---@class ClaudeCodePortRange
---@field min integer
---@field max integer

-- Server status information
---@class ClaudeCodeServerStatus
---@field running boolean
---@field port integer?
---@field client_count integer
---@field clients? table<string, any>

-- Main configuration structure
---@class ClaudeCodeConfig
---@field port_range ClaudeCodePortRange
---@field auto_start boolean
---@field terminal_cmd string|nil
---@field env table<string, string>
---@field log_level ClaudeCodeLogLevel
---@field track_selection boolean
---@field focus_after_send boolean
---@field visual_demotion_delay_ms number
---@field connection_wait_delay number
---@field connection_timeout number
---@field queue_timeout number Unused: accepted so that configs that set it stay valid
---@field diff_opts ClaudeCodeDiffOptions
---@field models ClaudeCodeModelOption[]
---@field disable_broadcast_debouncing? boolean
---@field enable_broadcast_debouncing_in_tests? boolean
---@field terminal ClaudeCodeTerminalConfig?

---@class (partial) PartialClaudeCodeConfig: ClaudeCodeConfig

-- Server interface for main module
---@class ClaudeCodeServerFacade
---@field start fun(config: ClaudeCodeConfig, auth_token: string|nil): (success: boolean, port_or_error: number|string)
---@field stop fun(): (success: boolean, error_message: string?)
---@field broadcast fun(method: string, params: table?): boolean
---@field get_status fun(): ClaudeCodeServerStatus

-- Main module state
---@class ClaudeCodeState
---@field config ClaudeCodeConfig
---@field server ClaudeCodeServerFacade|nil
---@field port integer|nil
---@field auth_token string|nil
---@field initialized boolean
---@field mention_queue ClaudeCodeMention[]
---@field mention_timer uv.uv_timer_t?  -- the next flush of the mention queue (compatible with vim.loop timer)
---@field connection_timer uv.uv_timer_t?  -- the deadline timer: runs while the queue holds a mention. It is nil after
---  a deadline passed while a ready client was connected, until queue_mention or a flush with no ready client starts it

-- This module only defines types, no runtime functionality
return {}
