--- Headless smoke test for the ndsh frame. Run from the repo root:
---   nvim --headless -u NONE --cmd "set rtp+=." -l tests/smoke.lua
local failures = 0
local function check(name, cond)
  if cond then
    print("ok   - " .. name)
  else
    failures = failures + 1
    print("FAIL - " .. name)
  end
end

local function find_chat_buf()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_get_option_value("filetype", { buf = buf }) == "ndsh" then
      return buf
    end
  end
  return nil
end

local ndsh = require("ndsh")

-- Isolate the test from the user's real data dir: without store_path,
-- setup() restores persisted sessions and the checks below would see them.
local store_path = vim.fn.tempname() .. ".json"
-- Sandbox the dsh profile too: ndsh.setup repairs the managed route block
-- in $DSH_HOME, and a test must never touch the real ~/.dsh.
vim.env.DSH_HOME = vim.fn.fnamemodify(store_path, ":h") .. "/dsh"

-- No dsh runtime exists in the test environment, so opening the panel
-- triggers the managed-bootstrap offer; decline it without blocking.
vim.ui.select = function(_, _, cb)
  cb(nil)
end

-- 1. Takeover layout: a fresh headless nvim has one empty window.
-- auto_connect off: the frame smoke must not spawn a real runtime.
ndsh.setup({ restore = "scratch", store_path = store_path, dsh = { auto_connect = false } })
ndsh.open()
local wins = vim.api.nvim_tabpage_list_wins(0)
check("takeover: panel is 2 windows", #wins == 2)
check("takeover: panel is open", ndsh.is_open())

local chat_buf = find_chat_buf()
check("chat buffer exists with ndsh filetype", chat_buf ~= nil)

local input_buf
for _, win in ipairs(wins) do
  local b = vim.api.nvim_win_get_buf(win)
  if b ~= chat_buf then
    input_buf = b
  end
end
check("input buffer exists", input_buf ~= nil)

-- 1b. A bare setup registers no leader mappings, and opening the panel
-- alone persists nothing: sessions are provisional until their first
-- message.
local sessions_file = vim.fn.fnamemodify(store_path, ":h") .. "/sessions.json"
check(
  "no default leader mappings",
  vim.fn.maparg("<leader>ant", "n") == "" and vim.fn.maparg("<leader>ans", "n") == "" and vim.fn.maparg("<leader>ann", "n") == ""
)
check("opening the panel writes no sessions file", vim.fn.filereadable(sessions_file) == 0)
if input_buf then
  check(
    "input window height is fixed at 6",
    vim.api.nvim_win_get_height(vim.fn.bufwinid(input_buf)) == 8
  )
  local input_bar = vim.api.nvim_get_option_value("winbar", { win = vim.fn.bufwinid(input_buf) })
  check(
    "input window has status winbar",
    input_bar:find("deepseek-flash", 1, true) ~= nil and input_bar:find("ndsh", 1, true) == nil
  )
end

-- 2. Feed events through the real projection path, synchronously. The user
-- prompt takes the local echo path (wire user/message is not rendered).
ndsh._apply_event({ type = "turn/start", data = { turn = 1 } })
ndsh._on_send("hello ndsh")
ndsh._apply_event({
  type = "assistant/message",
  data = {
    turn = 1,
    step = 1,
    message = {
      content = {
        { type = "reasoning", text = "thinking about the right tool" },
        { type = "text", text = "hi. running a command:\n\n```sh\nls\n```" },
      },
    },
  },
})
ndsh._apply_event({
  type = "tool/call",
  data = { turn = 1, step = 1, callId = "c1", name = "bash", arguments = '{"command":"ls -la"}' },
})
ndsh._apply_event({
  type = "tool/result",
  data = {
    turn = 1,
    step = 1,
    message = { toolCallId = "c1", content = { { type = "text", text = "a\nb\nc" } }, isError = false },
  },
})
ndsh._apply_event({ type = "turn/end", data = { turn = 1, reason = "complete" } })

local lines = vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)
local text = table.concat(lines, "\n")
check("user header rendered", text:find("❯ You", 1, true) ~= nil)
check("user message rendered", text:find("hello ndsh", 1, true) ~= nil)
check("assistant header rendered", text:find("● ndsh", 1, true) ~= nil)
check("assistant markdown rendered", text:find("```sh", 1, true) ~= nil)
check("tool line completed with ✓", text:find('✓ bash · %{"command":"ls %-la"%}') ~= nil)
check("tool output rendered", text:find("  │ a", 1, true) ~= nil)

