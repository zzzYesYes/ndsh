--- Headless integration test: drives the full stack (job → protocol →
--- session → projection → buffers) against tests/fixtures/fake_dsh.py.
--- Run from the repo root:
---   nvim --headless -u NONE --cmd "set rtp+=." -l tests/integration.lua
if vim.fn.executable("python3") ~= 1 then
  print("SKIP - python3 not available")
  vim.cmd("quitall!")
end

local failures = 0
local function check(name, cond)
  if cond then
    print("ok   - " .. name)
  else
    failures = failures + 1
    print("FAIL - " .. name)
  end
end

-- Auto-answer approvals with the first choice ("Allow once"), capturing
-- the approval prompt for the card assertion below.
local approval_prompt
vim.ui.select = function(items, opts, on_choice)
  if opts and type(opts.prompt) == "string" and opts.prompt:find("allow", 1, true) then
    approval_prompt = opts.prompt
  end
  on_choice(items[1], 1)
end

local function find_chat_buf()
  -- With several conversations, only the visible one has a window.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_get_option_value("filetype", { buf = buf }) == "ndsh"
      and vim.fn.bufwinid(buf) ~= -1
    then
      return buf
    end
  end
  return nil
end

local function winbar_text(win)
  return vim.api.nvim_get_option_value("winbar", { win = win })
end

---The winbar carries the status word first (no plugin-name prefix).
local function has_status(win, status)
  return winbar_text(win):find("^ " .. status) ~= nil
end

local ndsh = require("ndsh")

-- Seed a persisted session from a previous "process".
local store_dir = vim.fn.tempname()
vim.fn.mkdir(store_dir, "p")
-- Directory the fixture reports for an agent-initiated session move.
local moved_dir = store_dir .. "/moved-cwd"
vim.fn.mkdir(moved_dir, "p")
vim.env.FAKE_DSH_MOVED_CWD = moved_dir
-- Sandbox the dsh profile too: ndsh.setup repairs the managed route block
-- in $DSH_HOME, and a test must never touch the real ~/.dsh.
vim.env.DSH_HOME = store_dir .. "/dsh"
vim.fn.writefile(
  { vim.json.encode({
    sessions = { { id = "persisted-1", name = "old chat", created = 1000, last_active = 1000, plan_active = true } },
  }) },
  store_dir .. "/sessions.json"
)

ndsh.setup({
  restore = "scratch",
  store_path = store_dir .. "/credentials.json",
  dsh = {
    auto_connect = true,
    cmd = { "python3", vim.fn.getcwd() .. "/tests/fixtures/fake_dsh.py" },
    provider = "fake",
    model = "fake-v1",
    -- Sandbox escalations are auto-approved; ordinary approvals still prompt.
    auto_approve = "sandbox",
    -- File-backed wire-session store: the restarted runtime process resumes
    -- sessions the previous one created, like real dsh's on-disk store.
    env = { FAKE_DSH_STORE = store_dir .. "/wire_sessions" },
  },
})

ndsh.open()
local chat_buf = find_chat_buf()
check("panel opened with chat buffer", chat_buf ~= nil)

local input_win
local input1_buf
for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  if vim.api.nvim_win_get_buf(win) ~= chat_buf then
    input_win = win
    input1_buf = vim.api.nvim_win_get_buf(win)
  end
end

local ready = vim.wait(10000, function()
  return has_status(input_win, "idle")
end, 50)
check("handshake completes (winbar idle)", ready)

local function chat_text()
  return table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), "\n")
end

---1-based fold start/end for the closed fold containing lnum, or nil.
local function fold_bounds(lnum)
  local win = vim.fn.bufwinid(chat_buf)
  if win == -1 then
    return nil
  end
  local start = vim.api.nvim_win_call(win, function()
    return vim.fn.foldclosed(lnum)
  end)
  if start == -1 then
    return nil
  end
  local last = vim.api.nvim_win_call(win, function()
    return vim.fn.foldclosedend(lnum)
  end)
  return start, last
end

---1-based transcript line text.
local function line_at(lnum)
  return vim.api.nvim_buf_get_lines(chat_buf, lnum - 1, lnum, false)[1] or ""
end

-- 1. Ordinary prompt: scripted events render end to end.
ndsh._on_send("integration hello")
local rendered = vim.wait(10000, function()
  return chat_text():find("FAKE%-OUTRO: integration hello") ~= nil
end, 100)
check("assistant reply rendered from live wire", rendered)
check("user message rendered", chat_text():find("❯ You", 1, true) ~= nil)
check("tool call rendered", chat_text():find("✓ bash · %{\"command\":\"echo hi\"%}") ~= nil)
check("tool output rendered", chat_text():find("  │ fake output line 1", 1, true) ~= nil)

