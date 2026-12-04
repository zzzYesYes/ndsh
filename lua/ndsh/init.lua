--- ndsh plugin entry: setup, the conversation registry, runtime wiring,
--- commands, and local slash commands. Per-conversation window/buffer
--- behavior lives in ndsh.conversation; process/transport in ndsh.runtime.
local config = require("ndsh.config")
local Runtime = require("ndsh.runtime")
local Conversation = require("ndsh.conversation")
local commands = require("ndsh.commands")
local persist = require("ndsh.persist")
local prompts = require("ndsh.ui.prompts")
local sessions_ui = require("ndsh.ui.sessions")
local messages_ui = require("ndsh.ui.messages")

local M = {}

local state = {
  cfg = nil, ---@type table|nil
  runtime = nil, ---@type table|nil NdsRuntime
  conn = "stopped", -- runtime connection state: starting|ready|error|stopped
  conversations = {}, ---@type table[] ordered, most recently created last
  by_id = {}, ---@type table<string, table>
  active = nil, ---@type table|nil
  seq = 0,
  activity = {}, ---@type table<string, integer> conv id -> monotonically increasing activity stamp
  activity_seq = 0,
  --- ASCII spinner, animated while any conversation is running.
  spinner = { idx = 1, timer = nil, frames = { "|", "/", "-", "\\" } },
  --- Wire events waiting to be projected. The job callback only enqueues;
  --- a scheduled, time-budgeted drain does the decode→project→render work
  --- so keystrokes interleave between ticks instead of waiting behind it.
  event_queue = {}, ---@type { session_id: string, event: table }[]
  event_drain_scheduled = false,
}

---Advance the spinner for every running conversation; idle conversations
---keep their static winbar. The timer runs only while something runs.
local function update_spinner()
  local any_running = false
  for _, conv in ipairs(state.conversations) do
    if conv.status == "running" then
      any_running = true
      break
    end
  end
  local spinner = state.spinner
  if any_running and not spinner.timer then
    spinner.timer = vim.uv.new_timer()
    spinner.timer:start(0, 120, vim.schedule_wrap(function()
      spinner.idx = spinner.idx % #spinner.frames + 1
      for _, conv in ipairs(state.conversations) do
        if conv.status == "running" then
          conv:refresh_chrome()
        end
      end
    end))
  elseif not any_running and spinner.timer then
    spinner.timer:stop()
    spinner.timer:close()
    spinner.timer = nil
  end
end

local function ensure_setup()
  if not state.cfg then
    M.setup({})
  end
end

---@param conv table
local function touch(conv)
  state.activity_seq = state.activity_seq + 1
  state.activity[conv.id] = state.activity_seq
  conv.last_active = os.time()
end

---Persist the registry (create/rename/delete/activate; not every touch).
---Provisional conversations — created this process, never sent on the wire
--- — are skipped, so toggling around never litters the store with empties.
local function persist_save()
  if not state.cfg.persist_sessions then
    return
  end
  local entries = {}
  for _, conv in ipairs(state.conversations) do
    if conv.wire_touched or conv.stored then
      entries[#entries + 1] = {
        id = conv.id,
        name = conv.name,
        created = conv.created,
        last_active = conv.last_active or conv.created,
        cwd = conv.cwd,
        plan_active = conv.plan_active,
        route = conv.desired,
        effort = conv.desired_effort,
      }
    end
  end
  persist.save(state.cfg, entries)
end

---Write one conversation's transcript to disk (turn/end and VimLeavePre).
---@param conv table
local function save_transcript(conv)
  if not state.cfg.persist_sessions then
    return
  end
  if not (conv.chat_buf and vim.api.nvim_buf_is_valid(conv.chat_buf)) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(conv.chat_buf, 0, -1, false)
  if #lines <= 1 and (lines[1] or "") == "" then
    return -- nothing rendered yet; don't clobber a previous transcript
  end
  persist.save_transcript(state.cfg, conv.id, lines)
end

---Load a restored (detached) conversation's persisted transcript, once.
---Must run before any fresh-start id change: the file is keyed by wire id.
---@param conv table
local function restore_transcript(conv)
  if conv.transcript_restored then
    return
  end
  conv.transcript_restored = true
  local lines = persist.load_transcript(state.cfg, conv.id)
  if lines then
    require("ndsh.ui.chat").restore(conv.chat_buf, lines)
  end
end

---A live session moved itself (the agent's working_directory tool). The
---registry and winbar follow via the cwd op; the sandbox needs the same
---write grant /cwd makes, because dsh resolves workspace-write against the
---session's immutable header cwd and logs the move without widening it.
---Deliberate policy: an agent-initiated move grants its new directory too,
---so the sandbox boundary matches the directory the user sees. Drop the
---grant to keep dsh's permission roots pinned to the header cwd instead.
---@param conv table
local function adopt_session_cwd(conv)
  persist_save()
  require("ndsh.log").info("session cwd moved", conv.id, conv.cwd)
  if
    state.runtime
    and state.runtime.state == "ready"
    and conv.resume_state == "live"
    and state.runtime:supports("session/grant-writable-root")
  then
    state.runtime:grant_writable_root(conv.id, conv.cwd, function(err)
      if err then
        require("ndsh.log").warn("session cwd grant failed", conv.id, err.message or err)
      end
    end)
  end
end

---Create and register a conversation. With `stored`, restores a persisted
---entry as detached: its original wire id is the resume address.
---@param name string|nil
---@param stored table|nil NdsStoredSession
---@return table conv
local function new_conversation(name, stored)
  state.seq = state.seq + 1
  if not stored then
    state.live_seq = (state.live_seq or 0) + 1
  end
  local conv = Conversation.new(state.cfg, {
    id = stored and stored.id or ("ndsh-%d-%d"):format(state.seq, math.random(100000)),
    name = name or (stored and stored.name) or ("chat " .. state.live_seq),
  }, {
    on_send = function(c, text)
      M._on_send(c, text)
    end,
    should_quit = function()
      -- Only the panel is left in the only tab, it is the only registered
      -- conversation, and the takeover replaced nothing worth restoring.
      local only_conv = state.active
      return #state.conversations == 1
        and only_conv.takeover
        and #vim.api.nvim_list_tabpages() == 1
        and not only_conv.prev_contentful
        and state.cfg.restore == "quit"
    end,
    restore = function(survivor, prev_buf)
      if prev_buf and vim.api.nvim_buf_is_valid(prev_buf) then
        vim.api.nvim_win_set_buf(survivor, prev_buf)
      else
        M._restore_hook(survivor)
      end
    end,
    conn_state = function()
      return state.conn
    end,
    spinner_frame = function()
      return state.spinner.frames[state.spinner.idx]
    end,
    status_changed = function()
      update_spinner()
    end,
    cwd_changed = adopt_session_cwd,
  })
  conv.created = stored and stored.created or os.time()
  conv.last_active = stored and stored.last_active or conv.created
  conv.cwd = stored and stored.cwd or vim.uv.cwd()
  conv.stored = stored ~= nil -- came from disk: always persists
  if stored then
    conv.plan_active = stored.plan_active
    if type(stored.route) == "table"
      and type(stored.route.provider) == "string"
      and type(stored.route.model) == "string"
    then
      conv.desired = { provider = stored.route.provider, model = stored.route.model }
      -- Show the remembered route before the first resume confirms it.
      conv.route = { provider = stored.route.provider, model = stored.route.model }
    end
    if type(stored.effort) == "string" then
      conv.desired_effort = stored.effort
      conv.effort = stored.effort
    end
  end
  require("ndsh.log").info("session", stored and "restored" or "created", conv.id, conv.name)
  conv.resume_state = stored and "detached" or "live"
  state.conversations[#state.conversations + 1] = conv
  state.by_id[conv.id] = conv
  touch(conv)
  if not stored then
    persist_save()
  end
  return conv
end

---Show a conversation in the single panel, swapping out the visible one.
---@param conv table
local function show_conversation(conv)
  if state.active and state.active ~= conv and state.active:is_open() then
    state.active:hide()
  end
  state.active = conv
  touch(conv)
  require("ndsh.log").debug("show session", conv.id, conv.name)
  conv:open()
  M._ensure_runtime()
end

---@return table conv the active conversation, creating the first on demand
local function active_conversation()
  if not state.active then
    state.active = new_conversation(nil)
  end
  return state.active
end

---@param opts table|nil
function M.setup(opts)
  opts = opts or {}
  state.cfg = config.resolve(opts)
  require("ndsh.log").setup(state.cfg)
  local log = require("ndsh.log")
  -- Conversations created under an earlier setup hold its config table;
  -- re-point them so route/effort/key changes reach live sessions.
  for _, conv in ipairs(state.conversations) do
    conv.cfg = state.cfg
  end
  -- The stored route applies only when setup() left provider/model at
  -- defaults; explicit configuration always wins over stored selection.
  local explicit = opts.dsh and (opts.dsh.provider ~= nil or opts.dsh.model ~= nil)
  if not explicit then
    local current = require("ndsh.credentials").current(state.cfg.store_path)
    if current then
      state.cfg.dsh.provider = current.provider
      state.cfg.dsh.model = current.model
      state.cfg.dsh.reasoning_effort = current.reasoning_effort
    end
  end
  -- Log the EFFECTIVE route (after the stored selection), not just the
  -- config default.
  log.info("setup", { layout = state.cfg.layout, provider = state.cfg.dsh.provider, model = state.cfg.dsh.model })
  -- Restore persisted conversations as detached entries (once per process).
  if state.cfg.persist_sessions and not state.restored then
    state.restored = true
    local stored_list = persist.load(state.cfg)
    for _, stored in ipairs(stored_list) do
      new_conversation(nil, stored)
    end
    -- Continue auto-naming past restored "chat N" sessions so a new session
    -- never reuses a restored session's name; custom names don't count.
    for _, conv in ipairs(state.conversations) do
      local n = conv.name:match("^chat (%d+)$")
      if n then
        state.live_seq = math.max(state.live_seq or 0, tonumber(n))
      end
    end
  end
  -- Repair the managed pi-ai route block if it drifted from the store.
  require("ndsh.routes").sync(state.cfg)
  local function map(key, fn, desc)
    if key then
      vim.keymap.set("n", key, fn, { desc = desc })
    end
  end
  map(state.cfg.keys.toggle, M.toggle, "Toggle ndsh panel")
  map(state.cfg.keys.sessions, M.sessions, "Navigate ndsh sessions")
  map(state.cfg.keys.messages, M.messages, "Scan ndsh messages")
  map(state.cfg.keys.grep, M.grep, "Grep ndsh transcript")
  map(state.cfg.keys.resume, M.resume_last, "Resume last ndsh session")
  map(state.cfg.keys.model, M.select_model, "Select ndsh model")
  map(state.cfg.keys.reasoning, M.select_reasoning_effort, "Select ndsh reasoning effort")
  map(state.cfg.keys.permission, M.select_permission, "Select ndsh permission preset")
  map(state.cfg.keys.approval, M.select_approval, "Select ndsh approval policy")
  map(state.cfg.keys.connect, M.connect, "Connect ndsh provider")
  map(state.cfg.keys.new_session, function()
    M.new_session()
  end, "New ndsh session")
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("ndsh_lifecycle", { clear = true }),
    callback = function()
      M._flush_events()
      for _, conv in ipairs(state.conversations) do
        save_transcript(conv)
      end
      M.stop_session()
    end,
  })
  -- Connect eagerly: the runtime boots in the background at plugin load so
  -- the first prompt never waits for it. Deferred so setup() returns first.
  if state.cfg.dsh.auto_connect then
    vim.schedule(function()
      M._ensure_runtime()
    end)
  end
