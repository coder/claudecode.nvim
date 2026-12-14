---Manages selection tracking and communication with the Claude server.
---@module 'claudecode.selection'
local M = {}

local logger = require("claudecode.logger")
local terminal = require("claudecode.terminal")
local utils = require("claudecode.utils")

local uv = vim.uv or vim.loop

---Returns true if the given mode string has a visual selection (Visual or Select mode).
---@param mode string|nil
---@return boolean
local function is_visual_mode(mode)
  return utils.selection_type(mode) ~= nil
end

---Returns true if the cursor is still at the position captured by the most recent flush
---for this buffer (i.e. the held visual selection has not been navigated away from yet).
---@param bufnr number
---@return boolean
local function cursor_unmoved_since_flush(bufnr)
  local caf = M.state.cursor_at_flush
  if not caf or caf.bufnr ~= bufnr or caf.left then
    return false
  end
  local pos = vim.api.nvim_win_get_cursor(0)
  return pos[1] == caf.pos[1] and pos[2] == caf.pos[2]
end

---The selection that says "the cursor is here", for a position in a buffer.
---@param bufnr integer
---@param row integer 1-based line
---@param col integer 0-based byte column
---@return table
local function cursor_selection(bufnr, row, col)
  local file_path = vim.api.nvim_buf_get_name(bufnr)
  return {
    text = "",
    filePath = file_path,
    fileUrl = "file://" .. file_path,
    selection = {
      start = { line = row - 1, character = col },
      ["end"] = { line = row - 1, character = col },
      isEmpty = true,
    },
  }
end

---Forgets the held visual selection. Call it where `latest_selection` is replaced.
local function clear_held_state()
  M.state.last_active_visual_selection = nil
  M.state.cursor_at_flush = nil
end

---Returns true if the buffer still has the text of a selection at the selection's range. The range is in bytes, as
---the selection was read. A change elsewhere in the buffer leaves it as it was, unless it shifts the range.
---@param held table A selection that is not empty.
---@param bufnr number
---@return boolean
local function selection_text_is_there(held, bufnr)
  local start_pos, end_pos = held.selection.start, held.selection["end"]
  local ok, lines =
    pcall(vim.api.nvim_buf_get_text, bufnr, start_pos.line, start_pos.character, end_pos.line, end_pos.character, {})
  return ok and utils.valid_utf8(table.concat(lines, "\n")) == held.text
end

---Returns the byte index of the first byte of the code point that contains byte col of line. A mark keeps its
---byte column when text before it on the line changes, so `gv` can put the anchor inside a multibyte character.
---A continuation byte outside a well-formed sequence is a character of its own in Neovim and keeps its column.
---@param line string
---@param col integer
---@return integer
local function code_point_start(line, col)
  local byte = line:byte(col)
  if not byte or byte < 0x80 or byte > 0xBF then
    return col
  end
  -- A code point has at most three continuation bytes (0x80-0xBF) after its first byte.
  for lead = col - 1, math.max(col - 3, 1), -1 do
    byte = line:byte(lead)
    if byte < 0x80 or byte > 0xBF then
      local length = utils.utf8_sequence_length(line, lead)
      return (length and lead + length > col) and lead or col
    end
  end
  return col
end