-- Reasoning renders dimmed and folded closed by default.
check("reasoning header rendered", chat_text():find("∴ thinking", 1, true) ~= nil)
check("reasoning content present", chat_text():find("thinking about the right tool", 1, true) ~= nil)
local reasoning_folded = vim.api.nvim_win_call(vim.fn.bufwinid(chat_buf), function()
  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)) do
    if line:find("thinking about the right tool", 1, true) then
      return vim.fn.foldclosed(lnum) ~= -1
    end
  end
  return false
end)
check("reasoning content folded closed", reasoning_folded)

-- The fold covers the header (so a closed block reads as just the header),
-- and a blank line after the fold separates it from the next block even
-- while closed -- same spacing as user/assistant messages.
local reason_lnum
for lnum, line in ipairs(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)) do
  if line:find("thinking about the right tool", 1, true) then
    reason_lnum = lnum
  end
end
local reason_start, reason_end = fold_bounds(reason_lnum)
check(
  "reasoning fold starts at its header",
  reason_start ~= nil and line_at(reason_start) == "∴ thinking"
)
check("blank separates the reasoning block", reason_end ~= nil and line_at(reason_end + 1) == "")

local tool_out_lnum
for lnum, line in ipairs(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)) do
  if line:find("  │ fake output line 1", 1, true) then
    tool_out_lnum = lnum
    break
  end
end
local tool_start, tool_end = fold_bounds(tool_out_lnum)
check(
  "tool fold starts at its header",
  tool_start ~= nil and line_at(tool_start):find("✓ bash", 1, true) == 1
)
check("blank separates the tool block", tool_end ~= nil and line_at(tool_end + 1) == "")

-- Chrome: the message pane carries the session name on the left and the
-- session cwd + git branch right-aligned; the input pane carries status and
-- model on the left and effort/context on the right.
check(
  "message pane winbar shows the auto-titled session name",
  winbar_text(vim.fn.bufwinid(chat_buf)):find("^ integration") ~= nil
)
local input_winbar = winbar_text(input_win)
check("input winbar shows the model", input_winbar:find("fake%-v1") ~= nil)
check("input winbar has no ndsh prefix", input_winbar:find("ndsh", 1, true) == nil)
local chat_winbar = winbar_text(vim.fn.bufwinid(chat_buf))
check(
  "transcript winbar shows the session cwd",
  chat_winbar:find(vim.fn.fnamemodify(vim.uv.cwd(), ":t"), 1, true) ~= nil
)
check(
  "input winbar shows context usage right-aligned",
  input_winbar:find("%= .*12k/128k · 10%%%%") ~= nil
)
check(
  "input winbar puts effort after the model",
  input_winbar:find("fake-v1 · auto", 1, true) ~= nil
)
check(
  "input winbar shows sandbox and approval policy",
  input_winbar:find("ww·ask+", 1, true) ~= nil
)

-- The branch is only shown when the fixture cwd is a repository with a
-- current branch and the width budget leaves room for it; CI checkouts can
-- be detached or on a very long branch name. When the bar rendered a branch
-- segment, it must match the checkout.
local expected_branch = (vim.fn.systemlist({ "git", "branch", "--show-current" })[1] or "")
if expected_branch ~= "" then
  local head = vim.fn.strcharpart(expected_branch, 0, 3):gsub("%%", "%%%%")
  local branch_bar
  vim.wait(3000, function()
    branch_bar = winbar_text(vim.fn.bufwinid(chat_buf))
    return branch_bar:find("NDSHBranch", 1, true) ~= nil
  end, 50)
  if branch_bar and branch_bar:find("NDSHBranch", 1, true) ~= nil then
    check(
      "transcript winbar shows the git branch",
      branch_bar:find(head, 1, true) ~= nil
    )
  end
end

-- /usage renders the session token summary accumulated from usage events.
ndsh.usage()
check(
  "usage notice shows session tokens",
  chat_text():find("session tokens — 12k in · 42 out", 1, true) ~= nil
)

local back_idle = vim.wait(5000, function()
  return has_status(input_win, "idle")
end, 50)
check("status returns to idle", back_idle)

-- 1b. Esc / cancel interrupts a running turn (session/cancel): the wire
-- settles it as an aborted turn, rendered as a dim notice, status idle.
ndsh._apply_event({ type = "turn/start", data = { turn = 9 } })
ndsh.cancel()
local cancelled = vim.wait(5000, function()
  return chat_text():find("turn cancelled", 1, true) ~= nil
end, 100)
check("cancel renders the cancelled notice", cancelled)
check(
  "status back to idle after cancel",
  vim.wait(5000, function()
    return has_status(input_win, "idle")
  end, 50)
)