end

---@return boolean whether the active conversation's panel is open
function M.is_open()
  return state.active ~= nil and state.active:is_open()
end

function M.open()
  ensure_setup()
  show_conversation(active_conversation())
end

function M.close()
  if state.active then
    state.active:close()
  end
end

function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open()
  end
end

function M.focus_input()
  if state.active then
    state.active:focus_input()
  end
end

---Create a conversation and show it in the panel (:NDSHNew).
---@param name string|nil
function M.new_session(name)
  ensure_setup()
  local conv = new_conversation(name)
  show_conversation(conv)
  return conv
end

---Continue a detached conversation as a fresh live session: new wire id,
---transcript kept in the buffer; the persisted record and transcript file
---move to the new id (the next transcript save carries the restored lines).
---@param conv table
---@param notice string transcript notice explaining why
local function start_fresh(conv, notice)
  local old_id = conv.id
  state.by_id[old_id] = nil
  conv.id = ("ndsh-%d-%d"):format(state.seq, math.random(100000))
  state.by_id[conv.id] = conv
  conv.resume_state = "live"
  conv.wire_touched = nil
  -- A fresh wire session starts in build mode; the old session's plan state
  -- must not leak into it (the harness logs plan/mode per session).
  conv.plan_active = nil
  persist.delete_transcript(state.cfg, old_id)
  conv:apply_op({ op = "notice", text = notice })
  persist_save()
  conv:refresh_chrome()
end

---Resume a detached conversation's wire session. On rejection the session
---continues fresh under the same name with a new wire id; on success the
---runtime reattaches with the model-side context intact. `after` fires once
---the resume settles either way; concurrent callers queue onto the
---in-flight attempt.
---@param conv table
---@param after fun()|nil
local function resume_conversation(conv, after)
  if after then
    conv._resume_cbs = conv._resume_cbs or {}
    table.insert(conv._resume_cbs, after)
  end
  if conv.resume_state == "resuming" then
    return -- already in flight; callbacks fire when it settles
  end
  local function settle()
    local cbs = conv._resume_cbs
    conv._resume_cbs = nil
    for _, cb in ipairs(cbs or {}) do
      cb()
    end
  end
  M._ensure_runtime()
  if not state.runtime or state.runtime.state == "error" then
    -- No runtime to resume on (bootstrap declined, resolve failed): go
    -- straight to fresh-start instead of hanging in "resuming" forever.
    start_fresh(conv, "no runtime to resume on; starting fresh")
    settle()
    return
  end
  conv.resume_state = "resuming"
  local log = require("ndsh.log")
  log.info("resume session", conv.id, conv.name)
  state.runtime:resume(conv.id, function(_, err)
    if err then
      log.warn("resume failed for", conv.id, err)
      start_fresh(conv, "previous session could not be resumed; starting fresh")
      vim.notify(("ndsh: could not resume %q; starting fresh"):format(conv.name), vim.log.levels.WARN)
      settle()
      return
    end
    conv.resume_state = "live"
    conv.wire_touched = true
    log.info("resumed", conv.id, conv.name)
    -- Rebuild the transcript from the wire log when the runtime serves
    -- history (wire-plus): real events replay through the real projection,
    -- restoring folds, tool states and the context meter. The persisted
    -- file copy stays as the fallback for stock runtimes.
    local function rebuild()
      state.runtime:history(conv.id, function(events)
        local chat = require("ndsh.ui.chat")
        if events then
          if #events > 0 then
            chat.reset(conv.chat_buf)
            -- Long histories insert tool output mid-buffer; markdown parsing
            -- and per-insert folds turn that into a UI freeze. Replay with
            -- both suspended, then create folds/highlighting once.
            chat.begin_replay(conv.chat_buf)
          end
          -- The wire log is authoritative for plan mode: every transition
          -- logs plan/mode, so no event means build mode. Never trust a
          -- registry cache that outlived the wire session it came from.
          conv.plan_active = nil
          for _, e in ipairs(events) do
            conv:apply_event(e, true)
          end
          if #events > 0 then
            chat.end_replay(conv.chat_buf)
          end
        end
        conv:apply_op({ op = "notice", text = "session resumed — the agent remembers" })
        persist_save()
        conv:refresh_chrome()
        -- One scroll for the whole rebuild, after the replay and notice.
        -- follow_tail also re-arms follow: a rebuilt transcript can be
        -- shorter than the pre-restart one, leaving a stale tail_line.
        conv:follow_tail()
        -- Re-assert the recorded working directory (e.g. after /cwd) and its
        -- sandbox write grant (grants are runtime-only per the sandbox
        -- contract, so they must be re-registered after every resume).
        if conv.cwd then
          state.runtime:set_cwd(conv.id, conv.cwd, nil)
          state.runtime:grant_writable_root(conv.id, conv.cwd, nil)
        end
        settle()
      end)
    end
    -- Re-assert the conversation's recorded route before the replay: a
    -- per-session pick sticks across runtimes instead of reverting to the
    -- runtime default, and the selection lands in the history we read next.
    -- The stock resume has already re-selected the initialize route (and the
    -- live model/selection event has overwritten conv.route), so use the
    -- separate desired route, never the observed one. Stock runtimes reject
    -- the method and keep their resume route, which the replay then shows.
    local want = conv.desired
    if want then
      local want_effort = conv.desired_effort
      state.runtime:set_session_model(
        conv.id,
        want.provider,
        want.model,
        want_effort ~= "auto" and want_effort or nil,
        function(rerr)
          if not rerr then
            log.info("resumed route", conv.id, want.provider, want.model, want_effort or "auto")
          end
          rebuild()
        end
      )
    else
      rebuild()
    end
  end)
end