---The cursor of a buffer that is not the current one: where a window shows it, else where the selection was
---released, kept inside the text that is there now.
---@param bufnr integer
---@return table
local function cursor_in_other_buffer(bufnr)
  local winid = vim.fn.win_findbuf(bufnr)[1]
  if winid then
    local pos = vim.api.nvim_win_get_cursor(winid)
    return cursor_selection(bufnr, pos[1], pos[2])
  end
  local caf = M.state.cursor_at_flush
  local pos = caf and caf.bufnr == bufnr and caf.pos or { 1, 0 }
  local row = math.max(1, math.min(pos[1], vim.api.nvim_buf_line_count(bufnr)))
  local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
  -- The text changed, so the byte column can fall inside a multibyte character: a cursor is on its first byte.
  local col = code_point_start(line, math.min(pos[2], #line) + 1) - 1
  return cursor_selection(bufnr, row, col)
end

---Reports the cursor at once if the buffer's text changed since the visual selection in `latest_selection` was read,
---and the selection's text is no longer at its range. Claude must not keep text that is gone, not even until the
---debounce fires: the debounce does nothing in the Claude terminal. The changedtick says that the buffer changed,
---not where, so the range is read again.
---The selection's buffer is not the current one when you are in the Claude terminal, which keeps a held selection
---(issue #246). A reload (`:checktime`, autoread) or a plugin's edit changes that buffer then, and neither fires
---TextChanged. The terminal does not update the selection, so the cursor of the selection's buffer is sent here,
---unless that buffer is a Claude terminal too: nothing in a terminal reaches Claude.
---@return boolean demoted
local function demote_if_selection_text_changed()
  local read = M.state.selection_tick
  local held = M.state.latest_selection
  if not (read and held) or held.selection.isEmpty then
    return false
  end
  local current_buf = vim.api.nvim_get_current_buf()
  local in_terminal = M.is_claude_terminal_buffer(current_buf)
  if read.bufnr ~= current_buf and not in_terminal then
    return false
  end
  -- The selection's buffer can be a Claude terminal itself: it became one after the selection was read.
  local from_terminal = read.bufnr ~= current_buf and not M.is_claude_terminal_buffer(read.bufnr)
  if read.bufnr ~= current_buf and not vim.api.nvim_buf_is_loaded(read.bufnr) then
    return false
  end
  if vim.api.nvim_buf_get_changedtick(read.bufnr) == read.tick or selection_text_is_there(held, read.bufnr) then
    return false
  end
  -- Where the selection was released is in the state that clear_held_state forgets.
  local cursor = from_terminal and cursor_in_other_buffer(read.bufnr)
  clear_held_state()
  if cursor then
    if M.has_selection_changed(cursor) then
      M.state.latest_selection = cursor
      if M.server then
        M.send_selection_update(cursor)
      end
    end
  elseif in_terminal then
    -- The selection's buffer is a Claude terminal: it became one after the selection was read (termopen() in it, or a
    -- rename to a term://...claude name), and you are in it or in another one. update_selection does nothing in the
    -- terminal except cancel the demotion and call this function, so it must not come back here from it. Nothing in
    -- a terminal reaches Claude, so no cursor of it is sent. Forget the read: nothing checks it again. A pending
    -- demotion must not fire here either: it would take this buffer for an ordinary one and send its cursor.
    M._cancel_demotion_timer()
    M.state.selection_tick = nil
  else
    M.update_selection()
  end
  return true
end

---Whether a visual selection that was read in the buffer is what Claude holds. Disabling tracking forgets both.
---@param bufnr integer
---@return boolean
local function holds_selection_of(bufnr)
  local read = M.state.selection_tick
  local held = M.state.latest_selection
  return read ~= nil and read.bufnr == bufnr and held ~= nil and not held.selection.isEmpty
end

---The visual selection that you are making in the buffer, from entering visual mode until the flush.
---@param bufnr integer
---@return table|nil entry
local function visual_entry_of(bufnr)
  local entry = M.state.visual_entry
  return entry and entry.bufnr == bufnr and entry or nil
end

---The namespace of the key listener that note_visual_edit sets (see there), made when the first edit is noted. There
---is one listener: the one of the edit that was noted last replaces an earlier one. The next key clears it, and so does
---a check that runs before it for the selection that you are still making. After an operator the flush has removed the
---entry, so the check that is scheduled does nothing, and the listener lives until the next key.
local visual_edit_keys

local function clear_visual_edit_keys()
  if visual_edit_keys then
    vim.on_key(nil, visual_edit_keys)
  end
end

---Checks the edits of the visual selection that nobody checked yet: visual mode is still on when a plugin edited a line
---and the selection stays on the screen, and it is off when an operator consumed the selection. Edits that came before
---this check are all judged at once, by the mode that they left. It is safe to run twice (the second finds nothing).
---@param entry table The visual selection, from visual_entry_of.
local function check_visual_edits(entry)
  if M.state.visual_entry ~= entry or entry.unchecked_edits == 0 then
    return -- The flush came first and skipped the selection, or this check came earlier: nothing to check.
  end
  entry.unchecked_edits = 0
  clear_visual_edit_keys()
  if not is_visual_mode(vim.api.nvim_get_mode().mode) then
    entry.consumed = true
  end
end

---Notes an edit of the text in the buffer in which you select. Three things move the buffer's changedtick: a
---consuming operator (d, c, >, gU, J, r, p...), a plugin's edit and a `:write`. The changedtick cannot tell them
---apart, and the flush must skip only the operator.
---1. Neovim ends visual mode before an operator changes any text. The marks then point at text that you never
---   selected.
---2. A plugin's edit runs in visual mode and leaves the selection on the screen.
---3. A `:write` fires no callback, so it is not an edit here.
---Neovim 0.8 and 0.9 end visual mode for the length of an `nvim_buf_set_lines` or `nvim_buf_set_text` call, and the
---callback runs in that state. So the mode that tells the two apart is the one after the call, and the check runs in
---`vim.schedule` or before the next key, whichever comes first. A mapping or a macro runs its next key with no
---main-loop turn in between: `<Cmd>lua edit()<CR><Esc>` reaches the flush before the schedule, and `vim.on_key`
---sees that key while visual mode is still on.
---The operator's flush comes before either check runs, so the flush skips a selection that has an unchecked edit.
---@param entry table The visual selection, from visual_entry_of.
local function note_visual_edit(entry)
  entry.unchecked_edits = entry.unchecked_edits + 1
  vim.schedule(function()
    check_visual_edits(entry)
  end)
  -- Replaces the listener of an earlier edit of this selection. One of a flushed selection is a stale one: its check
  -- finds another entry, does nothing, and clears the listener.
  visual_edit_keys = visual_edit_keys or vim.api.nvim_create_namespace("claudecode_visual_edit")
  vim.on_key(function()
    clear_visual_edit_keys()
    check_visual_edits(entry)
  end, visual_edit_keys)
end

---Listens for changes to the buffer of the selection that Claude holds, for as long as it holds one, and to the buffer
---in which you select, for as long as you select (see note_visual_edit). Neovim fires TextChanged only for the current
---buffer, so this is the only way to see a reload or a plugin's edit of a buffer while you are in the Claude terminal.
---`:checktime` and autoread reload a buffer and keep the listener (on_reload). `:edit` and `:edit!` detach it
---(on_detach), so it is attached again when the buffer still holds the selection. A reload or a detach replaces the
---text of a visual selection that you are making, and counts as an operator.
---@param bufnr integer
local function watch_selection_buffer(bufnr)
  if M.state.watched_buffers[bufnr] then
    return
  end
  M.state.watched_buffers[bufnr] = true
  local check_scheduled = false
  -- Do not touch the buffer in a callback: it is being changed. One check after a burst of changes (a :%s) is enough.
  local function check_soon()
    if not check_scheduled then
      check_scheduled = true
      vim.schedule(function()
        check_scheduled = false
        demote_if_selection_text_changed()
      end)
    end
  end
  vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, buf)
      local entry = visual_entry_of(buf)
      if entry then
        note_visual_edit(entry)
      end
      if holds_selection_of(buf) then
        check_soon()
      elseif not entry then
        M.state.watched_buffers[buf] = nil
        return true -- detach
      end
    end,
    -- Neovim ignores what on_reload returns and keeps the listener, so only on_lines can detach it.
    on_reload = function(_, buf)
      local entry = visual_entry_of(buf)
      if entry then
        entry.consumed = true
      end
      if holds_selection_of(buf) then
        check_soon()
      end
    end,
    on_detach = function(_, buf)
      M.state.watched_buffers[buf] = nil
      local entry = visual_entry_of(buf)
      if entry then
        entry.consumed = true
      end
      vim.schedule(function()
        if holds_selection_of(buf) and vim.api.nvim_buf_is_loaded(buf) then
          watch_selection_buffer(buf)
          demote_if_selection_text_changed()
        end
      end)
    end,
  })
end

---Records the buffer and changedtick of the visual selection that was just read, and listens for changes to it.
---@param bufnr integer
local function record_selection_read(bufnr)
  M.state.selection_tick = { bufnr = bufnr, tick = vim.api.nvim_buf_get_changedtick(bufnr) }
  watch_selection_buffer(bufnr)
end