-- 2. Approval flow: server request answered, outcome echoed in the result.
ndsh._on_send("please approve this")
local approved = vim.wait(10000, function()
  return chat_text():find("approval outcome: allowed%-once") ~= nil
end, 100)
check("approval request answered and rendered", approved)
check(
  "approval card shows the tool arguments",
  approval_prompt ~= nil and approval_prompt:find("needs%-approval") ~= nil
)
-- The turn settles (turn/end, status idle) just after the outcome event;
-- synchronize before the restart so it cannot kill the runtime mid-turn.
local settled = vim.wait(5000, function()
  return has_status(input_win, "idle")
end, 50)
check("approval turn settles to idle", settled)

-- 2b. A sandbox-escalation approval is auto-approved: no prompt, allowed-once.
approval_prompt = nil
ndsh._on_send("approve sandbox escalation")
local auto_approved = vim.wait(10000, function()
  return chat_text():find("sandbox approval outcome: allowed%-once") ~= nil
end, 100)
check("sandbox escalation auto-approved", auto_approved)
check("auto-approved escalation never prompts", approval_prompt == nil)
check(
  "auto-approved turn settles to idle",
  vim.wait(5000, function()
    return has_status(input_win, "idle")
  end, 50)
)

-- 2c. Live permission switch (wire-plus v0.5.4): the preset changes the
-- sandbox/approval indicator without a restart.
ndsh.select_permission("danger-full-access")
local switched = vim.wait(5000, function()
  local bar = vim.api.nvim_get_option_value("winbar", { win = input_win })
  return bar:find("full·never", 1, true) ~= nil
end, 50)
check("live permission switch updates the winbar", switched)

-- 2d. /approval slash commands: ask (auto off), ask+ (auto sandbox), auto.
ndsh._on_send("/approval ask")
local ask = vim.wait(5000, function()
  local bar = vim.api.nvim_get_option_value("winbar", { win = input_win })
  return bar:find("full·ask", 1, true) ~= nil
end, 50)
check("/approval ask updates the winbar", ask)

ndsh._on_send("/approval ask+")
local ask_plus = vim.wait(5000, function()
  local bar = vim.api.nvim_get_option_value("winbar", { win = input_win })
  return bar:find("full·ask+", 1, true) ~= nil
end, 50)
check("/approval ask+ enables sandbox auto-approval", ask_plus)

ndsh._on_send("/approval auto")
local auto = vim.wait(5000, function()
  local bar = vim.api.nvim_get_option_value("winbar", { win = input_win })
  return bar:find("full·auto", 1, true) ~= nil
end, 50)
check("/approval auto allows every approval", auto)

-- 2e. /permission slash command: the preset switch changes the sandbox
-- (the ndsh auto mode is independent and stays "auto").
ndsh._on_send("/permission workspace-write")
local preset_switched = vim.wait(5000, function()
  local bar = vim.api.nvim_get_option_value("winbar", { win = input_win })
  return bar:find("ww·auto", 1, true) ~= nil
end, 50)
check("/permission switches the preset", preset_switched)

-- 2f. Transcript grep: the pane is mirrored to a temp file for the live
-- ripgrep picker (telescope), so typing filters with ripgrep and selecting
-- jumps back to the transcript line.
local grep_opts
package.loaded["telescope.builtin"] = {
  live_grep = function(opts)
    grep_opts = opts
  end,
}
ndsh.grep()
package.loaded["telescope.builtin"] = nil
check("transcript grep opens the live picker", grep_opts ~= nil)
if grep_opts then
  local dir = grep_opts.search_dirs[1]
  local mirror = table.concat(vim.fn.readfile(dir .. "/transcript.txt"), "\n")
  check("transcript grep mirrors the transcript", mirror:find("FAKE-OUTRO", 1, true) ~= nil)
  pcall(vim.fn.delete, dir, "rf")
end

-- 3. Restart races a booting/finished process: the new generation must
-- reach ready and serve prompts; the old process's exit must not poison it.
ndsh.restart_session()
local re_ready = vim.wait(20000, function()
  return has_status(input_win, "idle")
end, 100)
check("restart reaches ready", re_ready)
ndsh._on_send("after restart")
local second = vim.wait(10000, function()
  return chat_text():find("FAKE%-OUTRO: after restart") ~= nil
end, 100)
check("prompt after restart renders", second)
-- The conversation was marked detached when the old runtime died, so the
-- prompt re-entered via session/resume (context kept) instead of
-- session/query silently starting a fresh wire session.
check(
  "session resumes after runtime restart (notice)",
  chat_text():find("session resumed", 1, true) ~= nil
)