---Jump to a conversation in the panel (:NDSHSessions selection).
---@param conv table
local function goto_conversation(conv)
  if conv.resume_state == "detached" then
    -- Transcript first: it is keyed by the original wire id, which a
    -- fresh-start fallback replaces.
    restore_transcript(conv)
    -- dsh resolves stored sessions across project directories (the store
    -- scan is not cwd-scoped), so resume works from any cwd.
    resume_conversation(conv)
  end
  show_conversation(conv)
  conv:mark_read()
  if conv:is_open() then
    vim.fn.win_gotoid(conv.chat_win)
  end
  persist_save()
end

---Session navigator (:NDSHSessions), most recently active first.
function M.sessions()
  ensure_setup()
  if #state.conversations == 0 then
    vim.notify("ndsh: no sessions yet; :NDSHNew to create one", vim.log.levels.INFO)
    return
  end
  -- Shallow copy for sorting: deepcopied conversations would be distinct
  -- objects and opening one would detach it from the registry.
  local ordered = {}
  for i, conv in ipairs(state.conversations) do
    ordered[i] = conv
  end
  table.sort(ordered, function(a, b)
    return (state.activity[a.id] or 0) > (state.activity[b.id] or 0)
  end)
  sessions_ui.open(ordered, {
    on_select = goto_conversation,
    on_delete = function(conv, done)
      M.delete_session(conv, done)
    end,
    get_lines = function(conv)
      -- Preview source: the live buffer when it has content, else the
      -- persisted transcript (detached sessions have empty buffers).
      if conv.chat_buf and vim.api.nvim_buf_is_valid(conv.chat_buf) then
        local lines = vim.api.nvim_buf_get_lines(conv.chat_buf, 0, -1, false)
        if #lines > 1 or (lines[1] or "") ~= "" then
          return lines
        end
      end
      return persist.load_transcript(state.cfg, conv.id)
    end,
    active = state.active,
  })
end

---Reactivate the most recently active session (:NDSHResume): a restored
---detached session resumes on the wire; a live one is simply focused.
function M.resume_last()
  ensure_setup()
  local best, best_stamp = nil, -1
  for _, conv in ipairs(state.conversations) do
    local stamp = conv.last_active or conv.created or 0
    if stamp > best_stamp then
      best, best_stamp = conv, stamp
    end
  end
  if not best then
    vim.notify("ndsh: no previous session; :NDSHNew to start one", vim.log.levels.INFO)
    return
  end
  goto_conversation(best)
end

---Scan the active conversation's transcript and jump to a message
---(:NDSHMessages): telescope picker when available, vim.ui.select otherwise.
function M.messages()
  ensure_setup()
  local conv = state.active
  if not conv then
    vim.notify("ndsh: no active session; :NDSHNew to create one", vim.log.levels.INFO)
    return
  end
  messages_ui.open(conv, function(entry)
    if not conv:is_open() then
      M.open()
    end
    if conv.chat_win and vim.api.nvim_win_is_valid(conv.chat_win) then
      vim.fn.win_gotoid(conv.chat_win)
      vim.api.nvim_win_set_cursor(conv.chat_win, { entry.lnum, 0 })
      vim.api.nvim_win_call(conv.chat_win, function()
        vim.cmd("normal! zvzz")
      end)
      conv:mark_read()
      -- The jump lands mid-buffer; a running stream must not yank the view
      -- to the tail on the next batch.
      conv:unfollow()
    end
  end)
end

---Live grep over the active transcript (:NDSHGrep). The pane is mirrored to
---a temp file so the same ripgrep picker as the project grep works on it;
---selecting a hit jumps to that transcript line. Falls back to the fuzzy
---buffer picker when live_grep is unavailable.
function M.grep()
  ensure_setup()
  local conv = state.active
  if not conv or not (conv.chat_buf and vim.api.nvim_buf_is_valid(conv.chat_buf)) then
    vim.notify("ndsh: no transcript to grep; :NDSHNew to create one", vim.log.levels.INFO)
    return
  end
  if not conv:is_open() then
    M.open()
  end
  if conv.chat_win and vim.api.nvim_win_is_valid(conv.chat_win) then
    vim.fn.win_gotoid(conv.chat_win)
  end
  local ok, builtin = pcall(require, "telescope.builtin")
  if not ok then
    vim.notify("ndsh: telescope is required for transcript grep", vim.log.levels.WARN)
    return
  end
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local file = dir .. "/transcript.txt"
  local lines = vim.api.nvim_buf_get_lines(conv.chat_buf, 0, -1, false)
  if vim.fn.writefile(lines, file) ~= 0 then
    pcall(vim.fn.delete, dir, "rf")
    vim.notify("ndsh: could not stage the transcript for grep", vim.log.levels.ERROR)
    return
  end
  local function cleanup()
    pcall(vim.fn.delete, dir, "rf")
  end
  local function jump(entry)
    cleanup()
    if not entry or not entry.lnum then
      return
    end
    if conv.chat_win and vim.api.nvim_win_is_valid(conv.chat_win) then
      vim.fn.win_gotoid(conv.chat_win)
      vim.api.nvim_win_set_cursor(conv.chat_win, { entry.lnum, 0 })
      vim.api.nvim_win_call(conv.chat_win, function()
        vim.cmd("normal! zvzz")
      end)
      conv:mark_read()
      conv:unfollow() -- jumped mid-buffer; don't let the stream yank the view
    end
  end
  local function fallback(err)
    cleanup()
    local okf, ferr = pcall(builtin.current_buffer_fuzzy_find, {
      prompt_title = "ndsh transcript (fuzzy)",
    })
    if not okf then
      vim.notify("ndsh: transcript grep failed: " .. tostring(err or ferr), vim.log.levels.ERROR)
    end
  end
  local okg, err = pcall(builtin.live_grep, {
    cwd = dir,
    search_dirs = { dir },
    prompt_title = "ndsh transcript grep",
    attach_mappings = function(prompt_bufnr)
      local actions = require("telescope.actions")
      local action_state = require("telescope.actions.state")
      actions.select_default:replace(function()
        jump(action_state.get_selected_entry())
        actions.close(prompt_bufnr)
      end)
      vim.keymap.set({ "i", "n" }, "<Esc>", function()
        cleanup()
        actions.close(prompt_bufnr)
      end, { buffer = prompt_bufnr })
      return true
    end,
  })
  if not okg then
    fallback(err)
  end
end

---Rename the active conversation (:NDSHRename and /rename).
---@param name string|nil prompts when nil
function M.rename(name)
  local conv = active_conversation()
  if name and name ~= "" then
    conv:rename(name)
    require("ndsh.log").info("session renamed", conv.id, name)
    touch(conv)
    persist_save()
    return
  end
  vim.ui.input({ prompt = "Session name: ", default = conv.name }, function(text)
    if text and text ~= "" then
      conv:rename(text)
      require("ndsh.log").info("session renamed", conv.id, text)
      touch(conv)
      persist_save()
    end
  end)
end

---Delete a conversation (:NDSHDelete and <C-d> in the navigator): confirm,
---then remove it from the registry, wipe its transcript buffers, and drop
---its persisted record. With wire-plus v0.6.0 the wire session is really
---deleted too: session/delete cancels and disposes the agent and removes
---the persisted store entry; session/close (no persisted removal) is the
---degraded path; stock runtimes keep the local-only fallback (the wire
---agent runs until the runtime exits and the dsh store entry remains —
---see docs/upstream-sdk-plan.md). on_done fires after a confirmed delete.
---@param target table|nil defaults to the active conversation
---@param on_done fun()|nil
function M.delete_session(target, on_done)
  ensure_setup()
  local conv = target or state.active
  if not conv then
    vim.notify("ndsh: no session to delete", vim.log.levels.WARN)
    return
  end
  vim.ui.select({ "Delete", "Cancel" }, {
    prompt = ("ndsh: delete session %q? The transcript cannot be recovered."):format(conv.name),
  }, function(choice)
    if choice ~= "Delete" then
      return
    end
    M._flush_events()
    -- Local teardown never waits on the wire: a wire failure must not
    -- strand the registry/transcript behind a zombie wire session.
    local function teardown()
      M._delete_conversation(conv)
      if on_done then
        on_done()
      end
    end
    local rt = state.runtime
    -- Stored sessions came from disk: their wire ids are real even when
    -- this runtime never resumed them (session/delete works via stat).
    -- session/close needs a live agent, so it is gated on wire_touched.
    if rt and rt.state == "ready" then
      local log = require("ndsh.log")
      local function wire_done(method)
        return function(err)
          if err then
            log.warn(method, "failed for", conv.id, err)
            vim.notify(
              ("ndsh: wire %s failed (%s) — removed locally; the runtime may still hold the session"):format(
                method,
                tostring(err.message or err)
              ),
              vim.log.levels.WARN
            )
          end
          teardown()
        end
      end
      if rt:supports("session/delete") and (conv.wire_touched or conv.stored) then
        rt:delete(conv.id, wire_done("session/delete"))
        return
      end
      if rt:supports("session/close") and conv.wire_touched then
        rt:close(conv.id, wire_done("session/close"))
        return
      end
    end
    teardown()
  end)