---Reacts, at the moment it happens, to something that ends the hold on a visual selection. A timer that compares
---the cursor when it fires does not see a move away and back inside one debounce, and does not see an edit that
---leaves the cursor where it was.
---1. The text of the selection changed: report the cursor now.
---2. The cursor left the flushed position: report the cursor now. It is final at CursorMoved. The Claude terminal
---   does not update the selection, so a move that waited for the debounce would leave the old selection there.
---3. Another buffer was entered: note it in `cursor_at_flush.away`, and decide at the next event whether it was
---   the Claude terminal. A new Claude terminal has no name and is not registered yet when BufEnter fires, so
---   the decision cannot be made then. The Claude terminal is not a place the selection left: going there keeps
---   the held selection (issue #246). Any other buffer sets `cursor_at_flush.left`: the next update and the
---   demotion then report the cursor, even if the cursor comes back. The cursor is not final at BufEnter.
---@param compare_cursor boolean false at BufEnter: Neovim restores the window cursor after that event, so only the
---buffer and the text say whether the selection is gone.
local function reconcile_held_selection(compare_cursor)
  if demote_if_selection_text_changed() then
    return
  end
  local caf = M.state.cursor_at_flush
  if not caf or caf.left then
    return
  end
  local current_buf = vim.api.nvim_get_current_buf()
  if caf.away and caf.away ~= current_buf then
    if not M.is_claude_terminal_buffer(caf.away) then
      caf.away = nil
      caf.left = true
      return
    end
    caf.away = nil
  end
  if M.is_claude_terminal_buffer(current_buf) then
    -- Cancel the pending demotion now: if it fired first, its callback would resolve the held state in the
    -- terminal, before the terminal's own debounced update cancels it.
    caf.away = nil
    M._cancel_demotion_timer()
  elseif caf.bufnr ~= current_buf then
    caf.away = current_buf
  elseif compare_cursor and not cursor_unmoved_since_flush(current_buf) then
    clear_held_state()
    M.update_selection()
  end
end

M.state = {
  latest_selection = nil,
  tracking_enabled = false,
  debounce_timer = nil,
  debounce_ms = 100,

  last_active_visual_selection = nil,
  demotion_timer = nil,
  visual_demotion_delay_ms = 50,

  -- { bufnr, pos, left, away }: buffer and cursor position captured when a visual selection is
  -- flushed on visual-mode exit. Demotion only fires once the cursor actually moves away from this
  -- position, so a held selection persists (see issue #246 and M.flush_visual_selection).
  -- `left` is set when another buffer was entered, so coming back does not undo it. `away` is the
  -- buffer entered since, until the plugin knows whether it is the Claude terminal.
  cursor_at_flush = nil,

  -- { bufnr, tick }: the buffer and its changedtick when the visual selection in latest_selection
  -- was read. A later change of that buffer's text means Claude holds text the buffer may no
  -- longer have (see M.on_text_changed).
  selection_tick = nil,

  -- Buffers with a change listener (see watch_selection_buffer): bufnr -> true.
  watched_buffers = {},

  -- { bufnr, consumed, unchecked_edits } for the visual selection that you are making, from entering visual mode
  -- until the flush. An operator (d/c/>/x...) that changed the text of the buffer sets `consumed`, or leaves an
  -- unchecked edit (see note_visual_edit). The flush then does not broadcast stale, post-edit marks as a phantom
  -- selection (see M.flush_visual_selection).
  visual_entry = nil,
}

---Enables selection tracking.
---@param server table The server object to use for communication.
---@param visual_demotion_delay_ms number The delay for visual selection demotion.
function M.enable(server, visual_demotion_delay_ms)
  if M.state.tracking_enabled then
    return
  end

  M.state.tracking_enabled = true
  M.server = server
  M.state.visual_demotion_delay_ms = visual_demotion_delay_ms

  M._create_autocommands()
end

---Disables selection tracking.
---Clears autocommands, resets internal state, and stops any active debounce or
---demotion timers.
function M.disable()
  if not M.state.tracking_enabled then
    return
  end

  M.state.tracking_enabled = false

  M._clear_autocommands()

  M.state.latest_selection = nil
  M.state.last_active_visual_selection = nil
  M.state.cursor_at_flush = nil
  M.state.selection_tick = nil
  M.state.visual_entry = nil
  M.server = nil

  M._cancel_debounce_timer()
  M._cancel_demotion_timer()
end

---Cancels and closes the current debounce timer, if any.
---@local
function M._cancel_debounce_timer()
  local timer = M.state.debounce_timer
  if not timer then
    return
  end

  -- Clear state before stopping/closing so any already-scheduled callback is a no-op.
  M.state.debounce_timer = nil

  timer:stop()
  timer:close()
end

---Cancels and closes the current demotion timer, if any.
---@local
function M._cancel_demotion_timer()
  local timer = M.state.demotion_timer
  if not timer then
    return
  end

  -- Clear state before stopping/closing so any already-scheduled callback is a no-op.
  M.state.demotion_timer = nil

  timer:stop()
  timer:close()
end

---Creates autocommands for tracking selections.
---Sets up listeners for CursorMoved, CursorMovedI, BufEnter, ModeChanged, TextChanged, TextChangedI and
---TextChangedP events.
---@local
function M._create_autocommands()
  local group = vim.api.nvim_create_augroup("ClaudeCodeSelection", { clear = true })

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "BufEnter" }, {
    group = group,
    callback = function(args)
      M.on_cursor_moved(args.event == "BufEnter")
    end,
  })

  vim.api.nvim_create_autocmd("ModeChanged", {
    group = group,
    callback = function()
      M.on_mode_changed()
    end,
  })

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group,
    callback = function()
      M.on_text_changed()
    end,
  })
end

---Clears the autocommands related to selection tracking.
---@local
function M._clear_autocommands()
  vim.api.nvim_clear_autocmds({ group = "ClaudeCodeSelection" })
end

---Handles cursor movement events.
---Notes that the cursor left a held visual selection, then triggers a debounced update of the selection.
---@param entered_buffer boolean|nil true for BufEnter, when the window cursor is not restored yet.
function M.on_cursor_moved(entered_buffer)
  reconcile_held_selection(not entered_buffer)
  M.debounce_update()
end