-- 4. Multi-session: a new conversation swaps the panel's contents; the
-- first conversation's transcript persists untouched.
local conv2 = ndsh.new_session()
check("new session keeps a single tab", #vim.api.nvim_list_tabpages() == 1)
local chat2_buf
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_get_option_value("filetype", { buf = b }) == "ndsh" and b ~= chat_buf then
    chat2_buf = b
  end
end
check("second conversation has its own chat buffer", chat2_buf ~= nil)
check("panel now shows the second conversation", vim.fn.bufwinid(chat2_buf) ~= -1)
check("first conversation's window is hidden", vim.fn.bufwinid(chat_buf) == -1)
local function chat2_text()
  return table.concat(vim.api.nvim_buf_get_lines(chat2_buf, 0, -1, false), "\n")
end
ndsh._on_send(conv2, "second conversation here")
local second_conv = vim.wait(10000, function()
  return chat2_text():find("FAKE%-OUTRO: second conversation here") ~= nil
end, 100)
check("second conversation transcript renders", second_conv)
check(
  "transcripts are isolated",
  chat2_text():find("integration hello", 1, true) == nil
    and chat_text():find("second conversation here", 1, true) == nil
)
check(
  "winbar shows the second session name",
  winbar_text(vim.fn.bufwinid(chat2_buf)):find("^ second") ~= nil
)

-- 5. /rename is local: renames the conversation, hits no wire.
ndsh._on_send(conv2, "/rename second")
check(
  "/rename updates the winbar name",
  winbar_text(vim.fn.bufwinid(chat2_buf)):find("second", 1, true) ~= nil
)
check("/rename never hits the wire", chat2_text():find("FAKE%-OUTRO: /rename") == nil)

-- Slash commands are highlighted live in the input pane.
local input2_buf
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_get_option_value("filetype", { buf = b }) == "ndshinput"
    and vim.api.nvim_buf_get_name(b):find(conv2.id, 1, true)
  then
    input2_buf = b
  end
end
vim.api.nvim_buf_set_lines(input2_buf, 0, -1, false, { "/rename work" })
local has_match = false
for _, m in ipairs(vim.fn.getmatches(vim.fn.bufwinid(input2_buf))) do
  if m.group == "NDSHSlashCommand" then
    has_match = true
  end
end
check("input pane highlights local slash commands", has_match)

-- 6. The navigator (vim.ui fallback) switches the panel back to chat 1.
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.name == "integration hello" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.sessions()
check("navigator swaps back to chat 1", vim.fn.bufwinid(chat_buf) ~= -1)
check("chat 1 transcript survived the swap", chat_text():find("integration hello", 1, true) ~= nil)

-- 6c. Plan/build mode from the wire drives the input pane winbar (the
-- winbar option holds statusline syntax, so the mode group names match).
-- Wire commands render as dim notices, never as user messages.
local function count_yous()
  local n = 0
  for line in chat_text():gmatch("[^\n]+") do
    if line == "❯ You" then
      n = n + 1
    end
  end
  return n
end
check(
  "winbar greys out plan by default",
  winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanInactive", 1, true) ~= nil
)
local yous_before = count_yous()
ndsh._on_send("/plan")
local plan_on = vim.wait(10000, function()
  return winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanActive", 1, true) ~= nil
end, 100)
check("winbar shows plan mode after /plan", plan_on)
check("wire command renders as a dim notice", chat_text():find("─ plan on ─", 1, true) ~= nil)
check("wire command does not echo as a user message", count_yous() == yous_before)
ndsh._on_send("/plan off")
local plan_off = vim.wait(10000, function()
  return winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanInactive", 1, true) ~= nil
end, 100)
check("winbar greys out plan after /plan off", plan_off)
check("wire command off also a notice", chat_text():find("─ plan off ─", 1, true) ~= nil)
check("still no user echo", count_yous() == yous_before)

-- 6c'. toggle_plan_mode drives the same wire path.
ndsh.toggle_plan_mode()
local plan_on2 = vim.wait(10000, function()
  return winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanActive", 1, true) ~= nil
end, 100)
check("toggle_plan_mode flips to plan", plan_on2)
ndsh.toggle_plan_mode()
local plan_off2 = vim.wait(10000, function()
  return winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanInactive", 1, true) ~= nil
end, 100)
check("toggle_plan_mode greys plan back out", plan_off2)

-- 6c''. Typed bare /plan toggles as well (translated to /plan off when
-- active) — no manual "off" typing.
ndsh._on_send("/plan")
local typed_on = vim.wait(10000, function()
  return winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanActive", 1, true) ~= nil
end, 100)
check("typed /plan turns plan mode on", typed_on)
ndsh._on_send("/plan")
local typed_off = vim.wait(10000, function()
  return winbar_text(vim.fn.bufwinid(input1_buf)):find("NDSHModePlanInactive", 1, true) ~= nil
end, 100)
check("typed /plan again toggles off", typed_off)

-- 6e. The message winbar shows the SESSION's working directory, not nvim's
-- cwd; /cwd moves a session (wire set + registry + winbar).
local function visible_input_win()
  local visible_chat = find_chat_buf()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) ~= visible_chat then
      return win
    end
  end
