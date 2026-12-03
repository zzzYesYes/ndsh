--- Chat message area: a readonly markdown buffer behind a writer API.
--- Projection output and (later) live stream chunks both go through these
--- functions; nothing else edits the buffer. Text appends at the tail; a
--- tool result is inserted under its own header, so calls that run in
--- parallel stay attributed.
local M = {}

local ICONS = { running = "⠋", ok = "✓", err = "✗" }

---One tool call whose result has not been written yet.
---@class NdsToolRecord
---@field id string wire call id
---@field line integer 0-based header line
---@field name string
---@field summary string
---@field done boolean result received, output not written yet
---@field output string

---Per-buffer writer state.
---@class NdsChatState
---@field empty boolean no content appended yet
---@field msg_open boolean a begin_message without end_message
---@field tools table<string, NdsToolRecord>
---@field replaying boolean|nil replaying history: queue folds, skip UI churn
---@field pending_folds integer[][]|nil { first, last } 0-based fold ranges
---@field deferred_folds integer[][]|nil folds queued while the pane was hidden
local states = {}

local function state(buf)
  local s = states[buf]
  assert(s, "ndsh: unknown chat buffer")
  return s
end

local function with_modifiable(buf, fn)
  vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
  local ok, err = pcall(fn)
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  if not ok then
    error(err)
  end
end

---Append lines at the end of the buffer, replacing the initial empty line
---on the first write.
local function append_lines(buf, lines)
  if #lines == 0 then
    return
  end
  local s = state(buf)
  with_modifiable(buf, function()
    if s.empty then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      s.empty = false
    else
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, lines)
    end
  end)
end

local function highlight_line(buf, lnum, group)
  vim.api.nvim_buf_set_extmark(buf, M._ns, lnum, 0, {
    line_hl_group = group,
  })
end

local function find_window(buf)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  return nil
end