end

---@param conv table
function M._delete_conversation(conv)
  require("ndsh.log").info("delete session", conv.id, conv.name)
  if conv:is_open() then
    conv:hide()
  end
  for _, buf in ipairs({ conv.chat_buf, conv.input_buf }) do
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  persist.delete_transcript(state.cfg, conv.id)
  state.by_id[conv.id] = nil
  state.activity[conv.id] = nil
  for i, c in ipairs(state.conversations) do
    if c == conv then
      table.remove(state.conversations, i)
      break
    end
  end
  if state.active == conv then
    state.active = nil
    -- Fall back to the most recently active remaining conversation; with
    -- none left, land on a fresh provisional session so the panel never
    -- sits on a corpse.
    local best, best_stamp = nil, -1
    for _, c in ipairs(state.conversations) do
      local stamp = state.activity[c.id] or 0
      if stamp > best_stamp then
        best, best_stamp = c, stamp
      end
    end
    if best then
      goto_conversation(best)
    else
      M.new_session()
    end
  end
  persist_save()
  vim.notify(("ndsh: session %q deleted"):format(conv.name), vim.log.levels.INFO)
end

---@param conv table
---@param text string
local function auto_title(conv, text)
  -- Only while the auto name is still in place; user renames are kept.
  if not conv.name:match("^chat %d+$") then
    return
  end
  local title = vim.trim(text:match("^[^\n]*") or ""):gsub("%s+", " ")
  if title == "" then
    return
  end
  if vim.fn.strchars(title) > 40 then
    title = vim.fn.strcharpart(title, 0, 39) .. "…"
  end
  require("ndsh.log").info("session auto-titled", conv.id, title)
  conv:rename(title)
end

---Echo input locally, then send it on the conversation's wire session.
---Accepts (conv, text); a single argument is treated as text on the active
---conversation (test and dev harness path).
---@param conv table|string
---@param text string|nil
function M._on_send(conv, text)
  if text == nil then
    text = conv --[[@as string]]
    conv = active_conversation()
  end
  local log = require("ndsh.log")
  log.debug("send on", conv.id, text)
  if commands.run(conv, text) then
    return
  end
  if commands.is_wire_command(text) then
    -- Bare /plan only ENTERS plan mode on the wire ("/plan off to leave");
    -- make it a toggle: state-aware translation before it goes out.
    if text:match("^/plan%s*$") then
      text = conv.plan_active and "/plan off" or "/plan"
    end
    -- Mode-setting commands (/plan, /goal, /compact) are not conversation
    -- content: dim notice, no user block, no auto-title.
    conv:apply_op({ op = "notice", text = commands.wire_notice(text) })
  else
    auto_title(conv, text)
    conv:echo_user(text)
  end
  touch(conv)
  -- Provisional until the first message: a composed prompt makes the
  -- session real even when the runtime is down (it fails over to a fresh
  -- wire id on resume, transcript kept).
  conv.wire_touched = true
  persist_save()
  if not state.runtime then
    vim.notify("ndsh: runtime not connected; use :NDSHRestart", vim.log.levels.WARN)
    return
  end
  -- The conversation's route rides the query: wire-plus applies it to a
  -- session opened by this prompt (first message) before its first step,
  -- and re-asserting an existing route is a no-op. Stock runtimes ignore it.
  local function route_for_wire()
    local want = conv.desired or conv.route
    if not want then
      return nil
    end
    local effort = conv.desired_effort or conv.effort
    return {
      provider = want.provider,
      model = want.model,
      effort = effort ~= "auto" and effort or nil,
    }
  end
  if conv.resume_state == "detached" or conv.resume_state == "resuming" then
    -- Re-enter through session/resume first: a direct session/query would
    -- silently create a fresh wire session under the same id. The prompt
    -- sends once the resume settles (on the new id if it failed over).
    resume_conversation(conv, function()
      state.runtime:send(conv.id, text, route_for_wire())
    end)
    return
  end
  state.runtime:send(conv.id, text, route_for_wire())
end

---Render budget per drain tick. A burst of wire events drains in slices
---this small; between ticks the main loop is free for input, so typing
---stays responsive while output streams in.
local EVENT_DRAIN_BUDGET_MS = 8