end
local function visible_chat_win()
  return vim.fn.bufwinid(find_chat_buf())
end
local repo_root = vim.uv.cwd()
vim.cmd("cd /tmp")
ndsh._on_send("/new tmp-session")
local tmp_buf = find_chat_buf()
check(
  "new session records the cwd it was made in",
  tmp_buf ~= nil and winbar_text(visible_chat_win()):find("/tmp", 1, true) ~= nil
)
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.name == "integration hello" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.sessions()
check(
  "winbar shows the session's own cwd after swap",
  winbar_text(visible_chat_win()):find(vim.fn.fnamemodify(repo_root, ":t"), 1, true) ~= nil
)
ndsh._on_send("/cwd /tmp")
local cwd_moved = vim.wait(5000, function()
  return chat_text():find("working directory: /tmp", 1, true) ~= nil
end, 100)
check("/cwd moves the session", cwd_moved)
check(
  "winbar follows /cwd",
  winbar_text(visible_chat_win()):find("/tmp", 1, true) ~= nil
)
-- ~ expands before validation.
ndsh._on_send("/cwd ~")
local home_ok = vim.wait(5000, function()
  return chat_text():find("working directory: ~", 1, true) ~= nil
end, 100)
check("/cwd ~ expands home", home_ok)
vim.cmd("cd " .. repo_root)

-- 6f. An agent-initiated move (the working_directory tool) arrives as a
-- working-directory/change event: the winbar and registry follow the new
-- directory and it is granted as a sandbox write root (parity with /cwd).
ndsh._on_send("relocate the session")
local moved_bar = vim.wait(5000, function()
  return winbar_text(visible_chat_win()):find("moved%-cwd") ~= nil
end, 50)
check("winbar follows an agent-initiated session move", moved_bar)
local grants_file = store_dir .. "/wire_sessions.grants"
local granted = vim.wait(5000, function()
  if vim.fn.filereadable(grants_file) ~= 1 then
    return false
  end
  return table.concat(vim.fn.readfile(grants_file), "\n"):find(moved_dir, 1, true) ~= nil
end, 50)
check("moved directory granted as a sandbox write root", granted)
local registry = vim.json.decode(table.concat(vim.fn.readfile(store_dir .. "/sessions.json"), "\n"))
local recorded_cwd
for _, entry in ipairs(registry.sessions) do
  if entry.name == "integration hello" then
    recorded_cwd = entry.cwd
  end
end
check("registry records the moved cwd", recorded_cwd == moved_dir)