---Fold [first, last] (0-based, inclusive) closed. Requires the chat window's
---foldmethod=manual; silently skipped when the buffer is not displayed.
local function fold_range(buf, first, last)
  if last <= first then
    return
  end
  local s = states[buf]
  if s and s.replaying then
    -- Replay inserts tool output mid-buffer; creating a fold per insert
    -- re-renders the whole transcript (and treesitter) thousands of times.
    -- Queue the final ranges and create them once when replay ends.
    s.pending_folds = s.pending_folds or {}
    s.pending_folds[#s.pending_folds + 1] = { first, last }
    return
  end
  local win = find_window(buf)
  if not win then
    -- The pane is hidden (e.g. a mid-run session switch): folds are
    -- window-local, so remember the range and create it when the pane is
    -- displayed again. Without this the block can never be folded.
    if s then
      s.deferred_folds = s.deferred_folds or {}
      s.deferred_folds[#s.deferred_folds + 1] = { first, last }
    end
    return
  end
  vim.api.nvim_win_call(win, function()
    vim.cmd(("silent! %d,%dfold"):format(first + 1, last + 1))
  end)
end

---Apply the conversation's configured markdown highlighter. Treesitter is
---richer but parses the whole transcript when attached; legacy syntax is
---lazy by viewport. The mode is fixed for the conversation's lifetime.
---@param buf integer
local function start_highlighting(buf)
  local s = state(buf)
  if s.highlight == "treesitter" then
    if vim.treesitter.highlighter and vim.treesitter.highlighter.active[buf] then
      return
    end
    if not pcall(vim.treesitter.start, buf, "markdown") then
      -- Parser missing: fall back to the runtime's markdown syntax.
      pcall(vim.api.nvim_set_option_value, "syntax", "markdown", { buf = buf })
    end
  else
    pcall(vim.treesitter.stop, buf)
    pcall(vim.api.nvim_set_option_value, "syntax", "markdown", { buf = buf })
  end
end

---Create the chat buffer and its buffer-local conveniences.
---@param keys table|nil cfg.keys for optional tab navigation maps
---@param suffix string unique name suffix (conversation id)
---@param highlight "syntax"|"treesitter"|nil markdown highlighter
---@return integer buf
function M.create(keys, suffix, highlight)
  M._ns = M._ns or vim.api.nvim_create_namespace("ndsh")
  vim.api.nvim_set_hl(0, "NDSHUserHeader", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "NDSHAssistantHeader", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "NDSHToolRunning", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "NDSHToolOk", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "NDSHToolErr", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "NDSHThinking", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "NDSHModePlanActive", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "NDSHModePlanInactive", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "NDSHBranch", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "NDSHSandboxWarn", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "NDSHNewOutput", { link = "DiagnosticWarn", default = true })

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "hide", { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  -- Own filetype so statusline plugins can be disabled for panel windows;
  -- markdown treesitter highlighting is attached explicitly (soft dep).
  vim.api.nvim_set_option_value("filetype", "ndsh", { buf = buf })
  -- Named (uniquely per conversation), so :edit in the pane cannot reuse
  -- this buffer for a file.
  vim.api.nvim_buf_set_name(buf, "ndsh://chat/" .. suffix)
  states[buf] = {
    empty = true,
    msg_open = false,
    tools = {},
    highlight = highlight or "syntax",
  }
  start_highlighting(buf)

  vim.keymap.set("n", "q", function()
    require("ndsh").close()
  end, { buffer = buf, desc = "Close ndsh panel" })
  vim.keymap.set("n", "i", function()
    require("ndsh").focus_input()
  end, { buffer = buf, desc = "Jump to ndsh input" })
  vim.keymap.set("n", "<Tab>", "za", { buffer = buf, desc = "Toggle fold" })
  vim.keymap.set("n", "s", function()
    require("ndsh").messages()
  end, { buffer = buf, desc = "Scan ndsh messages" })
  -- Block navigation: J/K jump between messages (buffer-local only — J's
  -- join and K's lookup keep working in every other buffer).
  vim.keymap.set("n", "J", function()
    require("ndsh.ui.messages").goto_block(buf, 1, vim.v.count1)
  end, { buffer = buf, desc = "Next ndsh message" })
  vim.keymap.set("n", "K", function()
    require("ndsh.ui.messages").goto_block(buf, -1, vim.v.count1)
  end, { buffer = buf, desc = "Previous ndsh message" })
  vim.keymap.set("n", "<Esc>", function()
    require("ndsh").cancel()
  end, { buffer = buf, desc = "Interrupt ndsh turn" })
  require("ndsh.ui.input")._map_tab_nav(buf, keys or {})
  return buf
end

---@param buf integer
---@param role "user"|"assistant"
function M.begin_message(buf, role)
  local s = state(buf)
  assert(not s.msg_open, "ndsh: nested begin_message")
  s.msg_open = true
  if role == "user" then
    local lnum = s.empty and 0 or vim.api.nvim_buf_line_count(buf)
    append_lines(buf, { "❯ You" })
    highlight_line(buf, lnum, "NDSHUserHeader")
  else
    local lnum = s.empty and 0 or vim.api.nvim_buf_line_count(buf)
    append_lines(buf, { "● ndsh" })
    highlight_line(buf, lnum, "NDSHAssistantHeader")
  end
end

---@param buf integer
---@param text string
function M.append(buf, text)
  assert(state(buf).msg_open, "ndsh: append outside message")
  append_lines(buf, vim.split(text, "\n", { plain = true }))
end

---@param buf integer
function M.end_message(buf)
  local s = state(buf)
  assert(s.msg_open, "ndsh: end_message without begin_message")
  s.msg_open = false
  append_lines(buf, { "" })
end

---Start a collapsible tool block: status line now, result under a fold later.
---@param buf integer
---@param id string
---@param name string
---@param summary string
function M.tool_begin(buf, id, name, summary)
  local s = state(buf)
  local lnum = s.empty and 0 or vim.api.nvim_buf_line_count(buf)
  local label = ("%s %s · %s"):format(ICONS.running, name, summary)
  append_lines(buf, { label })
  s.tools[id] = {
    id = id,
    line = lnum,
    name = name,
    summary = summary,
    done = false,
    output = "",
  }
  highlight_line(buf, lnum, "NDSHToolRunning")
end

---Keep queued fold ranges aligned when lines are inserted above them.
---@param list integer[][]|nil
---@param at integer 0-based insertion index
---@param count integer
local function shift_folds(list, at, count)
  if not list then
    return
  end
  for _, range in ipairs(list) do
    if range[1] >= at then
      range[1] = range[1] + count
      range[2] = range[2] + count
    elseif range[2] >= at then
      range[2] = range[2] + count
    end
  end
end

---Insert lines at a 0-based index and keep every still-open tool header's
---recorded line accurate.
---@param buf integer
---@param at integer insertion index (the line currently at `at` moves down)
---@param lines string[]
---@param s NdsChatState
local function insert_at(buf, at, lines, s)
  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, at, at, false, lines)
  end)
  for _, t in pairs(s.tools) do
    if t.line >= at then
      t.line = t.line + #lines
    end
  end
  shift_folds(s.pending_folds, at, #lines)
  shift_folds(s.deferred_folds, at, #lines)
end

---Write one finished tool's output under its own header and fold the block.
---The blank separator always follows the fold, even while closed (same as
---messages), so a closed block reads as just its header.
---@param buf integer
---@param s NdsChatState
---@param rec NdsToolRecord
local function render_tool(buf, s, rec)
  local block = {}
  if rec.output ~= "" then
    for _, line in ipairs(vim.split(rec.output, "\n", { plain = true })) do
      block[#block + 1] = "  │ " .. line
    end
  end
  block[#block + 1] = ""
  insert_at(buf, rec.line + 1, block, s)
  if #block > 1 then
    -- Fold the header WITH the output: a fold must span at least two lines,
    -- so a one-line result still folds, and the closed fold shows the
    -- header (foldtext) instead of a truncated output line.
    fold_range(buf, rec.line, rec.line + #block - 1)
  end
end

---Write finished tool blocks in header order. dsh announces every call of a
---step before any result, so a result can arrive before an earlier sibling
---has finished: it waits here instead of landing under the wrong header.
---With `force` (a step or turn boundary), finished blocks are written and
---unresolved ones are dropped, so one missing result can never stall the
---rest of the session.
---@param buf integer
---@param force boolean|nil
function M.tool_flush(buf, force)
  local s = state(buf)
  while true do
    local first
    for _, t in pairs(s.tools) do
      if not first or t.line < first.line then
        first = t
      end
    end
    if not first then
      return
    end
    if first.done then
      s.tools[first.id] = nil
      render_tool(buf, s, first)
    elseif force then
      -- No result arrived for it (interrupted turn or lost event); forget
      -- the block so later tools are not blocked behind it.
      s.tools[first.id] = nil
    else
      return
    end
  end
end

---Finish a tool block: update its status line now (the header line is still
---current), then flush whatever block is next in header order.
---@param buf integer
---@param id string
---@param ok boolean
---@param output string
function M.tool_end(buf, id, ok, output)
  local s = state(buf)
  local rec = s.tools[id]
  if not rec then
    return
  end
  rec.done = true
  rec.output = output
  local icon = ok and ICONS.ok or ICONS.err
  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, rec.line, rec.line + 1, false, {
      ("%s %s · %s"):format(icon, rec.name, rec.summary),
    })
  end)
  highlight_line(buf, rec.line, ok and "NDSHToolOk" or "NDSHToolErr")
  M.tool_flush(buf)
end

---Render a reasoning block: dimmed "thinking" header with the content
---folded closed by default, expanded inline with za/<Tab>.
---@param buf integer
---@param text string readable reasoning text
function M.reasoning(buf, text)
  local s = state(buf)
  local header_lnum = s.empty and 0 or vim.api.nvim_buf_line_count(buf)
  append_lines(buf, { "∴ thinking" })
  highlight_line(buf, header_lnum, "NDSHThinking")
  local first = vim.api.nvim_buf_line_count(buf)
  local lines = vim.split(text, "\n", { plain = true })
  append_lines(buf, lines)
  for lnum = first, first + #lines - 1 do
    highlight_line(buf, lnum, "NDSHThinking")
  end
  -- Fold the header WITH the content: a fold must span at least two lines,
  -- so single-line reasoning still folds, and the closed fold shows the
  -- header (foldtext). The blank after the fold separates it from the next
  -- block even while closed.
  fold_range(buf, header_lnum, first + #lines - 1)
  append_lines(buf, { "" })
end

---Render a dim one-line notice in the transcript (e.g. "session resumed").
---@param buf integer
---@param text string
function M.notice(buf, text)
  local s = state(buf)
  local lnum = s.empty and 0 or vim.api.nvim_buf_line_count(buf)
  append_lines(buf, { "─ " .. text .. " ─", "" })
  highlight_line(buf, lnum, "NDSHAssistantHeader")
end

---Wipe the transcript for a rebuild from wire history (resume path).
---Writer state resets with it; folds from the old content die with their
---lines, and replay recreates them.
---@param buf integer
function M.reset(buf)
  local s = state(buf)
  -- Markdown parsing on every mid-buffer tool insert makes a long-history
  -- replay quadratic in the UI. begin_replay/end_replay bracket the rebuild.
  pcall(vim.treesitter.stop, buf)
  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  end)
  s.empty = true
  s.msg_open = false
  s.tools = {}
  s.replaying = nil
  s.pending_folds = nil
  s.deferred_folds = nil
  vim.api.nvim_buf_clear_namespace(buf, M._ns, 0, -1)
end

---Enter history-replay mode: stop markdown parsing and queue folds instead
---of creating them per insert. Pair with end_replay before refreshing chrome.
---@param buf integer
function M.begin_replay(buf)
  local s = state(buf)
  s.replaying = true
  s.pending_folds = {}
  s.deferred_folds = nil
  pcall(vim.treesitter.stop, buf)
  -- Do not let legacy syntax chase the replayed buffer either; the chosen
  -- highlighter is applied once in end_replay.
  pcall(vim.api.nvim_set_option_value, "syntax", "", { buf = buf })
end

---Leave history-replay mode: create the queued folds once and apply the
---conversation's configured highlighter. The writer's extmarks still carry
---the header/tool/reasoning colors in either mode.
---@param buf integer
function M.end_replay(buf)
  local s = state(buf)
  s.replaying = false
  local folds = s.pending_folds or {}
  s.pending_folds = nil
  local win = find_window(buf)
  if #folds > 0 then
    if win then
      vim.api.nvim_win_call(win, function()
        for _, f in ipairs(folds) do
          pcall(vim.cmd, ("silent! %d,%dfold"):format(f[1] + 1, f[2] + 1))
        end
      end)
    else
      -- Replay finished while the pane was hidden: keep the ranges for
      -- flush_deferred when the conversation is shown.
      s.deferred_folds = s.deferred_folds or {}
      vim.list_extend(s.deferred_folds, folds)
    end
  end
  start_highlighting(buf)
end

---Create folds queued while the chat buffer was hidden (live appends or a
---replay that ended off-screen). Call whenever the pane is displayed.
---@param buf integer
function M.flush_deferred(buf)
  local s = states[buf]
  local folds = s and s.deferred_folds
  if not folds or #folds == 0 then
    return
  end
  local win = find_window(buf)
  if not win then
    return
  end
  s.deferred_folds = nil
  vim.api.nvim_win_call(win, function()
    for _, f in ipairs(folds) do
      pcall(vim.cmd, ("silent! %d,%dfold"):format(f[1] + 1, f[2] + 1))
    end
  end)
end

---Restore a persisted transcript into an empty chat buffer (the registry
---restore path). Raw lines plus header/tool highlighting; writer state is
---marked non-empty so live events append after the restored content.
---@param buf integer
---@param lines string[]
function M.restore(buf, lines)
  local s = state(buf)
  if not s.empty then
    return
  end
  append_lines(buf, lines)
  for i, line in ipairs(lines) do
    local hl
    if line == "❯ You" then
      hl = "NDSHUserHeader"
    elseif line == "● ndsh" or line:match("^─ .+ ─$") then
      hl = "NDSHAssistantHeader"
    elseif line == "∴ thinking" then
      hl = "NDSHThinking"
    else
      -- Tool icons are 3-byte UTF-8; byte slice, not a pattern class.
      local icon = line:sub(1, 3)
      if icon == "✓" then
        hl = "NDSHToolOk"
      elseif icon == "✗" then
        hl = "NDSHToolErr"
      elseif icon == "⠋" then
        hl = "NDSHToolRunning"
      end
    end
    if hl then
      highlight_line(buf, i - 1, hl)
    end
  end
end

---Render an error block in the transcript (e.g. a failed turn's reason).
---@param buf integer
---@param text string
function M.error(buf, text)
  local s = state(buf)
  local first = s.empty and 0 or vim.api.nvim_buf_line_count(buf)
  local lines = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    lines[#lines + 1] = "✗ " .. line
  end
  lines[#lines + 1] = ""
  append_lines(buf, lines)
  for lnum = first, first + #lines - 2 do
    highlight_line(buf, lnum, "NDSHToolErr")
  end
end

return M