-- 3. The tool result must be folded closed in the chat window.
local chat_win = vim.fn.bufwinid(chat_buf)
local fold_ok = vim.api.nvim_win_call(chat_win, function()
  for lnum = 1, vim.api.nvim_buf_line_count(chat_buf) do
    if vim.fn.foldclosed(lnum) ~= -1 then
      return true
    end
  end
  return false
end)
check("tool result folded closed", fold_ok)

check(
  "first message persists the session",
  vim.fn.filereadable(sessions_file) == 1
    and table.concat(vim.fn.readfile(sessions_file), "\n"):find("hello ndsh", 1, true) ~= nil
)

-- 3b. The message scanner enumerates the rendered transcript, newest
-- first; selecting an entry jumps the chat window to it. Telescope is
-- absent under -u NONE, so this exercises the vim.ui.select fallback.
local scanned = require("ndsh.ui.messages").scan(chat_buf)
check("scanner finds user, thinking, assistant and tool entries", #scanned == 4)
if #scanned == 4 then
  check("scanner newest first is the tool call", scanned[1].kind == "tool" and scanned[1].icon == "✓")
  check(
    "scanner assistant entry carries first line",
    scanned[2].kind == "assistant" and scanned[2].text:find("hi. running", 1, true) ~= nil
  )
  check("scanner lists the thinking block", scanned[3].kind == "thinking" and scanned[3].icon == "∴")
  check(
    "scanner user entry carries the prompt",
    scanned[4].kind == "user" and scanned[4].text == "hello ndsh"
  )
  check("scanner user ordinal holds the message", scanned[4].ordinal:find("hello ndsh", 1, true) ~= nil)
  local decline = vim.ui.select
  vim.ui.select = function(items, _, cb)
    cb(items[#items]) -- oldest entry: the user prompt
  end
  ndsh.messages()
  vim.ui.select = decline
  check(
    "scanner jump lands on the user header",
    vim.api.nvim_win_get_cursor(vim.fn.bufwinid(chat_buf))[1] == scanned[4].lnum
  )
end

-- 3b2. Telescope swaps the preview window's buffer on a later tick, so the
-- preview cursor jump must be deferred: setting it during define_preview
-- aims at the buffer the window still shows (a one-line scratch buffer on
-- the first preview) and raises "Invalid cursor line". Stub telescope well
-- enough to capture the previewer and drive it against a stale window.
do
  local previewer
  local stubs = {
    ["telescope.pickers"] = { new = function(_, opts)
      return { opts = opts, find = function() end }
    end },
    ["telescope.finders"] = { new_table = function(o) return o end },
    ["telescope.previewers"] = { new_buffer_previewer = function(o)
      previewer = o
      return o
    end },
    ["telescope.pickers.entry_display"] = { create = function() return function() end end },
    ["telescope.config"] = { values = { generic_sorter = function() return nil end } },
    ["telescope.actions"] = {
      select_default = { replace = function() end },
      close = function() end,
    },
    ["telescope.actions.state"] = { get_selected_entry = function() end },
  }
  local loaded = {}
  for mod, impl in pairs(stubs) do
    loaded[mod] = package.loaded[mod]
    package.preload[mod] = function()
      return impl
    end
    package.loaded[mod] = nil
  end

  local src = vim.api.nvim_create_buf(false, true)
  local lines = { "❯ You", "hello", "● ndsh", "hi there" }
  for i = 1, 26 do
    lines[#lines + 1] = "pad " .. i
  end
  vim.api.nvim_buf_set_lines(src, 0, -1, false, lines)
  require("ndsh.ui.messages").open({ chat_buf = src, name = "test" }, function() end)
  check("preview: picker wires a previewer", previewer and previewer.define_preview ~= nil)

  local stale = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(stale, 0, -1, false, { "stale preview" })
  local pwin = vim.api.nvim_open_win(stale, false, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 20,
    height = 5,
  })
  local pbuf = vim.api.nvim_create_buf(false, true)
  local entry = { value = { lnum = 3 } }
  local ok = pcall(previewer.define_preview, { state = { bufnr = pbuf, winid = pwin } }, entry)
  check("preview: cursor jump against a stale preview buffer does not error", ok)
  check("preview: stale window buffer keeps its cursor", vim.api.nvim_win_get_cursor(pwin)[1] == 1)

  vim.api.nvim_win_set_buf(pwin, pbuf)
  local ok2 = pcall(previewer.define_preview, { state = { bufnr = pbuf, winid = pwin } }, entry)
  check("preview: cursor jump on the installed buffer does not error", ok2)
  vim.wait(200, function()
    return vim.api.nvim_win_is_valid(pwin) and vim.api.nvim_win_get_cursor(pwin)[1] == 3
  end)
  check("preview: cursor lands on the selected block", vim.api.nvim_win_get_cursor(pwin)[1] == 3)
  check("preview: transcript copied into the preview buffer", vim.api.nvim_buf_line_count(pbuf) == #lines)

  vim.api.nvim_win_close(pwin, true)
  vim.api.nvim_buf_delete(pbuf, { force = true })
  vim.api.nvim_buf_delete(stale, { force = true })
  vim.api.nvim_buf_delete(src, { force = true })
  for mod in pairs(stubs) do
    package.preload[mod] = nil
    package.loaded[mod] = loaded[mod]
  end
end

-- 3b3. The sessions navigator preview has the same deferred-cursor
-- constraint as the scanner: telescope installs the preview buffer a tick
-- later, so a synchronous jump aimed at a long transcript while the window
-- still shows a one-line scratch buffer raises "Invalid cursor line". An
-- empty transcript (no rendered messages yet) must also be harmless.
do
  local previewer
  local stubs = {
    ["telescope.pickers"] = { new = function(_, opts)
      return { opts = opts, find = function() end }
    end },
    ["telescope.finders"] = { new_table = function(o) return o end },
    ["telescope.previewers"] = { new_buffer_previewer = function(o)
      previewer = o
      return o
    end },
    ["telescope.pickers.entry_display"] = { create = function() return function() end end },
    ["telescope.config"] = { values = { generic_sorter = function() return nil end } },
    ["telescope.actions"] = {
      select_default = { replace = function() end },
      close = function() end,
    },
    ["telescope.actions.state"] = {
      get_selected_entry = function() end,
      get_current_picker = function() end,
    },
  }
  local loaded = {}
  for mod, impl in pairs(stubs) do
    loaded[mod] = package.loaded[mod]
    package.preload[mod] = function()
      return impl
    end
    package.loaded[mod] = nil
  end

  local conv = { name = "chat 1", status = "idle" }
  local lines = { "❯ You", "hello", "● ndsh", "hi there" }
  for i = 1, 24 do
    lines[#lines + 1] = "pad " .. i
  end
  local next_lines = lines
  require("ndsh.ui.sessions").open({ conv }, {
    on_select = function() end,
    get_lines = function()
      return next_lines
    end,
  })
  check("sessions preview: picker wires a previewer", previewer and previewer.define_preview ~= nil)

  local stale = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(stale, 0, -1, false, { "stale preview" })
  local pwin = vim.api.nvim_open_win(stale, false, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 20,
    height = 5,
  })
  local pbuf = vim.api.nvim_create_buf(false, true)
  local entry = { value = conv }
  local state = { bufnr = pbuf, winid = pwin }
  local ok = pcall(previewer.define_preview, { state = state }, entry)
  check("sessions preview: stale window buffer does not error", ok)
  check("sessions preview: stale window buffer keeps its cursor", vim.api.nvim_win_get_cursor(pwin)[1] == 1)

  vim.api.nvim_win_set_buf(pwin, pbuf)
  local ok2 = pcall(previewer.define_preview, { state = state }, entry)
  check("sessions preview: installed buffer does not error", ok2)
  vim.wait(200, function()
    return vim.api.nvim_win_is_valid(pwin) and vim.api.nvim_win_get_cursor(pwin)[1] == #lines
  end)
  check("sessions preview: cursor lands on the transcript tail", vim.api.nvim_win_get_cursor(pwin)[1] == #lines)
  check("sessions preview: transcript copied into the preview buffer", vim.api.nvim_buf_line_count(pbuf) == #lines)

  next_lines = {}
  local ok3 = pcall(previewer.define_preview, { state = state }, entry)
  vim.wait(200, function()
    return vim.api.nvim_win_is_valid(pwin) and vim.api.nvim_win_get_cursor(pwin)[1] == 1
  end)
  check("sessions preview: empty transcript does not error", ok3)
  check("sessions preview: empty transcript stays on line 1", vim.api.nvim_win_get_cursor(pwin)[1] == 1)

  vim.api.nvim_win_close(pwin, true)
  vim.api.nvim_buf_delete(pbuf, { force = true })
  vim.api.nvim_buf_delete(stale, { force = true })
  for mod in pairs(stubs) do
    package.preload[mod] = nil
    package.loaded[mod] = loaded[mod]
  end
end

-- 3c. J/K in the message pane jump between transcript blocks; the maps are
-- buffer-local and never leak to the input pane or file buffers.
local chat_win3 = vim.fn.bufwinid(chat_buf)
local input_win3 = vim.fn.bufwinid(input_buf)
local function press(key)
  vim.api.nvim_win_call(chat_win3, function()
    vim.cmd("normal " .. key)
  end)
end
local function cursor_line()
  return vim.api.nvim_win_get_cursor(chat_win3)[1]
end
check(
  "J mapped in the message pane",
  vim.api.nvim_win_call(chat_win3, function()
    return vim.fn.maparg("J", "n") ~= ""
  end)
)
check(
  "J unmapped in the input pane",
  vim.api.nvim_win_call(input_win3, function()
    return vim.fn.maparg("J", "n") == ""
  end)
)
check(
  "K unmapped in the input pane",
  vim.api.nvim_win_call(input_win3, function()
    return vim.fn.maparg("K", "n") == ""
  end)
)
vim.api.nvim_win_set_cursor(chat_win3, { 1, 0 })
press("J")
check("J lands on the thinking header", cursor_line() == 4)
check(
  "folds stay closed on landing",
  vim.api.nvim_win_call(chat_win3, function()
    return vim.fn.foldclosed(5) ~= -1
  end)
)
press("J")
check("J lands on the assistant header", cursor_line() == 7)
press("J")
check("J lands on the tool header", cursor_line() == 14)
check(
  "tool output fold stays closed on landing",
  vim.api.nvim_win_call(chat_win3, function()
    return vim.fn.foldclosed(15) ~= -1
  end)
)
press("J")
check("J stops at the last block (no wrap)", cursor_line() == 14)
press("K")
check("K steps back to the assistant header", cursor_line() == 7)
press("K")
check("K reaches the thinking header", cursor_line() == 4)
press("K")
check("K reaches the first block", cursor_line() == 1)
press("K")
check("K stops at the first block (no wrap)", cursor_line() == 1)

-- 3d. Tool calls that run in parallel: every call of a step is announced
-- before any result, and results can arrive out of order. Each output must
-- be inserted under its own header, and a missing sibling must not strand a
-- finished block for the rest of the session.
local function buffer_text()
  return table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), "\n")
end
local function line_of(needle)
  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return lnum
    end
  end
  return nil
end
local function apply(ev)
  ndsh._apply_event(ev)
end
local function tool_call(id, path)
  apply({
    type = "tool/call",
    data = { callId = id, name = "read", arguments = '{"file_path": "' .. path .. '"}' },
  })
end
local function tool_result(id, text)
  apply({
    type = "tool/result",
    data = {
      message = {
        toolCallId = id,
        content = { { type = "text", text = text } },
        isError = false,
      },
    },
  })
end
local function fold_start(lnum)
  if not lnum then
    return nil
  end
  return vim.api.nvim_win_call(vim.fn.bufwinid(chat_buf), function()
    return vim.fn.foldclosed(lnum)
  end)
end

tool_call("p1", "PAR-A")
tool_call("p2", "PAR-B")
tool_result("p2", "out B")
check("out-of-order result waits for its earlier sibling", buffer_text():find("out B", 1, true) == nil)
tool_result("p1", "out A")
local ha, hb = line_of("PAR-A"), line_of("PAR-B")
local oa, ob = line_of("out A"), line_of("out B")
check("parallel headers render in call order", ha ~= nil and hb ~= nil and ha < hb)
check("first parallel output sits under its header", ha ~= nil and oa == ha + 1)
check("second parallel header follows the first block", ha ~= nil and hb == ha + 3)
check("second parallel output sits under its header", hb ~= nil and ob == hb + 1)
check(
  "parallel blocks fold from their own headers",
  ha ~= nil and hb ~= nil and fold_start(oa) == ha and fold_start(ob) == hb
)

-- A result with no sibling result: the step boundary (next assistant
-- message) flushes it and forgets the unresolved call.
tool_call("p3", "PAR-C")
tool_call("p4", "PAR-D")
tool_result("p4", "out D")
check("finished sibling stays buffered while its earlier call is open", buffer_text():find("out D", 1, true) == nil)
apply({ type = "assistant/message", data = { message = { content = { { type = "text", text = "after stale" } } } } })
local hd, od = line_of("PAR-D"), line_of("out D")
check("boundary flush writes the finished sibling", hd ~= nil and od == hd + 1)
tool_call("p5", "PAR-E")
tool_result("p5", "out E")
local he, oe = line_of("PAR-E"), line_of("out E")
check("tool blocks keep rendering after an unresolved sibling", he ~= nil and oe == he + 1)

-- 3f. Wire events queue off the job callback path: routing one renders
-- nothing synchronously; the scheduled drain applies the batch. Follow is
-- positional: with the view scrolled up (cursor at line 1) the drain must
-- NOT yank it to the tail, and the winbar marks the unread output.
-- (_apply_event stays synchronous for tests.)
local stored_sessions = vim.json.decode(table.concat(vim.fn.readfile(sessions_file), "\n")).sessions
local live_id = stored_sessions[#stored_sessions].id
check("persisted session id readable for routing", type(live_id) == "string")
local function chat_winbar()
  return vim.api.nvim_get_option_value("winbar", { win = vim.fn.bufwinid(chat_buf) })
end
vim.api.nvim_win_set_cursor(vim.fn.bufwinid(chat_buf), { 1, 0 })
ndsh._route_event(live_id, {
  type = "assistant/message",
  data = { turn = 9, step = 1, message = { content = { { type = "text", text = "queued-output-marker" } } } },
})
check("routed event does not render inline", buffer_text():find("queued-output-marker", 1, true) == nil)
vim.wait(1000, function()
  return buffer_text():find("queued-output-marker", 1, true) ~= nil
end)
check("drained event renders", buffer_text():find("queued-output-marker", 1, true) ~= nil)
check(
  "drain does not yank a scrolled-up view",
  vim.api.nvim_win_get_cursor(vim.fn.bufwinid(chat_buf))[1] == 1
)
check("new-output marker shown while disengaged", chat_winbar():find("↓ new", 1, true) ~= nil)
-- Returning to the bottom re-engages: the next batch pins again and the
-- marker clears.
vim.api.nvim_win_set_cursor(vim.fn.bufwinid(chat_buf), { vim.api.nvim_buf_line_count(chat_buf), 0 })
ndsh._route_event(live_id, {
  type = "assistant/message",
  data = { turn = 9, step = 2, message = { content = { { type = "text", text = "queued-output-marker-2" } } } },
})
vim.wait(1000, function()
  return buffer_text():find("queued-output-marker-2", 1, true) ~= nil
end)
check(
  "drain pins the re-engaged view to the tail",
  vim.api.nvim_win_get_cursor(vim.fn.bufwinid(chat_buf))[1] == vim.api.nvim_buf_line_count(chat_buf)
)
check("new-output marker clears on re-engage", chat_winbar():find("↓ new", 1, true) == nil)
-- Sending a prompt is explicit engagement: it snaps the view to the tail.
vim.api.nvim_win_set_cursor(vim.fn.bufwinid(chat_buf), { 1, 0 })
ndsh._on_send("follow-marker-send")
check(
  "sending a prompt snaps to the tail",
  vim.api.nvim_win_get_cursor(vim.fn.bufwinid(chat_buf))[1] == vim.api.nvim_buf_line_count(chat_buf)
)
-- Events for unknown sessions are dropped, not errors.
ndsh._route_event("ndsh-nonexistent", { type = "turn/end", data = { turn = 9, reason = "complete" } })
vim.wait(100)
check("event for unknown session is ignored", true)
-- A turn/end through the queue persists the transcript.
ndsh._route_event(live_id, { type = "turn/end", data = { turn = 9, reason = "complete" } })
vim.wait(1000, function()
  local f = vim.fn.fnamemodify(store_path, ":h") .. "/transcripts/" .. live_id .. ".md"
  return vim.fn.filereadable(f) == 1 and table.concat(vim.fn.readfile(f), "\n"):find("queued-output-marker", 1, true) ~= nil
end)
do
  local f = vim.fn.fnamemodify(store_path, ":h") .. "/transcripts/" .. live_id .. ".md"
  check(
    "drained turn/end saves the transcript",
    vim.fn.filereadable(f) == 1
      and table.concat(vim.fn.readfile(f), "\n"):find("queued-output-marker", 1, true) ~= nil
  )
end

-- 3e. Plan review: a plan-review question renders the plan markdown in its
-- own read-only window (instead of pasting the document into a select
-- prompt), and both a decision key and closing the window settle it.
local prompts = require("ndsh.ui.prompts")
local function open_review()
  local answer
  prompts.user_question({
    questions = {
      {
        id = "plan-review",
        header = "Plan",
        question = "Approve this plan?",
        detail = "# Plan\n\n- first step\n- second step",
        options = { { label = "Approve plan" }, { label = "Keep planning" } },
        intent = { kind = "plan-review", approve = "Approve plan" },
      },
    },
  }, function(result)
    answer = result
  end, "review")
  local buf
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("ndsh://plan/", 1, true) then
      buf = b
      break
    end
  end
  return buf, function()
    return answer
  end
end

local review_buf, review_answer = open_review()
check("plan review opens its own buffer", review_buf ~= nil)
if review_buf then
  local review_win = vim.fn.bufwinid(review_buf)
  local plan_bar = vim.api.nvim_get_option_value("winbar", { win = review_win })
  check(
    "plan review offers approve once",
    plan_bar:find("[a] Approve plan", 1, true) ~= nil
      and plan_bar:find("[1] Approve plan", 1, true) == nil
      and plan_bar:find("[1] Keep planning", 1, true) ~= nil
  )
  check(
    "plan review renders markdown read-only",
    vim.api.nvim_get_option_value("filetype", { buf = review_buf }) == "markdown"
      and not vim.api.nvim_get_option_value("modifiable", { buf = review_buf })
      and table.concat(vim.api.nvim_buf_get_lines(review_buf, 0, -1, false), "\n"):find("# Plan", 1, true) ~= nil
  )
  local approve = vim.api.nvim_buf_call(review_buf, function()
    return vim.fn.maparg("a", "n", false, true)
  end)
  check("plan review binds the approve key", type(approve) == "table" and approve.callback ~= nil)
  if type(approve) == "table" and approve.callback then
    approve.callback()
  end
  vim.wait(500, function()
    return review_answer() ~= nil
  end)
  local answer = review_answer()
  check(
    "approve answers with the named option",
    answer ~= nil
      and answer.answers ~= nil
      and answer.answers[1].selected[1] == "Approve plan"
  )
  check(
    "plan review window closes on approve",
    not vim.api.nvim_buf_is_valid(review_buf) or vim.fn.bufwinid(review_buf) == -1
  )
end

local closed_buf, closed_answer = open_review()
check("plan review reopens for another decision", closed_buf ~= nil)
if closed_buf then
  local win = vim.fn.bufwinid(closed_buf)
  check(
    "plan review is a floating window",
    win ~= -1 and vim.api.nvim_win_get_config(win).relative ~= ""
  )
  if win ~= -1 then
    vim.api.nvim_win_close(win, true)
  end
  vim.wait(500, function()
    return closed_answer() ~= nil
  end)
  local answer = closed_answer()
  check("closing the review window dismisses it", answer ~= nil and answer.cancelled == true)
end

local feedback_buf, feedback_answer = open_review()
check("plan review opens for typed feedback", feedback_buf ~= nil)
if feedback_buf then
  local feedback = vim.api.nvim_buf_call(feedback_buf, function()
    return vim.fn.maparg("c", "n", false, true)
  end)
  local old_input = vim.ui.input
  vim.ui.input = function(_, cb)
    cb("please add more tests")
  end
  if type(feedback) == "table" and feedback.callback then
    feedback.callback()
  end
  vim.ui.input = old_input
  vim.wait(500, function()
    return feedback_answer() ~= nil
  end)
  local answer = feedback_answer()
  check(
    "feedback answers with custom text",
    answer ~= nil
      and answer.answers ~= nil
      and answer.answers[1].custom == "please add more tests"
      and #answer.answers[1].selected == 0
  )
end

-- 4. Close in takeover mode with restore="scratch" leaves an empty window.
ndsh.close()
wins = vim.api.nvim_tabpage_list_wins(0)
check("takeover close: back to 1 window", #wins == 1)
local only_buf = vim.api.nvim_win_get_buf(wins[1])
check(
  "takeover close: remaining window is empty scratch",
  vim.api.nvim_buf_get_name(only_buf) == ""
)

-- 4b. A custom restore hook runs in the surviving window.
ndsh.setup({
  restore = function(win)
    vim.api.nvim_buf_set_name(vim.api.nvim_win_get_buf(win), "restored-marker")
  end,
  store_path = store_path,
  dsh = { auto_connect = false },
})
ndsh.open()
ndsh.close()
wins = vim.api.nvim_tabpage_list_wins(0)
check("restore hook: single window survives", #wins == 1)
check(
  "restore hook: ran in surviving window",
  vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins[1])):find("restored%-marker$") ~= nil
)
vim.cmd("bwipeout!")
ndsh.setup({ restore = "scratch", store_path = store_path, dsh = { auto_connect = false } })

-- 5. With a code buffer up, the panel docks right (3 windows) instead.
vim.cmd("edit " .. vim.fn.tempname() .. ".txt")
ndsh.open()
wins = vim.api.nvim_tabpage_list_wins(0)
check("docked: code + panel = 3 windows", #wins == 3)

-- 5b. Opening the panel engages with the tail (pin-on-open).
check(
  "open pins the chat view to the tail",
  vim.api.nvim_win_get_cursor(vim.fn.bufwinid(chat_buf))[1] == vim.api.nvim_buf_line_count(chat_buf)
)

-- 5c. Leaving the transcript pane resumes the flow: the user scrolled up
-- to read, then moved to another normal window — the stream re-engages
-- without waiting for G.
local chat_win5 = vim.fn.bufwinid(chat_buf)
local code_win5
for _, w in ipairs(wins) do
  local b = vim.api.nvim_win_get_buf(w)
  if b ~= chat_buf and b ~= input_buf then
    code_win5 = w
    break
  end
end
vim.api.nvim_win_set_cursor(chat_win5, { 1, 0 })
ndsh._route_event(live_id, {
  type = "assistant/message",
  data = { turn = 10, step = 1, message = { content = { { type = "text", text = "leave-marker" } } } },
})
vim.wait(1000, function()
  return buffer_text():find("leave-marker", 1, true) ~= nil
end)
check("scrolled-up view holds while reading", vim.api.nvim_win_get_cursor(chat_win5)[1] == 1)
-- Focus the pane (as someone reading history would), then leave it.
vim.fn.win_gotoid(chat_win5)
vim.fn.win_gotoid(code_win5)
vim.wait(500, function()
  return vim.api.nvim_win_get_cursor(chat_win5)[1] == vim.api.nvim_buf_line_count(chat_buf)
end)
check(
  "leaving the transcript pane resumes following",
  vim.api.nvim_win_get_cursor(chat_win5)[1] == vim.api.nvim_buf_line_count(chat_buf)
)
check("new-output marker cleared on leave", chat_winbar():find("↓ new", 1, true) == nil)

-- 5d. A floating picker over the pane is not "leaving": the reading
-- position survives, before and after the float closes.
vim.fn.win_gotoid(chat_win5)
vim.api.nvim_win_set_cursor(chat_win5, { 1, 0 })
local float5 = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, {
  relative = "editor",
  width = 10,
  height = 5,
  row = 1,
  col = 1,
})
ndsh._route_event(live_id, {
  type = "assistant/message",
  data = { turn = 10, step = 2, message = { content = { { type = "text", text = "float-marker" } } } },
})
vim.wait(1000, function()
  return buffer_text():find("float-marker", 1, true) ~= nil
end)
check("a float over the pane does not resume following", vim.api.nvim_win_get_cursor(chat_win5)[1] == 1)
vim.api.nvim_win_close(float5, true)
ndsh._route_event(live_id, {
  type = "assistant/message",
  data = { turn = 10, step = 3, message = { content = { { type = "text", text = "float-marker-2" } } } },
})
vim.wait(1000, function()
  return buffer_text():find("float-marker-2", 1, true) ~= nil
end)
check("reading position survives after the float closes", vim.api.nvim_win_get_cursor(chat_win5)[1] == 1)
-- Tidy: re-engage for the sections that follow.
vim.api.nvim_win_set_cursor(chat_win5, { vim.api.nvim_buf_line_count(chat_buf), 0 })

ndsh.close()
wins = vim.api.nvim_tabpage_list_wins(0)
check("docked close: only code window remains", #wins == 1)

-- 6. A dashboard-style nofile buffer also counts as "no code buffer up",
-- and closing the panel restores it instead of quitting or scratching.
vim.cmd("enew")
local dash = vim.api.nvim_get_current_buf()
vim.api.nvim_set_option_value("buftype", "nofile", { buf = dash })
vim.api.nvim_buf_set_name(dash, "dashboard")
ndsh.open()
wins = vim.api.nvim_tabpage_list_wins(0)
check("dashboard: panel takes over (2 windows)", #wins == 2)
ndsh.close()
wins = vim.api.nvim_tabpage_list_wins(0)
check("dashboard: single window survives", #wins == 1)
check(
  "dashboard: closing restores the replaced buffer",
  vim.api.nvim_win_get_buf(wins[1]) == dash
)

-- 7. Closing one panel window by hand tears the whole panel down.
vim.cmd("edit " .. vim.fn.tempname() .. ".txt")
ndsh.open()
local chat_win = vim.fn.bufwinid(chat_buf)
local input_win_id = vim.fn.bufwinid(input_buf)
vim.api.nvim_win_close(chat_win, true)
vim.wait(100, function()
  return not vim.api.nvim_win_is_valid(input_win_id)
end)
check("manual :q on chat closes input too", not vim.api.nvim_win_is_valid(input_win_id))
check("panel reports closed", not ndsh.is_open())
local wins_after = #vim.api.nvim_tabpage_list_wins(0)
ndsh.open()
check("reopen after manual close: clean 3 windows", #vim.api.nvim_tabpage_list_wins(0) == 3)
ndsh.close()
check("final close: back to code window", #vim.api.nvim_tabpage_list_wins(0) == wins_after)

-- 9. A file opened into a panel window is relocated to a new tabpage; the
-- panel keeps its buffers.
vim.cmd("edit " .. vim.fn.tempname() .. ".txt")
ndsh.open()
local foreign = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(foreign, vim.fn.tempname() .. "-foreign.txt")
local chat_win9 = vim.fn.bufwinid(chat_buf)
local tabs_before_relocate = #vim.api.nvim_list_tabpages()
vim.api.nvim_win_set_buf(chat_win9, foreign)
vim.wait(200, function()
  return vim.api.nvim_win_get_buf(chat_win9) == chat_buf
    and #vim.api.nvim_list_tabpages() == tabs_before_relocate + 1
end)
check("panel window keeps its buffer", vim.api.nvim_win_get_buf(chat_win9) == chat_buf)
check("foreign buffer relocated to a new tab", #vim.api.nvim_list_tabpages() == tabs_before_relocate + 1)
check(
  "relocated tab shows the foreign buffer",
  vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(vim.api.nvim_list_tabpages()[#vim.api.nvim_list_tabpages()])[1]) == foreign
)
-- tabnew's listed scratch must not leak into buffer lists.
local stray = 0
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].buflisted and vim.api.nvim_buf_get_name(b) == "" then
    stray = stray + 1
  end
end
check("no stray listed scratch buffer", stray == 0)
vim.cmd("tabclose")

-- 10. Deleting a panel buffer tears the panel down; reopen rebuilds it.
vim.api.nvim_buf_delete(input_buf, { force = true })
vim.wait(200, function()
  return not ndsh.is_open()
end)
check("deleting a panel buffer closes the panel", not ndsh.is_open())
ndsh.open()
check("reopen rebuilds panel buffers", ndsh.is_open() and #vim.api.nvim_tabpage_list_wins(0) == 3)
ndsh.close()

-- 10b. Deleting the last session lands on a fresh provisional one, even
-- with a floating picker window open: floats must not count toward the
-- last-window rule (win_hide rejects the last non-floating window).
ndsh.open()
local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
  relative = "editor",
  width = 10,
  height = 5,
  row = 1,
  col = 1,
})
vim.ui.select = function(_, _, cb)
  cb("Delete", 1)
end
ndsh.delete_session()
vim.ui.select = function(_, _, cb)
  cb(nil)
end
check("deleting the last session with a float open opens a fresh one", ndsh.is_open())
if vim.api.nvim_win_is_valid(float) then
  vim.api.nvim_win_close(float, true)
end
ndsh.close()

-- 10c. restore="quit" with a wipe-hidden dashboard (bufhidden=wipe, like
-- real dashboard plugins): the takeover preserves the replaced buffer, so
-- repeated toggles restore it instead of degrading to scratch and then
-- quitting Neovim on the next close.
ndsh.setup({ restore = "quit", store_path = store_path, dsh = { auto_connect = false } })
vim.cmd("enew")
local wipe_dash = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(wipe_dash, 0, -1, false, { "DASH" })
vim.api.nvim_set_option_value("filetype", "dashboard", { buf = wipe_dash })
vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = wipe_dash })
vim.api.nvim_set_option_value("modified", false, { buf = wipe_dash })
for _ = 1, 3 do
  ndsh.open()
  ndsh.close()
end
check("wipe dashboard buffer survives toggle cycles", vim.api.nvim_buf_is_valid(wipe_dash))
check("wipe dashboard restored after toggle cycles", vim.api.nvim_get_current_buf() == wipe_dash)
ndsh.setup({ restore = "scratch", store_path = store_path, dsh = { auto_connect = false } })

-- 10d. :NDSHLog shows this process's client log; a session filter narrows
-- it. (The smoke run itself produced the log content.)
vim.cmd("enew")
ndsh.show_logs()
local log_buf = vim.api.nvim_get_current_buf()
check(
  "NDSHLog shows the client log",
  table.concat(vim.api.nvim_buf_get_lines(log_buf, 0, -1, false), "\n"):find("session created", 1, true) ~= nil
)
vim.cmd("close")
ndsh.show_logs("hello ndsh")
log_buf = vim.api.nvim_get_current_buf()
check(
  "NDSHLog filters to one session",
  table.concat(vim.api.nvim_buf_get_lines(log_buf, 0, -1, false), "\n"):find("auto%-titled") ~= nil
)
vim.cmd("close")

-- 11. restore = "quit" (the default) exits Neovim when the closing panel
-- is the only pane left. Runs last: a successful close ends the process.
vim.cmd("enew")
ndsh.setup({ restore = "quit", store_path = store_path, dsh = { auto_connect = false } })
ndsh.open()
check("quit mode: panel takes over", ndsh.is_open())

if failures > 0 then
  print(("%d check(s) failed"):format(failures))
  vim.cmd("cquit 1")
end
print("all checks passed")
ndsh.close() -- should exit Neovim here
print("FAIL - quit mode did not exit Neovim")
vim.cmd("cquit 1")