-- 6g. Live model switch over the wire (session/set_model): the winbar
-- follows the new route and no new runtime boots (no restart fallback).
local boots_file = store_dir .. "/wire_sessions.boots"
local boots_before = #vim.fn.readfile(boots_file)
ndsh.setup({
  restore = "scratch",
  store_path = store_dir .. "/credentials.json",
  dsh = {
    auto_connect = true,
    cmd = { "python3", vim.fn.getcwd() .. "/tests/fixtures/fake_dsh.py" },
    provider = "fake",
    model = "fake-v1",
    env = { FAKE_DSH_STORE = store_dir .. "/wire_sessions" },
    models = {
      { provider = "fake", model = "fake-v2" },
      { provider = "fake", model = "fake-v3" },
    },
  },
})
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.model == "fake-v2" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.select_model()
local switched = vim.wait(10000, function()
  return winbar_text(visible_input_win()):find("fake%-v2") ~= nil
end, 100)
check("model switches over the wire", switched)
check("no runtime restart on switch", #vim.fn.readfile(boots_file) == boots_before)

-- 6h. Reasoning effort switches live the same way.
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item == "high" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.select_reasoning_effort()
local effort_live = vim.wait(5000, function()
  return winbar_text(visible_input_win()):find("high", 1, true) ~= nil
end, 100)
check("effort switches over the wire", effort_live)
check("no runtime restart on effort switch", #vim.fn.readfile(boots_file) == boots_before)

-- 6f. One-line tool outputs fold to just their header (the trailing
-- separator line folds with the output).
ndsh._on_send("oneline check")
local oneline = vim.wait(10000, function()
  return chat_text():find("FAKE%-OUTRO: oneline check") ~= nil
end, 100)
check("oneline turn rendered", oneline)
local one_lnum
for lnum, line in ipairs(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)) do
  if line:find("one line", 1, true) then
    one_lnum = lnum
    break
  end
end
check(
  "one-line tool output folds to its header",
  one_lnum ~= nil
    and vim.api.nvim_win_call(vim.fn.bufwinid(chat_buf), function()
      return vim.fn.foldclosed(one_lnum) ~= -1
    end)
)
local one_start, one_end
if one_lnum then
  one_start, one_end = fold_bounds(one_lnum)
end
check(
  "one-line tool fold starts at its header",
  one_start ~= nil and line_at(one_start):find("✓ bash", 1, true) == 1
)
check("blank separates the one-line tool block", one_end ~= nil and line_at(one_end + 1) == "")

-- 6g. Parallel tool calls: both headers land before either result, and the
-- results arrive out of order. Each output must stay under its own header
-- and fold with it, never under the sibling's.
ndsh._on_send("parallel check")
local parallel_done = vim.wait(10000, function()
  return chat_text():find("FAKE%-OUTRO: parallel check") ~= nil
end, 100)
check("parallel turn rendered", parallel_done)

local para_a, para_b, para_out_a, para_out_b
for lnum, line in ipairs(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)) do
  if line:find("PARALLEL-A.md", 1, true) then
    para_a = lnum
  elseif line:find("PARALLEL-B.md", 1, true) then
    para_b = lnum
  elseif line:find("parallel output A", 1, true) then
    para_out_a = lnum
  elseif line:find("parallel output B", 1, true) then
    para_out_b = lnum
  end
end
check(
  "both parallel headers rendered in call order",
  para_a ~= nil and para_b ~= nil and para_a < para_b
)
check("first parallel output sits under its header", para_a ~= nil and para_out_a == para_a + 1)
check(
  "second parallel header follows the first block's blank",
  para_a ~= nil and para_b == para_a + 3
)
check("second parallel output sits under its header", para_b ~= nil and para_out_b == para_b + 1)
local pa_start, pa_end
if para_out_a then
  pa_start, pa_end = fold_bounds(para_out_a)
end
check(
  "first parallel block folds from its header through its output",
  para_a ~= nil and para_out_a ~= nil and pa_start == para_a and pa_end == para_out_a
)
local pb_start, pb_end
if para_out_b then
  pb_start, pb_end = fold_bounds(para_out_b)
end
check(
  "second parallel block folds from its header through its output",
  para_b ~= nil and para_out_b ~= nil and pb_start == para_b and pb_end == para_out_b
)
check(
  "parallel blocks stay separate",
  pa_end ~= nil and pb_start ~= nil and pb_start > pa_end
)
check("blank separates the second parallel block", pb_end ~= nil and line_at(pb_end + 1) == "")

-- 6d. /new creates a named session locally without touching the wire, and
-- the session stays provisional (unpersisted) until its first message.
ndsh._on_send("/new named-test")
local named_buf = find_chat_buf()
check("/new swaps the panel to the new session", named_buf ~= nil and named_buf ~= chat_buf)
check(
  "/new names the session",
  named_buf ~= nil and winbar_text(vim.fn.bufwinid(named_buf)):find("named%-test") ~= nil
)
check("/new never hits the wire", chat_text():find("FAKE%-OUTRO: /new") == nil)
check(
  "unsent session stays out of the store",
  not table.concat(vim.fn.readfile(store_dir .. "/sessions.json"), "\n"):find("named%-test")
)
ndsh._on_send("provisional check")
local named_served = vim.wait(10000, function()
  return table.concat(vim.api.nvim_buf_get_lines(named_buf, 0, -1, false), "\n"):find("FAKE%-OUTRO: provisional check") ~= nil
end, 100)
check("first message served in the new session", named_served)
check(
  "first message persists the session",
  table.concat(vim.fn.readfile(store_dir .. "/sessions.json"), "\n"):find("named%-test") ~= nil
)
-- Back to chat 1 so the sections below find it active.
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.name == "integration hello" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.sessions()
check("navigator returns to chat 1", vim.fn.bufwinid(chat_buf) ~= -1)