---Handles mode change events.
---When leaving visual mode, the selection is flushed synchronously: at that instant
---`nvim_get_mode()` already reports the new (non-visual) mode, so the debounced
---`update_selection()` path can no longer capture the visual selection. Flushing here
---(from the still-valid `'<`/`'>` marks) ensures fast selections that are made and
---released in under `debounce_ms` are not lost (issue #246).
---Entering visual mode starts to listen for edits of the buffer (see note_visual_edit), so the flush can tell an
---abandoned selection apart from one consumed by a mutating operator (d/c/>/x...).
---It also ends the hold on the previous selection: a new selection replaces it, unless it is in the Claude
---terminal.
function M.on_mode_changed()
  local event = vim.v.event
  if event then
    local leaving_visual = is_visual_mode(event.old_mode) and not is_visual_mode(event.new_mode)
    local entering_visual = is_visual_mode(event.new_mode) and not is_visual_mode(event.old_mode)
    if entering_visual then
      local buf = vim.api.nvim_get_current_buf()
      M.state.visual_entry = { bufnr = buf, consumed = false, unchecked_edits = 0 }
      -- A new selection replaces the held one. A selection in the Claude terminal never reaches Claude (the
      -- flush and updates skip it), so it does not: you can copy text from the terminal and the selection you
      -- held stays. Its output is a stream of edits, so it is not listened to either.
      if not M.is_claude_terminal_buffer(buf) then
        clear_held_state()
        watch_selection_buffer(buf)
      end
    elseif leaving_visual then
      M.flush_visual_selection()
      M.state.visual_entry = nil
    end
  end

  M.debounce_update()
end

---Handles text change events.
---Ends the hold on a visual selection whose text changed, then triggers a debounced update of the selection.
function M.on_text_changed()
  reconcile_held_selection(true)
  M.debounce_update()
end

---Debounces selection updates.
---Ensures that `update_selection` is not called too frequently by deferring
---its execution.
function M.debounce_update()
  M._cancel_debounce_timer()

  assert(type(M.state.debounce_ms) == "number", "Expected debounce_ms to be a number")

  local timer = uv.new_timer()
  assert(timer, "Expected uv.new_timer() to return a timer handle")
  assert(timer.start, "Expected debounce timer to have :start()")
  assert(timer.stop, "Expected debounce timer to have :stop()")
  assert(timer.close, "Expected debounce timer to have :close()")

  M.state.debounce_timer = timer

  timer:start(
    M.state.debounce_ms,
    0, -- 0 repeat = one-shot
    vim.schedule_wrap(function()
      -- Ignore stale timers (e.g., cancelled and replaced before callback runs)
      if M.state.debounce_timer ~= timer then
        return
      end

      -- Clear state so _cancel_debounce_timer() is a no-op if called after firing.
      M.state.debounce_timer = nil

      timer:stop()
      timer:close()

      M.update_selection()
    end)
  )
end

---Updates the current selection state.
---Determines the current selection based on the editor mode (visual or normal)
---and sends an update to the server if the selection has changed.
function M.update_selection()
  if not M.state.tracking_enabled then
    return
  end

  local current_buf = vim.api.nvim_get_current_buf()

  -- Do not update the selection in the Claude terminal; cancel any pending demotion. A new terminal is not registered
  -- when BufEnter fires, so the held text of the file you came from is checked here too, once the debounce knows it.
  if M.is_claude_terminal_buffer(current_buf) then
    M._cancel_demotion_timer()
    demote_if_selection_text_changed()
    return
  end

  local current_mode_info = vim.api.nvim_get_mode()
  local current_mode = current_mode_info.mode
  local current_selection

  if is_visual_mode(current_mode) then
    -- If a new visual selection is made, cancel any pending demotion
    M._cancel_demotion_timer()

    current_selection = M.get_visual_selection()

    if current_selection then
      M.state.last_active_visual_selection = {
        bufnr = current_buf,
        selection_data = vim.deepcopy(current_selection), -- Store a copy
        timestamp = vim.loop.now(),
      }
      record_selection_read(current_buf)
    else
      -- No valid visual selection (e.g., get_visual_selection returned nil)
      -- Clear last_active_visual if it was for this buffer
      if M.state.last_active_visual_selection and M.state.last_active_visual_selection.bufnr == current_buf then
        M.state.last_active_visual_selection = nil
      end
    end
  else
    local last_visual = M.state.last_active_visual_selection

    if M.state.demotion_timer then
      -- A demotion is already pending. While the cursor is still on the flushed position the
      -- held visual selection must be preserved (an idle re-entry here must not wipe it before
      -- the cursor actually moves -- matters when visual_demotion_delay_ms >= debounce_ms).
      -- Once the cursor has left (it moved, or this is another buffer), report the cursor and end the
      -- hold: M.state.latest_selection is no longer the held selection, and a later return to the
      -- flushed position must not read as "unmoved".
      if cursor_unmoved_since_flush(current_buf) then
        current_selection = M.state.latest_selection
      else
        current_selection = M.get_cursor_position()
        clear_held_state()
      end
    elseif
      last_visual
      and last_visual.bufnr == current_buf
      and last_visual.selection_data
      and not last_visual.selection_data.selection.isEmpty
    then
      -- We just exited visual mode in this buffer, and no demotion timer is running for it.
      -- Keep M.state.latest_selection as is (it's the visual one from the previous update).
      -- The 'current_selection' for comparison should also be this visual one.
      current_selection = M.state.latest_selection

      local timer = uv.new_timer()
      assert(timer, "Expected uv.new_timer() to return a timer handle")

      M.state.demotion_timer = timer
      timer:start(
        M.state.visual_demotion_delay_ms,
        0, -- 0 repeat = one-shot
        vim.schedule_wrap(function()
          -- Ignore stale timers (e.g., cancelled and replaced before callback runs)
          if M.state.demotion_timer ~= timer then
            return
          end

          -- Clear state so _cancel_demotion_timer() is a no-op if called after firing.
          M.state.demotion_timer = nil

          timer:stop()
          timer:close()

          M.handle_selection_demotion(current_buf) -- Pass buffer at time of scheduling
        end)
      )
    else
      -- Genuinely in normal mode, no recent visual exit, no pending demotion. The
      -- selection_changed protocol reflects the active editor, so report this buffer's
      -- cursor. Any held visual selection (for this buffer, or one navigated away from
      -- without moving the cursor) is no longer current -- clear its tracked state so it
      -- does not leak across buffer switches.
      current_selection = M.get_cursor_position()
      M.state.last_active_visual_selection = nil
      M.state.cursor_at_flush = nil
    end
  end

  -- If current_selection could not be determined (e.g. get_visual_selection was nil and no other path set it)
  -- default to cursor position to avoid errors.
  if not current_selection then
    current_selection = M.get_cursor_position()
  end

  local changed = M.has_selection_changed(current_selection)

  if changed then
    M.state.latest_selection = current_selection
    if M.server then
      M.send_selection_update(current_selection)
    end
  end
end

---Handles the demotion of a visual selection after a delay.
---Called by the demotion_timer.
---@param original_bufnr_when_scheduled number The buffer number that was active when demotion was scheduled.
function M.handle_selection_demotion(original_bufnr_when_scheduled)
  -- Timer object is already stopped and cleared by its own callback wrapper or cancellation points.
  -- M.state.demotion_timer should be nil here if it fired normally or was cancelled.

  if not M.state.tracking_enabled then
    return
  end

  local current_buf = vim.api.nvim_get_current_buf()

  -- Condition 1: Switched to a Claude terminal. The timer does nothing there: the selection stays held, and so does
  -- last_active_visual_selection. A new terminal is not registered when its BufEnter fires, so nothing cancelled this
  -- demotion then, and a short delay lets it fire before the debounce of the terminal does. When you come back,
  -- update_selection keeps the selection while the cursor is where you released it, as it does when you never left
  -- (Condition 3). It is the check that update_selection and the flush use, so a terminal that only its name marks
  -- counts too.
  if M.is_claude_terminal_buffer(current_buf) then
    return
  end

  local current_mode_info = vim.api.nvim_get_mode()

  -- Condition 2: Back in Visual Mode in the Original Buffer
  if current_buf == original_bufnr_when_scheduled and is_visual_mode(current_mode_info.mode) then
    -- A new visual selection will take precedence. M.state.latest_selection will be updated by main flow.
    if
      M.state.last_active_visual_selection
      and M.state.last_active_visual_selection.bufnr == original_bufnr_when_scheduled
    then
      M.state.last_active_visual_selection = nil
    end
    return
  end

  -- Condition 3: Still in Original Buffer & Not Visual & Not Claude Term -> Demote
  if current_buf == original_bufnr_when_scheduled then
    -- Only demote once the cursor has actually moved since the selection was flushed.
    -- This lets a held selection persist (matching the official VS Code extension, and
    -- fixing the external-Claude case where there is no in-Neovim Claude terminal to
    -- switch to), while still clearing a stale selection as soon as the user navigates
    -- away from it. last_active_visual_selection is intentionally left intact when the
    -- cursor is unmoved so a later cursor move re-arms demotion. See issue #246.
    if cursor_unmoved_since_flush(current_buf) then
      return
    end

    local new_sel_for_demotion = M.get_cursor_position()
    -- Check if this new cursor position is actually different from the (visual) latest_selection
    if M.has_selection_changed(new_sel_for_demotion) then
      M.state.latest_selection = new_sel_for_demotion
      if M.server then
        M.send_selection_update(M.state.latest_selection)
      end
    end
    -- No change detected in selection
  end
  -- User switched to different buffer

  -- The pending demotion for the original buffer is resolved: clear its tracked state.
  if
    M.state.last_active_visual_selection
    and M.state.last_active_visual_selection.bufnr == original_bufnr_when_scheduled
  then
    M.state.last_active_visual_selection = nil
  end
  if M.state.cursor_at_flush and M.state.cursor_at_flush.bufnr == original_bufnr_when_scheduled then
    M.state.cursor_at_flush = nil
  end
end

---Validates if we're in a valid visual selection mode
---@return boolean valid, string? error - true if valid, false and error message if not
local function validate_visual_mode()
  local current_nvim_mode = vim.api.nvim_get_mode().mode
  local fixed_anchor_pos_raw = vim.fn.getpos("v")

  if not is_visual_mode(current_nvim_mode) then
    return false, "not in visual mode"
  end

  if fixed_anchor_pos_raw[2] == 0 then
    return false, "no visual selection mark"
  end

  return true, nil
end

---Determines the effective visual mode character.
---Prefers the LIVE mode; `vim.fn.visualmode()` (the LAST COMPLETED visual mode) is only
---used as a fallback when not currently in a visual mode. Trusting `visualmode()` while
---live in a different visual mode misclassifies the selection -- e.g. a fresh linewise
---`V` made right after a charwise selection would be extracted charwise, broadcasting a
---single character (or an empty selection on an empty line) instead of the whole line.
---See issue #246.
---@return string|nil - the visual mode character or nil if invalid
local function get_effective_visual_mode()
  local live_type = utils.selection_type(vim.api.nvim_get_mode().mode)
  if live_type then
    return live_type
  end

  -- Not currently in a visual mode: fall back to the last completed visual mode.
  local visual_fn_mode_char = vim.fn.visualmode()
  if visual_fn_mode_char and visual_fn_mode_char ~= "" then
    return visual_fn_mode_char
  end

  return nil
end

---Gets the start and end coordinates of the visual selection
---@return table, table - start_coords and end_coords with lnum and col fields
local function get_selection_coordinates()
  local fixed_anchor_pos_raw = vim.fn.getpos("v")
  local current_cursor_nvim = vim.api.nvim_win_get_cursor(0)

  -- Convert to 1-indexed line and 1-indexed column for consistency
  local p1 = { lnum = fixed_anchor_pos_raw[2], col = fixed_anchor_pos_raw[3] }
  local p2 = { lnum = current_cursor_nvim[1], col = current_cursor_nvim[2] + 1 }

  -- Determine chronological start/end based on line, then column
  if p1.lnum < p2.lnum or (p1.lnum == p2.lnum and p1.col <= p2.col) then
    return p1, p2
  else
    return p2, p1
  end
end

---Returns the byte index of the last selected byte on the last line of a charwise or blockwise selection.
---Cutting inside a multibyte character would put invalid UTF-8 into selection_changed, so the selection takes
---the whole end character. With 'selection' set to exclusive, a selection of more than one position ends after
---the character before it instead.
---@param line string the selection's last line
---@param start_coords table
---@param end_coords table
---@return integer
local function selection_end_byte(line, start_coords, end_coords)
  local col = code_point_start(line, end_coords.col)
  local one_position = start_coords.lnum == end_coords.lnum and start_coords.col == col
  -- vim.fn passes a Lua string with a NUL byte as a Blob. Neovim keeps NUL as NL in a line, and both are one byte.
  line = line:gsub("%z", "\n")
  -- byteidx and charidx count characters the way `y` does: a code point with its composing characters, and on
  -- Neovim 0.11+ a grapheme cluster, where a control such as a TAB, U+0085 or U+200B is a character of its own.
  -- A regex such as `\_.` still joins a composing character to a control.
  if vim.o.selection == "exclusive" and not one_position then
    -- Neovim ends after the character that holds byte col - 1. On 0.11+ that can be a cluster that reaches past
    -- col, such as स्ते when col is its त. Without a character before col, the selection ends at the line start.
    if col <= 1 then
      return 0
    end
    return vim.fn.byteidx(line, vim.fn.charidx(line, col - 2) + 1)
  end
  if col > #line then
    return col
  end
  -- The character that starts at byte col, counted from col: the cursor can stand on the त of स्ते on 0.11+, and
  -- `y` then takes ते.
  return col - 1 + vim.fn.byteidx(line:sub(col), 1)
end

---Handles an end past the last character of its line, which `v$` and `l` past the last character make. A charwise
---selection then includes the line break and ends at the start of the next line: Neovim yanks that line break, and
---VS Code ends such a selection there. Neovim yanks no line break after the buffer's last line, a blockwise
---selection never includes one, and with 'virtualedit' containing `all` the end is a virtual space instead, so
---those end at the end of the line. On an empty line that is character 1, and so is the end of a block whose last
---row is empty: Claude Code counts an end at character 0 as the line before, which would leave the line out.
---@param bufnr integer
---@param visual_mode string
---@param lines_content string[] the selection's lines. The next line is appended when the end moves there.
---@param end_coords table
local function end_past_line(bufnr, visual_mode, lines_content, end_coords)
  local last_line = lines_content[#lines_content]
  local block_on_empty_row = visual_mode == "\22" and last_line == ""
  if end_coords.col <= #last_line and not block_on_empty_row then
    return
  end
  local line_break = visual_mode == "v" and not vim.o.virtualedit:find("all", 1, true)
  if line_break and end_coords.lnum < vim.api.nvim_buf_line_count(bufnr) then
    end_coords.lnum = end_coords.lnum + 1
    end_coords.col = 0
    table.insert(lines_content, vim.api.nvim_buf_get_lines(bufnr, end_coords.lnum - 1, end_coords.lnum, false)[1])
  else
    end_coords.col = math.max(#last_line, 1)
  end
end

---Extracts text for linewise visual selection and sets its end to the end of the last line. When the last line is
---empty, the end moves to the start of the next line and the text gets that line break: Claude Code counts an end
---at character 0 as the line before, which would leave the empty line out. The buffer's last line has no next
---line, so an empty one ends at character 1.
---@param bufnr integer
---@param lines_content table - array of line strings
---@param start_coords table - start coordinates
---@param end_coords table - end coordinates
---@return string text - the extracted text
local function extract_linewise_text(bufnr, lines_content, start_coords, end_coords)
  start_coords.col = 1 -- Linewise selection effectively starts at column 1
  local text = table.concat(lines_content, "\n")
  end_coords.col = #lines_content[#lines_content]
  if end_coords.col == 0 then
    if end_coords.lnum < vim.api.nvim_buf_line_count(bufnr) then
      end_coords.lnum = end_coords.lnum + 1
      return text .. "\n"
    end
    end_coords.col = 1
  end
  return text
end

---Extracts text for characterwise visual selection
---@param lines_content table - array of line strings
---@param start_coords table - start coordinates
---@param end_coords table - end coordinates
---@return string|nil text - the extracted text or nil if invalid
local function extract_characterwise_text(lines_content, start_coords, end_coords)
  if start_coords.lnum == end_coords.lnum then
    if not lines_content[1] then
      return nil
    end
    return string.sub(lines_content[1], start_coords.col, end_coords.col)
  else
    if not lines_content[1] or not lines_content[#lines_content] then
      return nil
    end

    local text_parts = {}
    table.insert(text_parts, string.sub(lines_content[1], start_coords.col))
    for i = 2, #lines_content - 1 do
      table.insert(text_parts, lines_content[i])
    end
    table.insert(text_parts, string.sub(lines_content[#lines_content], 1, end_coords.col))
    return table.concat(text_parts, "\n")
  end
end

---Calculates LSP-compatible position coordinates
---@param start_coords table - start coordinates
---@param end_coords table - end coordinates
---@param visual_mode string - the visual mode character
---@return table position - LSP position object with start and end fields
local function calculate_lsp_positions(start_coords, end_coords, visual_mode)
  local lsp_start_line = start_coords.lnum - 1
  local lsp_end_line = end_coords.lnum - 1
  local lsp_start_char

  if visual_mode == "V" then
    lsp_start_char = 0 -- Linewise selection always starts at character 0
  else
    lsp_start_char = start_coords.col - 1
  end
  local lsp_end_char = end_coords.col

  return {
    start = { line = lsp_start_line, character = lsp_start_char },
    ["end"] = { line = lsp_end_line, character = lsp_end_char },
  }
end

---Gets the current visual selection details.
---@return table|nil selection A table containing selection text, file path, URL, and
---start/end positions, or nil if no visual selection exists.
function M.get_visual_selection()
  local valid = validate_visual_mode()
  if not valid then
    return nil
  end

  local visual_mode = get_effective_visual_mode()
  if not visual_mode then
    return nil
  end

  local start_coords, end_coords = get_selection_coordinates()

  local current_buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(current_buf)

  local lines_content = vim.api.nvim_buf_get_lines(
    current_buf,
    start_coords.lnum - 1, -- Convert to 0-indexed
    end_coords.lnum, -- nvim_buf_get_lines end is exclusive
    false
  )

  if #lines_content == 0 then
    return nil
  end

  local final_text
  if visual_mode == "V" then
    final_text = extract_linewise_text(current_buf, lines_content, start_coords, end_coords)
  elseif visual_mode == "v" or visual_mode == "\22" then
    -- Blockwise ("\22") is approximated as the contiguous charwise span: selection_changed
    -- carries a single start/end range and cannot represent a rectangular block. Proper
    -- per-column block extraction is a follow-up.
    start_coords.col = code_point_start(lines_content[1], start_coords.col)
    end_coords.col = selection_end_byte(lines_content[#lines_content], start_coords, end_coords)
    end_past_line(current_buf, visual_mode, lines_content, end_coords)
    final_text = extract_characterwise_text(lines_content, start_coords, end_coords)
    if not final_text then
      return nil
    end
  else
    return nil
  end

  local lsp_positions = calculate_lsp_positions(start_coords, end_coords, visual_mode)

  return {
    text = utils.valid_utf8(final_text),
    filePath = file_path,
    fileUrl = "file://" .. file_path,
    selection = {
      start = lsp_positions.start,
      ["end"] = lsp_positions["end"],
      isEmpty = (not final_text or #final_text == 0),
    },
  }
end

---Gets the just-completed visual selection from the `'<` and `'>` marks.
---Unlike `get_visual_selection()`, this does NOT require the editor to currently be in
---visual mode, so it can be called from a `ModeChanged` (visual -> normal) handler where
---`nvim_get_mode()` already reports normal mode but the marks are still valid. The marks
---are always in chronological order (`'<` before `'>`).
---Only valid immediately on visual exit: it pairs the buffer-local `'<`/`'>` marks with the
---GLOBAL `vim.fn.visualmode()`, so both must describe the same just-completed selection
---(do not call it after an unrelated visual selection in another buffer).
---@return table|nil selection A selection table matching get_visual_selection()'s shape, or nil.
function M.get_visual_selection_from_marks()
  local visual_mode = vim.fn.visualmode()
  if not visual_mode or visual_mode == "" then
    return nil
  end

  local start_pos = vim.fn.getpos("'<")
  local end_pos = vim.fn.getpos("'>")
  if start_pos[2] == 0 or end_pos[2] == 0 then
    return nil -- no recorded visual selection
  end

  local current_buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(current_buf)

  local start_coords = { lnum = start_pos[2], col = start_pos[3] }
  local end_coords = { lnum = end_pos[2], col = end_pos[3] }

  local lines_content = vim.api.nvim_buf_get_lines(
    current_buf,
    start_coords.lnum - 1, -- Convert to 0-indexed
    end_coords.lnum, -- nvim_buf_get_lines end is exclusive
    false
  )

  if #lines_content == 0 then
    return nil
  end

  -- For linewise selections (and `$`), the `'>` column can be MAXCOL (2147483647). Clamp it
  -- to the last line's length + 1 so it never overflows string.sub / LSP character math.
  local last_line = lines_content[#lines_content] or ""
  if end_coords.col > #last_line + 1 then
    end_coords.col = #last_line + 1
  end

  local final_text
  if visual_mode == "V" then
    final_text = extract_linewise_text(current_buf, lines_content, start_coords, end_coords)
  elseif visual_mode == "v" or visual_mode == "\22" then
    -- Blockwise ("\22") is approximated as the contiguous charwise span (matching
    -- get_visual_selection), since selection_changed carries a single start/end range and
    -- cannot represent a rectangular block. Proper per-column block extraction is a follow-up.
    start_coords.col = code_point_start(lines_content[1], start_coords.col)
    end_coords.col = selection_end_byte(last_line, start_coords, end_coords)
    end_past_line(current_buf, visual_mode, lines_content, end_coords)
    final_text = extract_characterwise_text(lines_content, start_coords, end_coords)
    if not final_text then
      return nil
    end
  else
    return nil
  end

  local lsp_positions = calculate_lsp_positions(start_coords, end_coords, visual_mode)

  return {
    text = utils.valid_utf8(final_text),
    filePath = file_path,
    fileUrl = "file://" .. file_path,
    selection = {
      start = lsp_positions.start,
      ["end"] = lsp_positions["end"],
      isEmpty = (not final_text or #final_text == 0),
    },
  }
end

---Flushes the just-completed visual selection synchronously when leaving visual mode.
---Captures the selection from the `'<`/`'>` marks, records it as the active visual
---selection, cancels any pending demotion, and broadcasts it if it changed. This closes
---the debounce race where a selection made and released faster than `debounce_ms` was
---never broadcast at all (issue #246). The Claude terminal buffer is ignored, mirroring
---`update_selection()`. Deduplicates against the last sent selection so a selection
---already broadcast by the in-visual debounce is not sent twice on exit. If the buffer
---was changed by a consuming operator in visual mode (d/c/>/x), the marks no longer
---describe the user's selection, so the flush is skipped to avoid broadcasting stale,
---post-edit text as a phantom selection.
function M.flush_visual_selection()
  if not M.state.tracking_enabled then
    return
  end

  local current_buf = vim.api.nvim_get_current_buf()

  if M.is_claude_terminal_buffer(current_buf) then
    return
  end

  -- Skip when an operator changed the buffer's text since visual entry (d/c/x...): the '<,'>
  -- marks then point at post-edit text the user never selected. This is intentionally
  -- conservative -- it also skips in-place transforms that leave a valid selection
  -- (gU/gu/~/J/=), because they cannot be told apart from consuming operators by the marks
  -- alone (both leave a non-empty, in-bounds region). Such fast transforms simply are not
  -- flushed; the prior behavior never broadcast them either (they lost the debounce race),
  -- so this is a residual non-broadcast, not a regression. A plugin's edit in visual mode or
  -- a write does not skip: the selection is still on the screen (see note_visual_edit).
  local entry = M.state.visual_entry
  if entry and entry.bufnr == current_buf and (entry.consumed or entry.unchecked_edits > 0) then
    -- The operator consumed the selection. Starting it already ended the hold on any selection from before,
    -- whether or not that one's text is intact, and an in-visual update may have sent this one: report the
    -- cursor now. The debounce does nothing in the Claude terminal, so waiting could leave a selection there.
    clear_held_state()
    local held = M.state.latest_selection
    if held and not held.selection.isEmpty then
      M.update_selection()
    end
    return
  end

  local selection = M.get_visual_selection_from_marks()
  if not selection or selection.selection.isEmpty then
    return
  end

  -- Record the cursor position at flush time so demotion only fires after a real move.
  M.state.cursor_at_flush = { bufnr = current_buf, pos = vim.api.nvim_win_get_cursor(0) }
  record_selection_read(current_buf)
  M.state.last_active_visual_selection = {
    bufnr = current_buf,
    selection_data = vim.deepcopy(selection),
    timestamp = vim.loop.now(),
  }

  M._cancel_demotion_timer()

  if M.has_selection_changed(selection) then
    M.state.latest_selection = selection
    if M.server then
      M.send_selection_update(selection)
    end
  end
end

---Gets the cursor position when no visual selection is active.
---@param winid integer|nil Window to read; nil reads the current window.
---@return table A table containing an empty text, file path, URL, and cursor
---position as start/end, with isEmpty set to true.
function M.get_cursor_position(winid)
  local cursor_pos = vim.api.nvim_win_get_cursor(winid or 0)
  local current_buf = winid and vim.api.nvim_win_get_buf(winid) or vim.api.nvim_get_current_buf()
  return cursor_selection(current_buf, cursor_pos[1], cursor_pos[2])
end

---Checks if the selection has changed compared to the latest stored selection.
---@param new_selection table|nil The new selection object to compare.
---@return boolean changed true if the selection has changed, false otherwise.
function M.has_selection_changed(new_selection)
  local old_selection = M.state.latest_selection

  if not new_selection then
    return old_selection ~= nil
  end

  if not old_selection then
    return true
  end

  if old_selection.filePath ~= new_selection.filePath then
    return true
  end

  if old_selection.text ~= new_selection.text then
    return true
  end

  if
    old_selection.selection.start.line ~= new_selection.selection.start.line
    or old_selection.selection.start.character ~= new_selection.selection.start.character
    or old_selection.selection["end"].line ~= new_selection.selection["end"].line
    or old_selection.selection["end"].character ~= new_selection.selection["end"].character
  then
    return true
  end

  return false
end

---Sends the selection update to the Claude server.
---@param selection table The selection object to send.
function M.send_selection_update(selection)
  M.server.broadcast("selection_changed", selection)
end

---Whether a buffer is the Claude terminal, which selection tracking ignores.
---A buffer that was wiped is not: a stored buffer number can name one (a popup that wipes itself when you leave
---it), and nvim_buf_get_name() raises an error for it.
---@param bufnr integer
---@return boolean
function M.is_claude_terminal_buffer(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  -- A terminal buffer is named term://{cwd}//{pid}:{cmd}. Look for claude in the command
  -- only, so a shell started in a directory such as claudecode.nvim does not count.
  local term_cmd = vim.api.nvim_buf_get_name(bufnr):match("^term://.-//%d+:(.*)$")
  if term_cmd and term_cmd:lower():find("claude", 1, true) then
    return true
  end
  if terminal then
    if type(terminal.get_all_terminal_bufnrs) == "function" then
      for _, term_bufnr in ipairs(terminal.get_all_terminal_bufnrs()) do
        if bufnr == term_bufnr then
          return true
        end
      end
    end
    local claude_term_bufnr = terminal.get_active_terminal_bufnr()
    if claude_term_bufnr and bufnr == claude_term_bufnr then
      return true
    end
  end
  return false
end

---Gets the latest recorded selection.
---@return table|nil The latest selection object, or nil if none recorded.
function M.get_latest_selection()
  return M.state.latest_selection
end

---Sends the current selection to Claude.
---This function is typically invoked by a user command. It forces an immediate
---update and sends the latest selection.
function M.send_current_selection()
  if not M.state.tracking_enabled or not M.server then
    logger.error("selection", "Claude Code is not running")
    return
  end

  M.update_selection()

  local selection = M.state.latest_selection

  if not selection then
    logger.error("selection", "No selection available")
    return
  end

  M.send_selection_update(selection)

  vim.api.nvim_echo({ { "Selection sent to Claude", "Normal" } }, false, {})
end

---Gets selection from range marks (e.g., when using :'<,'> commands)
---@param line1 number The start line (1-indexed)
---@param line2 number The end line (1-indexed)
---@return table|nil A table containing selection text, file path, URL, and
---start/end positions, or nil if invalid range
function M.get_range_selection(line1, line2)
  if not line1 or not line2 or line1 < 1 or line2 < 1 or line1 > line2 then
    return nil
  end

  local current_buf = vim.api.nvim_get_current_buf()
  local file_path = vim.api.nvim_buf_get_name(current_buf)

  -- Get the total number of lines in the buffer
  local total_lines = vim.api.nvim_buf_line_count(current_buf)

  -- Ensure line2 doesn't exceed buffer bounds
  if line2 > total_lines then
    line2 = total_lines
  end

  local lines_content = vim.api.nvim_buf_get_lines(
    current_buf,
    line1 - 1, -- Convert to 0-indexed
    line2, -- nvim_buf_get_lines end is exclusive
    false
  )

  if #lines_content == 0 then
    return nil
  end

  local final_text = table.concat(lines_content, "\n")

  -- For range selections, we treat them as linewise
  local lsp_start_line = line1 - 1 -- Convert to 0-indexed
  local lsp_end_line = line2 - 1
  local lsp_start_char = 0
  local lsp_end_char = #lines_content[#lines_content]

  return {
    text = final_text or "",
    filePath = file_path,
    fileUrl = "file://" .. file_path,
    selection = {
      start = { line = lsp_start_line, character = lsp_start_char },
      ["end"] = { line = lsp_end_line, character = lsp_end_char },
      isEmpty = (not final_text or #final_text == 0),
    },
  }
end

---Sends an at_mentioned notification for the current visual selection.
---@param line1 number|nil Optional start line for range-based selection
---@param line2 number|nil Optional end line for range-based selection
function M.send_at_mention_for_visual_selection(line1, line2)
  if not M.state.tracking_enabled then
    logger.error("selection", "Selection tracking is not enabled.")
    return false
  end

  -- Check if Claude Code integration is running (server may or may not have clients)
  local claudecode_main = require("claudecode")
  if not claudecode_main.state.server then
    logger.error("selection", "Claude Code integration is not running.")
    return false
  end

  local sel_to_send

  -- If range parameters are provided, use them (for :'<,'> commands)
  if line1 and line2 then
    sel_to_send = M.get_range_selection(line1, line2)
    if not sel_to_send or sel_to_send.selection.isEmpty then
      logger.warn("selection", "Invalid range selection to send as at-mention.")
      return false
    end
  else
    -- Use existing logic for visual mode or tracked selection
    sel_to_send = M.state.latest_selection

    if not sel_to_send or sel_to_send.selection.isEmpty then
      -- Fallback: try to get current visual selection directly.
      -- This helps if latest_selection was demoted or command was too fast.
      local current_visual = M.get_visual_selection()
      if current_visual and not current_visual.selection.isEmpty then
        sel_to_send = current_visual
      else
        logger.warn("selection", "No visual selection to send as at-mention.")
        return false
      end
    end
  end

  -- Sanity check: ensure the selection is for the current buffer
  local current_buf_name = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
  if sel_to_send.filePath ~= current_buf_name then
    logger.warn(
      "selection",
      "Tracked selection is for '"
        .. sel_to_send.filePath
        .. "', but current buffer is '"
        .. current_buf_name
        .. "'. Not sending."
    )
    return false
  end

  -- Use connection-aware broadcasting from main module
  local file_path = sel_to_send.filePath
  local start_line = sel_to_send.selection.start.line -- Already 0-indexed from selection module
  local end_line = sel_to_send.selection["end"].line -- Already 0-indexed
  -- A tracked selection that ends at character 0 of a line, such as `v$`, ends after the line break of the line
  -- before. A range ends on its last line, which can be empty.
  if not (line1 and line2) and sel_to_send.selection["end"].character == 0 and end_line > start_line then
    end_line = end_line - 1
  end

  local success, error_msg = claudecode_main.send_at_mention(file_path, start_line, end_line, "ClaudeCodeSend")

  if success then
    logger.debug("selection", "Visual selection sent as at-mention.")

    return true
  else
    logger.error("selection", "Failed to send at-mention: " .. (error_msg or "unknown error"))
    return false
  end
end
return M