---Apply queued events, newest of at most `budget_ms` of work, then follow
---the tail once per touched conversation. Leftovers reschedule.
---@param budget_ms number
local function drain_events(budget_ms)
  state.event_drain_scheduled = false
  local deadline = vim.uv.hrtime() + budget_ms * 1e6
  local queue = state.event_queue
  local touched = {} ---@type table<table, boolean>
  local i = 1
  while i <= #queue do
    local item = queue[i]
    i = i + 1
    local conv = state.by_id[item.session_id]
    if conv then
      -- Batched draining must not let one malformed event abort the tick
      -- and strand the rest of the queue behind it.
      local ok, aerr = pcall(conv.apply_event, conv, item.event, nil, true)
      if not ok then
        require("ndsh.log").warn("event dropped:", item.event.type, aerr)
      end
      touched[conv] = true
      if item.event.type == "turn/end" then
        save_transcript(conv)
      end
    end
    if i <= #queue and vim.uv.hrtime() >= deadline then
      break
    end
  end
  if i <= #queue then
    local rest = {}
    for j = i, #queue do
      rest[#rest + 1] = queue[j]
    end
    state.event_queue = rest
  else
    state.event_queue = {}
  end
  for conv in pairs(touched) do
    conv:after_events()
  end
  if #state.event_queue > 0 then
    state.event_drain_scheduled = true
    vim.schedule(function()
      drain_events(EVENT_DRAIN_BUDGET_MS)
    end)
  end
end

local function schedule_drain()
  if state.event_drain_scheduled then
    return
  end
  state.event_drain_scheduled = true
  vim.schedule(function()
    drain_events(EVENT_DRAIN_BUDGET_MS)
  end)
end

---Drain every queued wire event synchronously. Approval prompts correlate
---with tool calls the events established, and transcript saves must see a
---settled buffer — both need the queue empty now, not next tick.
function M._flush_events()
  drain_events(math.huge)
end

---Queue one session event for the budgeted drain; rendering never happens
---inline in the job callback.
---@param session_id string
---@param event table
function M._route_event(session_id, event)
  state.event_queue[#state.event_queue + 1] = { session_id = session_id, event = event }
  schedule_drain()
end

---Test/dev hook: apply an event to the active conversation.
---@param event table
function M._apply_event(event)
  active_conversation():apply_event(event)
end

---Create and start the runtime on first use.
function M._ensure_runtime()
  if state.runtime then
    if state.runtime.state == "stopped" then
      state.runtime:start()
    end
    return
  end
  -- No runtime resolvable anywhere: offer the managed bootstrap once, then
  -- retry. Declining falls through on the next call and reports the plain
  -- "no dsh executable" error pointing at :NDSHInstallRuntime.
  if not Runtime.resolve_cmd(state.cfg) and not state.bootstrap_offered then
    state.bootstrap_offered = true
    require("ndsh.bootstrap").ensure(state.cfg, function(ok)
      if ok then
        M._ensure_runtime()
      end
    end)
    return
  end
  state.runtime = Runtime.new(state.cfg, {
    on_event = function(session_id, event)
      M._route_event(session_id, event)
    end,
    on_status = function(session_id, status)
      local conv = state.by_id[session_id]
      if conv then
        conv:set_status(status)
      end
    end,
    on_state = function(conn)
      state.conn = conn
      if conn == "stopped" or conn == "error" then
        -- A dead runtime runs nothing: any turn in flight when it stopped
        -- is over, and no session.status will arrive to say so.
        for _, conv in ipairs(state.conversations) do
          conv:set_status("idle")
          -- The wire session died with the process. Mark live sessions
          -- detached so the next activation re-enters via session/resume;
          -- otherwise session/query would silently start a FRESH session
          -- under the same id (getOrCreateSession), losing the context.
          -- Never-sent sessions have nothing to resume and stay live.
          if conv.resume_state == "live" and conv.wire_touched then
            conv.resume_state = "detached"
          end
        end
      else
        for _, conv in ipairs(state.conversations) do
          conv:refresh_chrome()
        end
      end
    end,
    on_notify = function(msg, level)
      local log = require("ndsh.log")
      if level >= vim.log.levels.WARN then
        log.warn("notify:", msg)
      else
        log.info("notify:", msg)
      end
      vim.notify(msg, level)
    end,
    on_approval = function(params, respond)
      -- Wire events are queued for the budgeted drain; the tool/call that
      -- correlates with this ask may still be pending, so settle it first.
      M._flush_events()
      local auto = prompts.auto_outcome(params, state.cfg.dsh.auto_approve)
      if auto then
        require("ndsh.log").info("auto-approved approval", params.toolName, params.reason)
        respond({ outcome = auto })
        return
      end
      local conv = params.sessionId and state.by_id[params.sessionId] or nil
      -- The wire carries no arguments; correlate the callId with the
      -- tool/call event when it arrived first (real runtime order).
      local call = conv and params.callId and conv.pending_tools[params.callId] or nil
      prompts.approval(params, respond, conv and conv.name or nil, call)
    end,
    on_user_question = function(params, respond)
      M._flush_events()
      local conv = params.sessionId and state.by_id[params.sessionId] or nil
      prompts.user_question(params, respond, conv and conv.name or nil)
    end,
  })
  state.runtime:start()
end

function M.stop_session()
  if state.runtime then
    state.runtime:stop()
  end
end

---Toggle plan mode on the active conversation. Bare /plan only ENTERS plan
---mode on the wire ("/plan off to leave"), so the toggle is state-aware:
---/plan off when active, /plan otherwise. The runtime's plan/mode event
---flips the winbar indicator.
function M.toggle_plan_mode()
  ensure_setup()
  local conv = active_conversation()
  M._on_send(conv, conv.plan_active and "/plan off" or "/plan")
end

---Set a session's working directory (/cwd): the registry always, the wire
---when the session is live (the change persists in the session log).
---Default path: nvim's process cwd.
---@param conv table
---@param path string|nil
function M.set_cwd(conv, path)
  ensure_setup()
  path = path or vim.uv.cwd()
  path = vim.fn.expand(path) -- ~ and $VARS
  if vim.fn.isdirectory(path) ~= 1 then
    conv:apply_op({ op = "notice", text = "no such directory: " .. path })
    return
  end
  conv.cwd = path
  persist_save()
  conv:refresh_chrome()
  conv:refresh_branch(true)
  require("ndsh.log").info("session cwd set", conv.id, path)
  if state.runtime and state.runtime.state == "ready" and conv.resume_state == "live" then
    state.runtime:set_cwd(conv.id, path, function(_, err)
      if err then
        conv:apply_op({
          op = "notice",
          text = ("working directory: %s (wire refused: %s)"):format(vim.fn.fnamemodify(path, ":~"), tostring(err.message or err)),
        })
        return
      end
      -- The sandbox boundary follows the session's immutable header cwd;
      -- grant writes under the new directory explicitly (wire-plus).
      state.runtime:grant_writable_root(conv.id, path)
      conv:apply_op({ op = "notice", text = "working directory: " .. vim.fn.fnamemodify(path, ":~") })
    end)
    return
  end
  conv:apply_op({ op = "notice", text = "working directory: " .. vim.fn.fnamemodify(path, ":~") .. " (applies on resume)" })
end

---Interrupt the active conversation's running turn (Esc in the panel).
---No-op when idle. Needs the wire-plus server (session/cancel); a stock
---runtime rejects the method with a clear notify.
function M.cancel()
  ensure_setup()
  local conv = state.active
  if not conv or conv.status ~= "running" then
    return
  end
  if not state.runtime then
    return
  end
  state.runtime:cancel(conv.id, function(err)
    if err then
      vim.notify(
        "ndsh: cancel failed — runtime lacks session/cancel (ndsh-dsh-wire-plus not installed?)",
        vim.log.levels.WARN
      )
    end
  end)
end

function M.restart_session()
  if state.runtime then
    state.runtime:restart()
  else
    M._ensure_runtime()
  end
end

---Install the managed runtime (:NDSHInstallRuntime): a pinned Node.js +
---@deepseek-ai/dsh under stdpath("data")/ndsh/bootstrap, then connect.
function M.install_runtime()
  ensure_setup()
  require("ndsh.bootstrap").install(state.cfg, function(ok, err)
    if ok then
      M.restart_session()
    else
      vim.notify("ndsh: runtime install failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end)
end

---Masked secret entry for API keys (inputsecret); module-level so tests
---can stub it.
---@param prompt string
---@param cb fun(secret: string)
function M._ask_secret(prompt, cb)
  cb(vim.fn.inputsecret(prompt))
end

---Browser login via the dsh web host: boot the managed runtime in web
---profile, let the user finish in the browser, then restart the runtime —
---the account token persists in the dsh profile and the LLM adapter picks
---it up without any API key.
---@param provider table cfg.providers entry
local function browser_login(provider)
  local Runtime = require("ndsh.runtime")
  local cmd = Runtime.resolve_cmd(state.cfg)
  if not cmd then
    return vim.notify("ndsh: no dsh runtime to boot the login host; :NDSHInstallRuntime first", vim.log.levels.ERROR)
  end
  cmd = vim.deepcopy(cmd)
  for i, a in ipairs(cmd) do
    if a == "--profile" and cmd[i + 1] then
      cmd[i + 1] = "web"
    end
  end
  local job = vim.fn.jobstart(cmd, { detach = false })
  if job <= 0 then
    return vim.notify("ndsh: failed to start the login host", vim.log.levels.ERROR)
  end
  vim.ui.open("http://127.0.0.1:3080")
  vim.ui.select({ "Done — I logged in", "Cancel" }, {
    prompt = "ndsh: finish the " .. (provider.label or provider.id) .. " login at http://127.0.0.1:3080",
  }, function(choice)
    pcall(vim.fn.jobstop, job)
    if choice ~= "Done — I logged in" then
      return
    end
    M.restart_session()
    vim.notify("ndsh: runtime restarting on the account login — the winbar shows whether it connected", vim.log.levels.INFO)
  end)
end

---Format a token count compactly: 1234 → "1.2k", 1234567 → "1.2M".
---@param n integer
---@return string
local function fmt_tokens(n)
  if n >= 1000000 then
    return ("%.1fM"):format(n / 1000000)
  elseif n >= 10000 then
    return ("%dk"):format(n / 1000)
  elseif n >= 1000 then
    return ("%.1fk"):format(n / 1000)
  end
  return tostring(n)
end

---Show session token usage and the active provider's account balance
---(/usage, :NDSHUsage) as transcript notices on the active conversation
---(notifies when no panel session exists). Token totals cover what this
---client has seen; the balance comes from the provider's API when it has
---one, an honest reason otherwise.
function M.usage()
  ensure_setup()
  local provider
  for _, p in ipairs(state.cfg.providers) do
    if p.id == state.cfg.dsh.provider then
      provider = p
      break
    end
  end
  local conv = state.active
  local function tell(msg)
    if conv and conv.chat_buf and vim.api.nvim_buf_is_valid(conv.chat_buf) then
      conv:apply_op({ op = "notice", text = msg })
    else
      vim.notify("ndsh: " .. msg, vim.log.levels.INFO)
    end
  end
  -- Session token summary: always available from the wire events.
  if conv then
    local parts = {}
    local t = conv.tokens
    if t.input > 0 or t.output > 0 then
      local line = ("%s in · %s out"):format(fmt_tokens(t.input), fmt_tokens(t.output))
      if (t.cached or 0) > 0 then
        line = line .. (" · %s cached"):format(fmt_tokens(t.cached))
      end
      parts[#parts + 1] = line
    end
    if conv.context.used then
      local ctx = fmt_tokens(conv.context.used)
      if conv.context.window then
        ctx = ctx
          .. ("/%s · %d%%"):format(fmt_tokens(conv.context.window), math.floor(conv.context.used / conv.context.window * 100 + 0.5))
      end
      parts[#parts + 1] = "context " .. ctx
    end
    if #parts > 0 then
      tell(("session tokens — %s"):format(table.concat(parts, " · ")))
    end
  end
  -- Provider balance when the provider exposes one.
  if not provider then
    return tell(("no balance information for provider %q"):format(state.cfg.dsh.provider))
  end
  local env = require("ndsh.credentials").env_for(provider.id, state.cfg.store_path)
  require("ndsh.provider_api").fetch_balance(provider, env, function(text, err)
    tell(("%s balance: %s"):format(provider.label or provider.id, text or err))
  end)
end

---Interactive provider connection (:NDSHConnect): pick a provider, enter
---its credentials and model, persist them, then restart the runtime.
function M.connect()
  ensure_setup()
  local credentials = require("ndsh.credentials")
  require("ndsh.ui.providers").open(state.cfg.providers, function(provider)
    if not provider then
      return
    end

    -- pi-ai route providers: make sure the route exists in the sdk
    -- profile's patch layer before the runtime (re)starts on it.
    if provider.route then
      require("ndsh.routes").ensure_route(state.cfg, provider.route)
    end
    local env = {}
    local ask_key ---@type fun(i: integer) forward-declared: the 401 retry loops back
    local function ask_model()
      local function finish(model)
        local credentials = require("ndsh.credentials")
        credentials.set(provider.id, { env = env, model = model }, state.cfg.store_path)
        credentials.set_current(provider.id, model, state.cfg.store_path)
        state.cfg.dsh.provider = provider.id
        state.cfg.dsh.model = model
        -- A catalog model picked at connect time may not be declared on
        -- the pi-ai route yet; declare it before the runtime boots on it.
        if provider.route then
          require("ndsh.routes").ensure_model(state.cfg, provider.route.id, model)
        end
        M.restart_session()
        vim.notify(("ndsh: connected %s (%s)"):format(provider.label, model), vim.log.levels.INFO)
      end
      local function free_text()
        vim.ui.input({ prompt = "Model: ", default = provider.default_model or "" }, function(model)
          if not model or model == "" then
            return
          end
          finish(model)
        end)
      end
      -- One catalog fetch validates the key AND feeds the model picker.
      require("ndsh.provider_api").fetch(provider, env, function(models, status)
        if status == 401 or status == 403 then
          env = {}
          ask_key(1, true)
          return
        end
        if not models then
          vim.notify(
            ("ndsh: could not reach %s; keeping the key unvalidated"):format(provider.label),
            vim.log.levels.WARN
          )
          return free_text()
        end
        local candidates = {}
        for _, m in ipairs(models) do
          if m == provider.default_model then
            table.insert(candidates, 1, { provider = provider.id, model = m })
          else
            candidates[#candidates + 1] = { provider = provider.id, model = m }
          end
        end
        candidates[#candidates + 1] = { provider = provider.id, custom = true }
        require("ndsh.ui.models").open(candidates, function(choice)
          if choice.custom then
            free_text()
            return
          end
          finish(choice.model)
        end)
      end)
    end
    ---@param i integer
    ---@param rejected boolean|nil the last attempt was refused; say so in the prompt
    ask_key = function(i, rejected)
      if i > #provider.env then
        local env_name = provider.env and provider.env[1]
        if next(env) == nil and not (env_name and vim.env[env_name]) then
          return vim.notify(("ndsh: no API key entered; %s not connected"):format(provider.label), vim.log.levels.WARN)
        end
        ask_model()
        return
      end
      local name = provider.env[i]
      local hint = provider.console_url and (" — " .. provider.console_url) or ""
      local prompt = rejected
          and ("✗ key rejected by %s — try again, or empty to abort\nAPI key (%s)%s: "):format(provider.label, name, hint)
        or ("API key (%s)%s, empty to skip: "):format(name, hint)
      M._ask_secret(prompt, function(secret)
        -- Clipboard pastes often carry whitespace; a padded key is a 401.
        secret = (secret or ""):gsub("%s+", "")
        if secret ~= "" then
          env[name] = secret
        end
        ask_key(i + 1, rejected)
      end)
    end
    if provider.account_login then
      vim.ui.select({ "Paste API key", "Browser login (account)" }, {
        prompt = ("ndsh: connect %s via"):format(provider.label),
      }, function(method)
        if method == "Browser login (account)" then
          return browser_login(provider)
        end
        if method then
          ask_key(1)
        end
      end)
      return
    end
    ask_key(1)
  end, function(provider_id)
    return credentials.get(provider_id, state.cfg.store_path) ~= nil
  end)
end

---Apply a route to one conversation's local state (chrome + persistence).
---@param conv table
---@param provider string
---@param model string
---@param effort string|nil nil = adapter default ("auto")
local function set_conv_route(conv, provider, model, effort)
  conv.desired = { provider = provider, model = model }
  conv.desired_effort = effort or "auto"
  conv.route = { provider = provider, model = model }
  conv.effort = effort or "auto"
  conv:refresh_chrome()
end

---Switch the runtime default and every live session (wire-plus
---session/set_model), restarting when the runtime lacks the extension.
---Also persists the route on every conversation so detached sessions pick
---it up when they resume. cb fires when settled.
---@param provider string
---@param model string
---@param effort string|nil
---@param cb fun()|nil
local function switch_runtime_route(provider, model, effort, cb)
  state.cfg.dsh.provider = provider
  state.cfg.dsh.model = model
  state.cfg.dsh.reasoning_effort = effort
  require("ndsh.credentials").set_current(provider, model, state.cfg.store_path, effort)
  local function apply_local()
    for _, conv in ipairs(state.conversations) do
      set_conv_route(conv, provider, model, effort)
    end
    persist_save()
  end
  local rt = state.runtime
  if rt and rt.state == "ready" and rt:supports("session/set_model") then
    rt:set_model(provider, model, effort, function(err)
      if err then
        apply_local()
        M.restart_session()
      else
        apply_local()
      end
      if cb then
        cb()
      end
    end)
    return
  end
  apply_local()
  M.restart_session()
  if cb then
    cb()
  end
end

---Switch the reasoning effort runtime-wide WITHOUT changing per-session
---models: update the default for sessions created later, then re-select
---each live session's own route with the new effort. Routers without the
---0.5.1 default setter fall back to the route-wide switch.
---@param effort string|nil
---@param cb fun()|nil
local function switch_runtime_effort(effort, cb)
  local provider = state.cfg.dsh.provider
  local model = state.cfg.dsh.model
  state.cfg.dsh.reasoning_effort = effort
  require("ndsh.credentials").set_current(provider, model, state.cfg.store_path, effort)
  local function apply_local()
    for _, conv in ipairs(state.conversations) do
      conv.desired_effort = effort or "auto"
      conv.effort = effort or "auto"
      conv:refresh_chrome()
    end
    persist_save()
  end
  local rt = state.runtime
  if not (rt and rt.state == "ready"
      and rt:supports("session/set_default_model")
      and rt:supports("session/set_model#session")) then
    if rt and rt.state == "ready" then
      vim.notify(
        "ndsh: wire-plus v0.5.1 not loaded — effort switch applies runtime-wide (restart to preserve session models)",
        vim.log.levels.WARN
      )
    end
    return switch_runtime_route(provider, model, effort, cb)
  end
  rt:set_default_model(provider, model, effort, function(err)
    if err then
      apply_local()
      M.restart_session()
      if cb then
        cb()
      end
      return
    end
    apply_local()
    local log = require("ndsh.log")
    local pending = 1
    local function done()
      pending = pending - 1
      if pending == 0 and cb then
        cb()
      end
    end
    for _, conv in ipairs(state.conversations) do
      local want = conv.desired or conv.route
      if want and conv.resume_state == "live" and conv.wire_touched then
        pending = pending + 1
        rt:set_session_model(conv.id, want.provider, want.model, effort, function(serr)
          if serr then
            log.warn("effort switch failed for", conv.id, serr)
          end
          done()
        end)
      end
    end
    done()
  end)
end

---Switch one conversation's route. A live wire session takes the
---per-session path (the harness records the selection in that session's
---log and resumes with it). A provisional session stores the route and the
---first query applies it (session/query#route). A runtime without
---wire-plus v0.5 degrades to a runtime-wide switch, with a notice.
---@param conv table
---@param provider string
---@param model string
---@param effort string|nil
---@param cb fun()|nil
local function switch_session_route(conv, provider, model, effort, cb)
  local rt = state.runtime
  local function unsupported()
    vim.notify(
      "ndsh: wire-plus v0.5.0 not loaded — switching runtime-wide (restart to enable per-session)",
      vim.log.levels.WARN
    )
    switch_runtime_route(provider, model, effort, cb)
  end
  if not (rt and rt.state == "ready") then
    -- No live runtime to switch on; save the pick and apply it on resume.
    set_conv_route(conv, provider, model, effort)
    persist_save()
    if cb then
      cb()
    end
    return
  end
  if not conv.wire_touched then
    if rt:supports("session/query#route") then
      set_conv_route(conv, provider, model, effort)
      persist_save()
      if cb then
        cb()
      end
      return
    end
    return unsupported()
  end
  if not rt:supports("session/set_model#session") then
    return unsupported()
  end
  if conv.resume_state ~= "live" then
    resume_conversation(conv, function()
      switch_session_route(conv, provider, model, effort, cb)
    end)
    return
  end
  rt:set_session_model(conv.id, provider, model, effort, function(err)
    if err then
      local msg = tostring(err.message or vim.inspect(err))
      if msg:find("unknown DeepSeek Harness SDK runtime method", 1, true) then
        return unsupported()
      end
      vim.notify("ndsh: model switch failed: " .. msg, vim.log.levels.ERROR)
      if cb then
        cb()
      end
      return
    end
    set_conv_route(conv, provider, model, effort)
    persist_save()
    if cb then
      cb()
    end
  end)
end

---Model picker (:NDSHModel): candidates are the active route, configured
---dsh.models entries, every connected provider's stored model, and one
---"other model…" entry per connected provider for switching to any model
---name without re-entering credentials.
---
---Without a bang the pick applies to the ACTIVE session only (wire-plus
---session/set_model with sessionId); :NDSHModel! changes the runtime
---default and every live session instead.
---@param opts { runtime_wide: boolean|nil }|nil
function M.select_model(opts)
  ensure_setup()
  local conv = state.active
  -- No open session: there is nothing per-session to target, so the pick
  -- changes the default for new sessions (the pre-per-session behavior).
  local runtime_wide = (type(opts) == "table" and opts.runtime_wide == true) or conv == nil
  local credentials = require("ndsh.credentials")
  local store = credentials.load(state.cfg.store_path)
  local routes = require("ndsh.routes")
  local route_list = routes.list(state.cfg)
  local cur = (not runtime_wide and (conv.desired or conv.route)) or {
    provider = state.cfg.dsh.provider,
    model = state.cfg.dsh.model,
  }
  local candidates, seen, by_key = {}, {}, {}
  local function add(provider, model, label)
    if not provider or not model then
      return
    end
    local key = provider .. "\0" .. model
    if seen[key] then
      return
    end
    seen[key] = true
    local item = {
      provider = provider,
      model = model,
      label = label,
      current = provider == cur.provider and model == cur.model,
    }
    by_key[key] = item
    candidates[#candidates + 1] = item
  end
  -- The route in use first, then explicit config entries. Neither claims
  -- availability: the active one is marked current, config entries are user
  -- intent.
  add(cur.provider, cur.model)
  for _, m in ipairs(state.cfg.dsh.models) do
    add(m.provider, m.model, m.label)
  end
  local pcfg_by_id = {}
  for _, pcfg in ipairs(state.cfg.providers) do
    pcfg_by_id[pcfg.id] = pcfg
  end
  local connected = {}
  for provider, entry in pairs(store) do
    if provider ~= "_current" and type(entry) == "table" then
      connected[provider] = entry
    end
  end
  -- Config order first, then any stored provider no longer in cfg.providers.
  local provider_order = {}
  for _, pcfg in ipairs(state.cfg.providers) do
    if connected[pcfg.id] then
      provider_order[#provider_order + 1] = pcfg.id
    end
  end
  local extras = {}
  for provider in pairs(connected) do
    if not pcfg_by_id[provider] then
      extras[#extras + 1] = provider
    end
  end
  table.sort(extras)
  vim.list_extend(provider_order, extras)
  -- Fallback only when the provider has no live catalog (offline/failed
  -- scan): the route's declared models and the last stored model are the
  -- best known-working set.
  local function add_fallback(provider, entry)
    local route = route_list[provider]
    if route then
      for _, m in ipairs(route.models or {}) do
        if type(m) == "table" and type(m.id) == "string" then
          add(provider, m.id, m.name)
        end
      end
    end
    if type(entry.model) == "string" then
      add(provider, entry.model)
    end
  end
  local function apply(provider, model)
    -- A model picked from discovery may not be declared on the pi-ai route
    -- yet; add it before the runtime switches to it.
    if routes.is_route(state.cfg, provider) then
      routes.ensure_model(state.cfg, provider, model)
    end
    if runtime_wide then
      switch_runtime_route(provider, model, state.cfg.dsh.reasoning_effort, function()
        vim.notify(
          ("ndsh: default route is now %s / %s — all live sessions followed"):format(provider, model),
          vim.log.levels.INFO
        )
      end)
      return
    end
    local current_effort = conv.desired_effort or conv.effort
    local effort
    if current_effort == "auto" then
      effort = nil
    elseif current_effort then
      effort = current_effort
    else
      effort = state.cfg.dsh.reasoning_effort
    end
    switch_session_route(conv, provider, model, effort, function()
      vim.notify(
        ("ndsh: %s now uses %s / %s"):format(conv.name, provider, model),
        vim.log.levels.INFO
      )
    end)
  end
  local opened = false
  local remote_models = {}
  local failed = {}
  local function finish()
    if opened then
      return
    end
    opened = true
    -- A live catalog is authoritative. If it no longer lists the active
    -- model, keep that model visible as "current (not in catalog)" rather
    -- than silently dropping the marker of the route actually in use.
    local remote = remote_models[cur.provider]
    local cur_item = by_key[cur.provider .. "\0" .. cur.model]
    if remote and cur_item and not remote[cur.model] then
      cur_item.note = "not in catalog"
    end
    if #failed > 0 then
      vim.notify(
        ("ndsh: live model list unavailable for %s — showing known models"):format(table.concat(failed, ", ")),
        vim.log.levels.WARN
      )
    end
    -- One free-text entry per connected provider, listed last: any model
    -- name, stored credentials untouched.
    for _, provider in ipairs(provider_order) do
      candidates[#candidates + 1] = { provider = provider, custom = true }
    end
    require("ndsh.ui.models").open(candidates, function(choice)
      if choice.custom then
        vim.ui.input({ prompt = ("Model (%s): "):format(choice.provider) }, function(model)
          if not model then
            return
          end
          model = model:gsub("^%s+", ""):gsub("%s+$", "")
          if model ~= "" then
            apply(choice.provider, model)
          end
        end)
        return
      end
      apply(choice.provider, choice.model)
    end)
  end
  -- Live catalogs are the source of truth for what a provider offers; the
  -- stored/route models are only a fallback when a scan fails. The picker
  -- opens once all fetches settle (or fail soft).
  local catalog = require("ndsh.provider_api")
  local pending = 0
  local looping = true
  local function maybe_finish()
    if not looping and pending == 0 then
      finish()
    end
  end
  for _, provider in ipairs(provider_order) do
    local entry = connected[provider]
    local pcfg = pcfg_by_id[provider]
    if pcfg and pcfg.models_url then
      pending = pending + 1
      catalog.fetch(pcfg, entry.env, function(models)
        if models then
          local set = {}
          for _, m in ipairs(models) do
            set[m] = true
            add(provider, m)
          end
          remote_models[provider] = set
        else
          add_fallback(provider, entry)
          failed[#failed + 1] = pcfg.label or provider
        end
        pending = pending - 1
        maybe_finish()
      end)
    else
      add_fallback(provider, entry)
    end
  end
  looping = false
  if pending == 0 then
    finish()
  else
    vim.notify("ndsh: fetching model catalogs…", vim.log.levels.INFO)
  end
end

---Reasoning effort picker (:NDSHReasoning). Without a bang the pick
---applies to the active session only; :NDSHReasoning! changes the runtime
---default and every live session. "auto" clears the override (adapter
---default).
---@param opts { runtime_wide: boolean|nil }|nil
function M.select_reasoning_effort(opts)
  ensure_setup()
  local conv = state.active
  local runtime_wide = (type(opts) == "table" and opts.runtime_wide == true) or conv == nil
  local current = runtime_wide and (state.cfg.dsh.reasoning_effort or "auto")
    or (conv.desired_effort or conv.effort or state.cfg.dsh.reasoning_effort or "auto")
  local items = {}
  for _, e in ipairs(state.cfg.dsh.reasoning_efforts) do
    items[#items + 1] = e
  end
  items[#items + 1] = "auto"
  local function apply(choice)
    local effort = choice ~= "auto" and choice or nil
    if runtime_wide then
      switch_runtime_effort(effort, function()
        vim.notify(
          ("ndsh: default reasoning effort is %s — every session follows it"):format(choice),
          vim.log.levels.INFO
        )
      end)
      return
    end
    local want = conv.desired or conv.route
    local provider = (want and want.provider) or state.cfg.dsh.provider
    local model = (want and want.model) or state.cfg.dsh.model
    switch_session_route(conv, provider, model, effort, function()
      vim.notify(
        ("ndsh: %s reasoning effort is %s"):format(conv.name, choice),
        vim.log.levels.INFO
      )
    end)
  end
  local ok, pickers = pcall(require, "telescope.pickers")
  if not ok then
    vim.ui.select(items, {
      prompt = "ndsh: reasoning effort",
      format_item = function(item)
        return item .. (item == current and "  (current)" or "")
      end,
    }, function(choice)
      if choice then
        apply(choice)
      end
    end)
    return
  end
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  pickers
    .new({}, {
      prompt_title = "ndsh reasoning effort",
      finder = finders.new_table({
        results = items,
        entry_maker = function(item)
          return {
            value = item,
            ordinal = item,
            display = item .. (item == current and "  ●" or ""),
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr)
        actions.select_default:replace(function()
          local entry = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if entry then
            apply(entry.value)
          end
        end)
        return true
      end,
    })
    :find()
end

---Live sandbox/approval preset picker (:NDSHPermission). Switches the
---ACTIVE session's permission preset through wire-plus v0.5.4; the server's
---permission/preset + sandbox/mode + approval/policy events update the
---winbar. A preset argument switches directly, without the picker.
---@param preset string|nil
function M.select_permission(preset)
  ensure_setup()
  local conv = state.active
  if not conv then
    vim.notify("ndsh: no active session", vim.log.levels.WARN)
    return
  end
  local rt = state.runtime
  if not (rt and rt.state == "ready") then
    vim.notify("ndsh: runtime not ready; use :NDSHRestart", vim.log.levels.WARN)
    return
  end
  if not rt:supports("session/set_permission") then
    vim.notify(
      "ndsh: live permission switching needs ndsh-dsh-wire-plus v0.5.4+ (restart to install)",
      vim.log.levels.WARN
    )
    return
  end
  local function apply(name)
    rt:set_permission(conv.id, name, function(err)
      if err then
        vim.notify(
          "ndsh: permission switch failed: " .. tostring(err.message or vim.inspect(err)),
          vim.log.levels.ERROR
        )
        return
      end
      vim.notify(("ndsh: %s permission → %s"):format(conv.name, name), vim.log.levels.INFO)
    end)
  end
  if preset and preset ~= "" then
    apply(preset)
    return
  end
  rt:permission_catalog(conv.id, function(catalog, err)
    if err then
      vim.notify(
        "ndsh: permission catalog failed: " .. tostring(err.message or vim.inspect(err)),
        vim.log.levels.ERROR
      )
      return
    end
    local options = catalog and catalog.options or {}
    if #options == 0 then
      vim.notify("ndsh: the runtime offers no permission presets", vim.log.levels.WARN)
      return
    end
    local current = catalog.current
    vim.ui.select(options, {
      prompt = "ndsh: permission preset",
      format_item = function(item)
        return (item.name or item.value) .. (item.value == current and "  (current)" or "")
      end,
    }, function(choice)
      if choice then
        apply(choice.value)
      end
    end)
  end)
end

---Live approval picker (:NDSHApproval, /approval). The choices combine the
---session's dsh policy with ndsh's client-side auto-approval:
---  ask   = dsh ask, auto_approve off
---  ask+  = dsh ask, auto-allow sandbox escalations, prompt the rest
---  auto  = dsh ask, auto-allow every approval
---  never = dsh never (reject every approval ask)
---The sandbox mode is untouched, so the permission preset derives as
---"custom". An argument switches directly.
---@param choice string|nil
function M.select_approval(choice)
  ensure_setup()
  local conv = state.active
  if not conv then
    vim.notify("ndsh: no active session", vim.log.levels.WARN)
    return
  end
  local rt = state.runtime
  if not (rt and rt.state == "ready") then
    vim.notify("ndsh: runtime not ready; use :NDSHRestart", vim.log.levels.WARN)
    return
  end
  if not rt:supports("session/set_approval") then
    vim.notify(
      "ndsh: live approval switching needs ndsh-dsh-wire-plus v0.5.5+ (restart to install)",
      vim.log.levels.WARN
    )
    return
  end
  local choices = {
    { value = "ask", label = "ask — prompt for every approval" },
    { value = "ask+", label = "ask+ — auto-allow sandbox escalations, prompt the rest" },
    { value = "auto", label = "auto — auto-allow every approval" },
    { value = "never", label = "never — reject every approval ask" },
  }
  local by_value = {}
  for _, item in ipairs(choices) do
    by_value[item.value] = item
  end
  local function effective()
    if conv.approval_policy == "never" then
      return "never"
    end
    if conv.approval_policy == "ask" then
      local auto = state.cfg.dsh.auto_approve
      if auto == "sandbox" then
        return "ask+"
      elseif auto == "all" then
        return "auto"
      end
      return "ask"
    end
    return nil
  end
  local function apply(name)
    if not by_value[name] then
      vim.notify("ndsh: approval must be ask, ask+ or auto or never", vim.log.levels.WARN)
      return
    end
    local target_policy = name == "never" and "never" or "ask"
    -- never leaves the ndsh auto mode as it was: dsh rejects asks before an
    -- answerer runs, so it only takes effect again after returning to ask.
    local target_auto = name == "never" and state.cfg.dsh.auto_approve or ({
      ask = "off",
      ["ask+"] = "sandbox",
      auto = "all",
    })[name]
    local previous_auto = state.cfg.dsh.auto_approve
    state.cfg.dsh.auto_approve = target_auto
    conv:refresh_chrome()
    if conv.approval_policy == target_policy then
      vim.notify(("ndsh: %s approval → %s"):format(conv.name, name), vim.log.levels.INFO)
      return
    end
    rt:set_approval(conv.id, target_policy, function(err)
      if err then
        state.cfg.dsh.auto_approve = previous_auto
        conv:refresh_chrome()
        vim.notify(
          "ndsh: approval switch failed: " .. tostring(err.message or vim.inspect(err)),
          vim.log.levels.ERROR
        )
        return
      end
      vim.notify(("ndsh: %s approval → %s"):format(conv.name, name), vim.log.levels.INFO)
    end)
  end
  if choice and choice ~= "" then
    apply(choice)
    return
  end
  local current = effective()
  vim.ui.select(choices, {
    prompt = "ndsh: approval policy",
    format_item = function(item)
      return item.label .. (item.value == current and "  (current)" or "")
    end,
  }, function(picked)
    if picked then
      apply(picked.value)
    end
  end)
end

---Print and yank the current process's log file path (:NDSHLogPath).
function M.log_path()
  local file = require("ndsh.log").current_file()
  if not file then
    vim.notify("ndsh: logging is off (log.level = 'off')", vim.log.levels.WARN)
    return
  end
  vim.fn.setreg('"', file)
  vim.notify("ndsh: log file yanked: " .. file, vim.log.levels.INFO)
end

---Show the client log (this process) with the runtime's captured stderr
---appended, in a scratch split. With a session name or id, only lines
---mentioning it are shown. The file path is the bug-report artifact.
---@param session_filter string|nil session name or id
function M.show_logs(session_filter)
  local log = require("ndsh.log")
  -- The file writer batches lines; flush the tail so :NDSHLog shows the
  -- events that just happened, not the last timer tick. (The batching patch
  -- is optional; older log modules have no flush.)
  if log.flush then
    log.flush()
  end
  local lines = {}
  local file = log.current_file()
  if file and vim.fn.filereadable(file) == 1 then
    vim.list_extend(lines, vim.fn.readfile(file))
  end
  if session_filter and session_filter ~= "" then
    -- Match the filter as typed, plus the session's id when it names a
    -- known conversation (log lines carry the id everywhere).
    local id
    for _, conv in ipairs(state.conversations) do
      if conv.name == session_filter then
        id = conv.id
        break
      end
    end
    local filtered = {}
    for _, line in ipairs(lines) do
      if line:find(session_filter, 1, true) or (id and line:find(id, 1, true)) then
        filtered[#filtered + 1] = line
      end
    end
    lines = filtered
  else
    local rlines = state.runtime and state.runtime:logs() or {}
    if #rlines > 0 then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "── runtime stderr (live ring buffer) ──"
      vim.list_extend(lines, rlines)
    end
  end
  if #lines == 0 then
    lines = { session_filter and ("(no log lines for " .. session_filter .. ")") or "(no logs yet)" }
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.cmd("botright 15split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.keymap.set("n", "q", function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_hide(win)
    end
  end, { buffer = buf, desc = "Close ndsh log" })
end

---Restore hook for a closed takeover with nothing contentful to restore.
---@param survivor integer
function M._restore_hook(survivor)
  local restore = state.cfg.restore
  if type(restore) == "function" then
    pcall(restore, survivor)
    return
  end
  if restore ~= "dashboard" then
    return
  end
  local ok, dash = pcall(require, "config.dashboard")
  if ok and type(dash.open) == "function" then
    if pcall(vim.api.nvim_win_call, survivor, dash.open) then
      return
    end
  end
  for _, cmd in ipairs({ "Dashboard", "Alpha" }) do
    if vim.fn.exists(":" .. cmd) == 2 then
      if pcall(vim.api.nvim_win_call, survivor, function()
        vim.cmd(cmd)
      end) then
        return
      end
    end
  end
  local ok_snacks, snacks = pcall(require, "snacks")
  if ok_snacks and snacks.dashboard and type(snacks.dashboard.open) == "function" then
    pcall(snacks.dashboard.open)
  end
end

---Run the scripted demo session through the real rendering path.
function M.demo()
  require("ndsh.dev").run()
end

return M