local function switch_session(name)
  vim.ui.select = function(items, _, on_choice)
    for i, item in ipairs(items) do
      if item.name == name then
        on_choice(item, i)
        return
      end
    end
    on_choice(nil, nil)
  end
  ndsh.sessions()
end

-- 6m. Per-session switching: :NDSHModel/:NDSHReasoning touched only the
-- active session; other live sessions keep their own route and effort.
switch_session("named-test")
check(
  "other session keeps the runtime model",
  winbar_text(visible_input_win()):find("fake%-v1") ~= nil
)
check(
  "other session keeps the runtime effort",
  winbar_text(visible_input_win()):find("auto", 1, true) ~= nil
)
switch_session("integration hello")
check(
  "switched session keeps its model",
  winbar_text(visible_input_win()):find("fake%-v2") ~= nil
)
check(
  "switched session keeps its effort",
  winbar_text(visible_input_win()):find("high", 1, true) ~= nil
)

local reg = require("ndsh.persist").load(require("ndsh.config").resolve({
  store_path = store_dir .. "/credentials.json",
}))
local hello_entry
for _, e in ipairs(reg) do
  if e.name == "integration hello" then
    hello_entry = e
  end
end
check(
  "registry records the per-session route",
  hello_entry ~= nil and hello_entry.route ~= nil and hello_entry.route.model == "fake-v2"
)
check("registry records the per-session effort", hello_entry ~= nil and hello_entry.effort == "high")

-- 6n. Route and effort survive a runtime restart: the registry re-applies
-- them after the stock resume re-selects the initialize route.
local boots_restart = #vim.fn.readfile(boots_file)
ndsh.restart_session()
local ready_again = vim.wait(20000, function()
  return has_status(visible_input_win(), "idle")
end, 100)
check(
  "runtime restarted for route persistence",
  ready_again and #vim.fn.readfile(boots_file) == boots_restart + 1
)
ndsh._on_send("route persistence")
local persisted_turn = vim.wait(20000, function()
  return chat_text():find("FAKE%-OUTRO: route persistence") ~= nil
end, 100)
check("prompt after restart renders", persisted_turn)
check(
  "per-session model survives restart",
  winbar_text(visible_input_win()):find("fake%-v2") ~= nil
)
check(
  "per-session effort survives restart",
  winbar_text(visible_input_win()):find("high", 1, true) ~= nil
)
-- The agent-moved cwd is replayed from the wire log on resume, so the
-- registry re-asserts the MOVED directory and re-grants it, not the one the
-- session was originally created in.
check(
  "agent-moved cwd survives a restart",
  winbar_text(visible_chat_win()):find("moved%-cwd") ~= nil
)
local moved_grants = 0
for _, line in ipairs(vim.fn.readfile(grants_file)) do
  if line == moved_dir then
    moved_grants = moved_grants + 1
  end
end
check("resume re-grants the moved writable root", moved_grants >= 2)

-- 6o. The bang variants change the runtime default and every live session.
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.model == "fake-v3" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.select_model({ runtime_wide = true })
local wide = vim.wait(10000, function()
  return winbar_text(visible_input_win()):find("fake%-v3") ~= nil
end, 100)
check("bang switch applies to the active session", wide)
switch_session("named-test")
check(
  "bang switch applies to other live sessions",
  winbar_text(visible_input_win()):find("fake%-v3") ~= nil
)
switch_session("integration hello")

-- 6o'. A runtime-wide effort switch preserves each session's model: only
-- the effort changes, never the per-session route.
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.model == "fake-v2" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.select_model()
check(
  "session model switched back for the effort test",
  vim.wait(5000, function()
    return winbar_text(visible_input_win()):find("fake%-v2") ~= nil
  end, 100)
)

vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item == "high" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.select_reasoning_effort({ runtime_wide = true })
check(
  "runtime-wide effort keeps the active session's model",
  vim.wait(10000, function()
    local bar = winbar_text(visible_input_win())
    return bar:find("fake%-v2") ~= nil and bar:find("high", 1, true) ~= nil
  end, 100)
)
switch_session("named-test")
check(
  "runtime-wide effort keeps other session models",
  winbar_text(visible_input_win()):find("fake%-v3") ~= nil
    and winbar_text(visible_input_win()):find("high", 1, true) ~= nil
)
switch_session("integration hello")

-- 6p. A route picked before the first message rides the first query
-- (session/query#route); the request/context confirms it on the wire.
ndsh.new_session("provisional-route")
local prov_buf = find_chat_buf()
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.model == "fake-v2" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.select_model()
check(
  "provisional winbar shows the picked model",
  winbar_text(visible_input_win()):find("fake%-v2") ~= nil
)
ndsh._on_send("first route")
local first_route = vim.wait(10000, function()
  local text = table.concat(vim.api.nvim_buf_get_lines(prov_buf, 0, -1, false), "\n")
  return text:find("FAKE%-OUTRO: first route") ~= nil
end, 100)
check("provisional first message renders", first_route)
check(
  "first query applied the picked route",
  winbar_text(visible_input_win()):find("fake%-v2") ~= nil
)
switch_session("integration hello")

-- 6b. Persistence: a stored session restores detached and resumes on
-- activation; deletion removes it everywhere.
vim.ui.select = function(items, _, on_choice)
  for i, item in ipairs(items) do
    if item.name == "old chat" then
      on_choice(item, i)
      return
    end
  end
  on_choice(nil, nil)
end
ndsh.sessions()
local old_buf
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_get_name(b):find("ndsh://chat/persisted%-1") then
    old_buf = b
  end
end
check("stored session restored with its buffer", old_buf ~= nil)
local function old_text()
  return table.concat(vim.api.nvim_buf_get_lines(old_buf, 0, -1, false), "\n")
end
local resumed = vim.wait(10000, function()
  return old_text():find("session resumed", 1, true) ~= nil
end, 100)
check("activation resumes the wire session (notice)", resumed)
local old_input_win
for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  if vim.api.nvim_win_get_buf(win) ~= old_buf then
    old_input_win = win
  end
end
check(
  "resumed session uses build mode when the log has no plan selection",
  old_input_win ~= nil and winbar_text(old_input_win):find("NDSHModePlanInactive", 1, true) ~= nil
)
ndsh._on_send("resumed talk")
local served = vim.wait(10000, function()
  return old_text():find("FAKE%-OUTRO: resumed talk") ~= nil
end, 100)
check("resumed session serves prompts", served)

vim.ui.select = function(_, _, on_choice)
  on_choice("Delete", 1)
end
ndsh.delete_session()
-- The wire-plus path runs the teardown in the async wire callback.
local wiped = vim.wait(5000, function()
  return not vim.api.nvim_buf_is_valid(old_buf)
end, 50)
check("delete wipes the transcript buffer", wiped)
local dropped = vim.wait(5000, function()
  return not table.concat(vim.fn.readfile(store_dir .. "/sessions.json"), "\n"):find("old chat", 1, true)
end, 50)
check("store drops the deleted session", dropped)
check("panel falls back to a remaining session", ndsh.is_open())
-- With session/delete advertised, the wire session is deleted too.
local wire_deleted = vim.wait(5000, function()
  local ok, lines = pcall(vim.fn.readfile, store_dir .. "/wire_sessions.deleted")
  return ok and table.concat(lines, "\n"):find("persisted%-1") ~= nil
end, 50)
check("wire delete removes the wire session", wire_deleted)

-- 7. Graceful stop: no error state, winbar shows stopped.
ndsh.stop_session()
local stopped = vim.wait(5000, function()
  local win = vim.fn.bufwinid(input1_buf)
  return win ~= -1 and has_status(win, "stopped")
end, 50)
check("stop is quiet and shows stopped", stopped)

-- 8. Stock runtime (no wire-plus caps): delete falls back to local-only
-- teardown without a wire call. The fixture advertises nothing in stock
-- mode; flip it per boot and restart.
vim.fn.writefile({}, store_dir .. "/wire_sessions.stock")
ndsh.restart_session()
local conv1_buf = find_chat_buf()
ndsh._on_send("stock fallback probe")
local probe_served = vim.wait(10000, function()
  return table.concat(vim.api.nvim_buf_get_lines(conv1_buf, 0, -1, false), "\n"):find("FAKE%-OUTRO: stock fallback probe") ~= nil
end, 100)
check("stock runtime serves prompts", probe_served)
local deleted_before = table.concat(vim.fn.readfile(store_dir .. "/wire_sessions.deleted"), "\n")
ndsh.delete_session()
local stock_wiped = vim.wait(5000, function()
  return not vim.api.nvim_buf_is_valid(conv1_buf)
end, 50)
check("stock fallback tears down locally", stock_wiped)
check(
  "stock fallback makes no wire delete call",
  table.concat(vim.fn.readfile(store_dir .. "/wire_sessions.deleted"), "\n") == deleted_before
)
vim.fn.delete(store_dir .. "/wire_sessions.stock")

if failures > 0 then
  print(("%d check(s) failed"):format(failures))
  vim.cmd("cquit 1")
end
print("all integration checks passed")
vim.cmd("quitall!")
