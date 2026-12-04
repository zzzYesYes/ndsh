--- One conversation: a wire session id, a display name, its transcript and
--- input buffers, the panel windows showing them, and the per-conversation
--- chrome state (status, route, context usage). Everything window-related is
--- per-conversation; the registry in init.lua owns the set.
local chat = require("ndsh.ui.chat")
local chrome = require("ndsh.ui.chrome")
local input = require("ndsh.ui.input")
local layout = require("ndsh.ui.layout")
local projection = require("ndsh.projection")

local M = {}
M.__index = M

---Format a token count compactly: 1234 → "1.2k", 1234567 → "1.2M".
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

---Connection state to winbar text outside the ready state.
local CONN_LABEL = {
  starting = "connecting…",
  error = "error (:NDSHRestart)",
  stopped = "stopped",
}

---Compact labels for the session's enforcement knobs.
local SANDBOX_LABEL = {
  ["read-only"] = "ro",
  ["workspace-write"] = "ww",
  ["danger-full-access"] = "full",
}
local APPROVAL_LABEL = { ask = "ask", never = "never" }

---Winbar suffix for the session's sandbox mode + approval policy, e.g.
---"ww·ask". ndsh's auto-approval is folded in: "ask+" means escalation asks
---are auto-allowed, "auto" means every approval is. Empty when the runtime
---has not reported either knob (stock runtimes).
---@param conv table
---@return string|nil
local function enforcement_label(conv)
  local sandbox = SANDBOX_LABEL[conv.sandbox_mode]
  local approval = APPROVAL_LABEL[conv.approval_policy]
  if not sandbox and not approval then
    return nil
  end
  local auto = conv.cfg and conv.cfg.dsh and conv.cfg.dsh.auto_approve or "off"
  if approval == "ask" and auto == "sandbox" then
    approval = "ask+"
  elseif approval == "ask" and auto == "all" then
    approval = "auto"
  end
  local text = sandbox and approval and (sandbox .. "·" .. approval) or (sandbox or approval)
  if conv.sandbox_mode == "danger-full-access" or conv.approval_policy == "never" then
    return "%#NDSHSandboxWarn#" .. text .. "%*"
  end
  return text
end

---@class NdsConvHooks
---@field on_send fun(conv: table, text: string) send path for typed input
---@field should_quit fun(): boolean close() exits nvim instead of restoring
---@field restore fun(survivor: integer, prev_buf: integer|nil) restore a closed takeover
---@field conn_state fun(): string runtime connection state
---@field spinner_frame fun(): string current animation frame
---@field status_changed fun() called whenever a conversation's status flips
---@field cwd_changed fun(conv: table)|nil the agent moved the session dir

---@param cfg table resolved ndsh config
---@param spec { id: string, name: string }
---@param hooks NdsConvHooks
function M.new(cfg, spec, hooks)
  local conv = setmetatable({
    cfg = cfg,
    hooks = hooks,
    id = spec.id,
    name = spec.name,
    chat_buf = nil, ---@type integer|nil
    input_buf = nil, ---@type integer|nil
    chat_win = nil, ---@type integer|nil
    input_win = nil, ---@type integer|nil
    takeover = false,
    closing = false, -- guard: our own hides must not retrigger panel teardown
    prev_buf = nil, ---@type integer|nil
    prev_contentful = false,
    status = "idle", ---@type "idle"|"running"
    plan_active = nil, ---@type boolean|nil nil until the first plan/mode event
    sandbox_mode = nil, ---@type string|nil last sandbox/mode event ("read-only"|"workspace-write"|"danger-full-access")
    approval_policy = nil, ---@type string|nil last approval/policy event ("ask"|"never")
    pending_tools = {}, ---@type table<string, { name: string, summary: string, arguments: string|nil }> open tool calls by callId
    route = nil, ---@type { provider: string, model: string }|nil observed wire route
    effort = nil, ---@type string|nil observed effort; "auto" = adapter default
    ---User-selected route to re-assert on resume. Kept separate from the
    ---observed route: a stock resume re-selects the initialize route, and
    ---its model/selection event must not overwrite the recorded choice.
    desired = nil, ---@type { provider: string, model: string }|nil
    desired_effort = nil, ---@type string|nil
    context = { used = nil, window = nil }, ---@type { used: integer|nil, window: integer|nil }
    ---Billed token totals seen by this client (input re-bills the prompt
    ---every request; output is additive). Session usage for /usage.
    tokens = { input = 0, output = 0, cached = 0 }, ---@type { input: integer, output: integer, cached: integer }
    unread = false,
    ---Follow state for streaming output. tail_line is the chat buffer's
    ---line count as of the last applied event batch (nil = following, the
    ---initial state); a batch pins the view only while the cursor sits at
    ---that line. pending_new drives the "↓ new" winbar marker shown while
    ---disengaged.
    tail_line = nil, ---@type integer|nil
    pending_new = false,
    branch = nil, ---@type string|nil current git branch for cwd
    branch_cwd = nil, ---@type string|nil directory the branch lookup belongs to
    branch_at = nil, ---@type integer|nil os.time of the last lookup
  }, M)
  conv:ensure_buffers()
  return conv
end

function M:ensure_buffers()
  if not (self.chat_buf and vim.api.nvim_buf_is_valid(self.chat_buf)) then
    self.chat_buf = chat.create(self.cfg.keys, self.id, self.cfg.markdown_highlight)
  end
  if not (self.input_buf and vim.api.nvim_buf_is_valid(self.input_buf)) then
    self.input_buf = input.create(self.cfg, function(text)
      self.hooks.on_send(self, text)
    end, self.id)
  end
end

---@return boolean
function M:is_open()
  return self.chat_win ~= nil and vim.api.nvim_win_is_valid(self.chat_win)
end

---Hide panel windows without retriggering the WinClosed teardown.
local function hide_guarded(self, wins)
  self.closing = true
  layout.hide(wins)
  -- WinClosed handlers are scheduled, so the guard lifts after they run.
  vim.schedule(function()
    self.closing = false
  end)
end

---Panel windows are reserved: opening a file while focused in one (e.g. a
---picker's :edit) must not displace the panel. The incoming buffer is
---relocated to a fresh tabpage and the panel buffer is restored, so the
---file still opens — just never inside the panel. A deleted panel buffer
---tears the panel down and it is rebuilt on the next open.
local function guard_panel_buffers(self)
  if self.closing or not self.chat_win then
    return
  end
  if not (self.chat_buf and vim.api.nvim_buf_is_valid(self.chat_buf))
    or not (self.input_buf and vim.api.nvim_buf_is_valid(self.input_buf))
  then
    vim.notify("ndsh: a panel buffer was deleted; closing the panel", vim.log.levels.WARN)
    self:close()
    return
  end
  local relocated = {}
  if vim.api.nvim_win_is_valid(self.chat_win)
    and vim.api.nvim_win_get_buf(self.chat_win) ~= self.chat_buf
  then
    relocated[#relocated + 1] = vim.api.nvim_win_get_buf(self.chat_win)
    vim.api.nvim_win_set_buf(self.chat_win, self.chat_buf)
  end
  if vim.api.nvim_win_is_valid(self.input_win)
    and vim.api.nvim_win_get_buf(self.input_win) ~= self.input_buf
  then
    relocated[#relocated + 1] = vim.api.nvim_win_get_buf(self.input_win)
    vim.api.nvim_win_set_buf(self.input_win, self.input_buf)
  end
  for _, buf in ipairs(relocated) do
    if vim.api.nvim_buf_is_valid(buf) then
      -- Third-party autocmds fire when the buffer enters the new tab's
      -- window; their errors must not abort the relocation loop. tabnew's
      -- fresh listed scratch buffer is deleted so it cannot leak into
      -- buffer lists (barbar would show it as "buffer N").
      local ok = pcall(function()
        vim.cmd("tabnew")
        local scratch = vim.api.nvim_get_current_buf()
        vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), buf)
        vim.api.nvim_buf_delete(scratch, { force = true })
      end)
      if ok then
        vim.notify("ndsh: opened in a new tab (panel windows are reserved)", vim.log.levels.INFO)
      end
    end
  end
end

---The panel is one unit: when the user closes either window by hand (:q,
---<C-w>c, ...), tear the whole panel down. Buffers are kept.
function M:watch_windows()
  local group = vim.api.nvim_create_augroup("ndsh_panel_" .. self.id:gsub("%W", "_"), { clear = true })
  for _, win in ipairs({ self.chat_win, self.input_win }) do
    vim.api.nvim_create_autocmd("WinClosed", {
      group = group,
      pattern = tostring(win),
      callback = function()
        vim.schedule(function()
          -- Scheduled delivery is not ordered against other scheduled work:
          -- a hide's guard-lift can run before a stale handler from an
          -- earlier close. Only tear down when the closed window is still
          -- one of the CURRENT panel windows (close()/hide() nil or replace
          -- them, so a stale event no longer matches).
          if self.closing then
            return
          end
          if self.chat_win ~= win and self.input_win ~= win then
            return
          end
          self:close()
        end)
      end,
    })
  end
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function()
      vim.schedule(function()
        guard_panel_buffers(self)
      end)
    end,
  })
  -- Repaint chrome whenever a panel window is entered: external plugins
  -- that redraw window decorations cannot permanently clobber it.
  vim.api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      if not self.closing then
        self:refresh_chrome()
        self:refresh_branch()
        self:mark_read()
      end
    end,
  })
  -- Leaving the transcript pane means "done reading": resume following so
  -- the stream flows while the user works elsewhere. Floats don't count —
  -- a picker opened over the pane (message scan, plan review, sessions) is
  -- not leaving. Pinning immediately (not lazy re-arm) keeps a mouse-wheel
  -- scroll between leave and the next batch from being yanked back.
  -- WinLeave patterns match buffer names, not window ids, so identity is
  -- checked by id inside the callback: at WinLeave time the current window
  -- IS the one being left. The scheduled continuation also requires the
  -- registered window to still BE the panel's chat window — window
  -- management during a later open() leaves the chat buffer's window and
  -- would otherwise pin the fresh panel when the stale callback runs.
  local chat_win = self.chat_win
  vim.api.nvim_create_autocmd("WinLeave", {
    group = group,
    callback = function()
      if vim.api.nvim_get_current_win() ~= chat_win then
        return
      end
      vim.schedule(function()
        if self.closing or not self:is_open() or self.chat_win ~= chat_win then
          return
        end
        local cur = vim.api.nvim_get_current_win()
        if cur == chat_win then
          return -- already back in the pane; position decides follow
        end
        if vim.api.nvim_win_get_config(cur).relative ~= "" then
          return -- left for a float (picker); keep the reading position
        end
        self:follow_tail()
      end)
    end,
  })
  -- Resizing changes how much cwd/branch fits in the winbar.
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = group,
    callback = function()
      if not self.closing then
        self:refresh_chrome()
      end
    end,
  })
  -- Returning to the editor is the moment an external checkout becomes
  -- visible; the lookup is TTL-gated and async.
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      if not self.closing then
        self:refresh_chrome()
        self:refresh_branch()
      end
    end,
  })
end

---Open the panel windows in the current tab (docked or takeover layout).
function M:open()
  self:ensure_buffers()
  if self:is_open() then
    if vim.api.nvim_win_get_tabpage(self.chat_win) ~= vim.api.nvim_get_current_tabpage() then
      -- Open in another tab: move the panel here instead of duplicating it.
      hide_guarded(self, { chat = self.chat_win, input = self.input_win })
    else
      return
    end
  end
  if not self:is_open() then
    local wins = layout.show(self.cfg, self.chat_buf, self.input_buf)
    self.chat_win = wins.chat
    self.input_win = wins.input
    self.takeover = wins.takeover
    self.prev_buf = wins.prev_buf
    self.prev_contentful = wins.prev_contentful or false
    chat.flush_deferred(self.chat_buf)
    self:refresh_chrome()
    self:refresh_branch()
    local commands = require("ndsh.commands")
    input.highlight_commands(self.input_win, commands.names(), commands.wire_names())
    self:watch_windows()
    -- A fresh window starts at line 1; opening a conversation engages with
    -- its newest content (messenger convention) and re-arms follow.
    self:follow_tail()
  end
  self:mark_read()
end

---Hide the panel windows, keeping buffers and registration. Unlike
---close(), no restore semantics: used when swapping visible conversations.
function M:hide()
  if not self:is_open() then
    return
  end
  hide_guarded(self, { chat = self.chat_win, input = self.input_win })
  self.chat_win = nil
  self.input_win = nil
  self.takeover = false
  self.prev_buf = nil
  self.prev_contentful = false
end

function M:close()
  local chat_valid = self.chat_win ~= nil and vim.api.nvim_win_is_valid(self.chat_win)
  local input_valid = self.input_win ~= nil and vim.api.nvim_win_is_valid(self.input_win)
  if not chat_valid and not input_valid then
    self.chat_win, self.input_win = nil, nil
    self.takeover = false
    self.prev_buf, self.prev_contentful = nil, false
    return
  end
  -- Only the panel is left in the only tab and the registry has nothing
  -- else: closing exits Neovim like :q on the last file window, unless the
  -- takeover replaced content worth restoring.
  if self.hooks.should_quit() then
    if pcall(vim.cmd, "quitall") then
      return
    end
  end
  self.closing = true
  local survivor = layout.hide({
    chat = chat_valid and self.chat_win or nil,
    input = input_valid and self.input_win or nil,
  })
  self.chat_win = nil
  self.input_win = nil
  self.takeover = false
  if survivor and vim.api.nvim_win_is_valid(survivor) then
    self.hooks.restore(survivor, self.prev_contentful and self.prev_buf or nil)
  end
  self.prev_buf = nil
  self.prev_contentful = false
  -- WinClosed handlers are scheduled, so the guard lifts after they run.
  vim.schedule(function()
    self.closing = false
  end)
end

function M:focus_input()
  if self.input_win and vim.api.nvim_win_is_valid(self.input_win) then
    vim.fn.win_gotoid(self.input_win)
    vim.cmd("startinsert")
  end
end

---How long chrome may reuse a resolved branch before looking again. The
---lookup itself is async and cached; this bounds staleness after an external
---checkout.
local BRANCH_TTL_SECONDS = 5

---Resolve the git branch of the session's working directory for the winbar.
---Called from open/WinEnter/FocusGained and /cwd, never from refresh_chrome:
---the spinner repaints chrome every 120 ms.
---@param force boolean|nil bypass the TTL (e.g. after /cwd)
function M:refresh_branch(force)
  if not self:is_open() then
    return
  end
  local cwd = self.cwd or vim.uv.cwd()
  if not cwd then
    return
  end
  local now = os.time()
  if
    not force
    and self.branch_cwd == cwd
    and self.branch_at
    and now - self.branch_at < BRANCH_TTL_SECONDS
  then
    return
  end
  self.branch_cwd = cwd
  self.branch_at = now
  require("ndsh.git").branch(cwd, function(branch)
    if self.branch_cwd ~= cwd then
      return
    end
    if self.branch ~= branch then
      self.branch = branch
      self:refresh_chrome()
    end
  end, force)
end

---Refresh the conversation's winbars. The transcript pane carries the session
---name on the left and the session's cwd + git branch right-aligned; the
---input pane carries status and model on the left and effort/plan/context on
---the right. Long values are shortened to the window width by ui/chrome.
function M:refresh_chrome()
  if self.chat_win and vim.api.nvim_win_is_valid(self.chat_win) then
    local cwd = self.cwd or vim.uv.cwd()
    cwd = cwd and vim.fn.fnamemodify(cwd, ":~") or ""
    vim.api.nvim_set_option_value("winbar", chrome.transcript_winbar({
      width = vim.api.nvim_win_get_width(self.chat_win),
      name = self.name,
      unread = self.unread,
      pending = self.pending_new,
      cwd = cwd,
      branch = self.branch,
    }), { win = self.chat_win })
  end
  if self.input_win and vim.api.nvim_win_is_valid(self.input_win) then
    local conn = self.hooks.conn_state()
    local status = conn == "ready" and self.status or (CONN_LABEL[conn] or conn)
    if status == "running" then
      -- Animated frame cycles while the session works.
      status = self.hooks.spinner_frame()
    end
    local model = self.route and self.route.model or self.cfg.dsh.model
    -- Reasoning effort sits next to the model on the left; the recorded
    -- per-session selection wins, and "auto" is an explicit adapter default.
    -- Unknown (never recorded) falls back to the configured route.
    local effort = self.effort or self.cfg.dsh.reasoning_effort or "auto"
    local right_parts = {}
    -- "plan" always shown: highlighted when plan mode is on, greyed out
    -- when off (build is the default).
    right_parts[#right_parts + 1] = self.plan_active and "%#NDSHModePlanActive#plan%*" or "%#NDSHModePlanInactive#plan%*"
    local enforcement = enforcement_label(self)
    if enforcement then
      right_parts[#right_parts + 1] = enforcement
    end
    if self.context.used then
      local ctx = fmt_tokens(self.context.used)
      if self.context.window then
        -- winbar is statusline syntax: a literal % must be doubled.
        ctx = ctx .. ("/%s · %d%%%%"):format(
          fmt_tokens(self.context.window),
          math.floor(self.context.used / self.context.window * 100 + 0.5)
        )
      end
      right_parts[#right_parts + 1] = ctx
    end
    local right = table.concat(right_parts, " · ")
    input.set_status(
      self.input_win,
      ("%s · %s · %s%s"):format(status, model, effort, right ~= "" and "%= " .. right .. " " or "")
    )
  end
end

function M:mark_unread()
  if not self:is_open() then
    self.unread = true
  end
  self:refresh_chrome()
end

function M:mark_read()
  if self.unread then
    self.unread = false
    self:refresh_chrome()
  end
end

function M:set_status(status)
  self.status = status
  self:refresh_chrome()
  self.hooks.status_changed()
end

function M:rename(name)
  self.name = name
  self:refresh_chrome()
end

---Apply one projected writer operation.
---@param op table
function M:apply_op(op)
  local buf = self.chat_buf
  if op.op == "begin_message" then
    chat.begin_message(buf, op.role)
  elseif op.op == "append" then
    chat.append(buf, op.text)
  elseif op.op == "end_message" then
    chat.end_message(buf)
  elseif op.op == "tool_begin" then
    self.pending_tools[op.id] = { name = op.name, summary = op.summary, arguments = op.arguments }
    chat.tool_begin(buf, op.id, op.name, op.summary)
  elseif op.op == "tool_end" then
    self.pending_tools[op.id] = nil
    chat.tool_end(buf, op.id, op.ok, op.output)
  elseif op.op == "reasoning" then
    chat.reasoning(buf, op.text)
  elseif op.op == "error" then
    chat.error(buf, op.text)
  elseif op.op == "notice" then
    chat.notice(buf, op.text)
  elseif op.op == "status" then
    if self.replaying then
      -- No spinner timer / winbar churn for every historical status flip.
      self.status = op.text
    else
      self:set_status(op.text)
    end
  elseif op.op == "mode" then
    self.plan_active = op.active
    if not self.replaying then
      self:refresh_chrome()
    end
  elseif op.op == "sandbox" then
    if self.sandbox_mode ~= op.mode then
      self.sandbox_mode = op.mode
      if not self.replaying then
        self:refresh_chrome()
      end
    end
  elseif op.op == "approval" then
    if self.approval_policy ~= op.policy then
      self.approval_policy = op.policy
      if not self.replaying then
        self:refresh_chrome()
      end
    end
  elseif op.op == "cwd" then
    -- The wire session moved (working_directory tool). Replay adopts the
    -- logged directory so a resume does not re-assert a stale one; a live
    -- move repaints chrome and lets the registry re-grant the sandbox root.
    if self.cwd ~= op.path then
      self.cwd = op.path
      self.branch_cwd = nil
      self.branch = nil
      if not self.replaying then
        self:refresh_branch(true)
        self:refresh_chrome()
        if self.hooks.cwd_changed then
          self.hooks.cwd_changed(self)
        end
      end
    end
  elseif op.op == "usage" then
    -- The meter tracks the full prompt (cached + uncached), so it grows
    -- with the conversation instead of dropping on a prefix-cache hit.
    local used = op.prompt or op.input
    if used then
      self.context.used = used
    end
    if op.input then
      self.tokens.input = self.tokens.input + op.input
    end
    if op.cached then
      self.tokens.cached = (self.tokens.cached or 0) + op.cached
    end
    if op.output then
      self.tokens.output = self.tokens.output + op.output
    end
    if not self.replaying then
      self:refresh_chrome()
    end
  elseif op.op == "route" then
    self.route = { provider = op.provider, model = op.model }
    if op.effort_set then
      -- nil means the adapter default; keep it distinguishable from
      -- "never recorded" so the configured effort does not leak back in.
      self.effort = op.effort or "auto"
    end
    self.context.window = op.window or self.context.window
    if not self.replaying then
      self:refresh_chrome()
    end
  end
end

---Events that close a tool block region: a new step's assistant message, a
---new prompt's admitted user message, or the end of the turn. Unprojected
---events (session-log snapshots, model/selection) can land mid-step, so they
---must not flush.
local TOOL_BOUNDARY = {
  ["assistant/message"] = true,
  ["user/message"] = true,
  ["turn/end"] = true,
}

---Feed one session event through projection and apply the resulting ops.
---@param event table
---@param replay boolean|nil true when rebuilding from wire history
---@param defer_scroll boolean|nil true from the event drain: the caller
---   follows the tail once per batch via after_events(), not per event
function M:apply_event(event, replay, defer_scroll)
  self.replaying = replay or nil
  local ops = projection.project(event, replay)
  if TOOL_BOUNDARY[event.type] then
    -- Flush tool output still buffered behind an unresolved sibling, and
    -- forget unresolved blocks. Without this, one missing result (an
    -- interrupted turn) would stall every later tool block.
    chat.tool_flush(self.chat_buf, true)
  end
  for _, op in ipairs(ops) do
    self:apply_op(op)
  end
  if replay then
    -- Replay is one synchronous batch; scroll and chrome refresh once at the
    -- end (see the resume callback), not after every historical event.
    self.replaying = nil
    return
  end
  if not defer_scroll then
    self:after_events()
  end
end

---Follow the newest output once per event batch. Follow is positional: the
---batch pins the view only while the cursor still sits at the bottom of the
---pre-batch content (tail_line). Scrolling up disengages at the next batch
---and raises the "↓ new" marker; returning to the bottom re-engages. A
---closed panel takes the unread path instead.
function M:after_events()
  if not self:is_open() then
    self:mark_unread()
    return
  end
  local n = vim.api.nvim_buf_line_count(self.chat_buf)
  local cursor = vim.api.nvim_win_get_cursor(self.chat_win)[1]
  if self.tail_line == nil or cursor >= self.tail_line then
    vim.api.nvim_win_set_cursor(self.chat_win, { n, 0 })
    if self.pending_new then
      self.pending_new = false
      self:refresh_chrome()
    end
  elseif not self.pending_new then
    self.pending_new = true
    self:refresh_chrome()
  end
  self.tail_line = n
end

---Pin the view to the tail and (re)engage follow: sending a prompt, opening
---the panel and leaving the transcript pane are all explicit engagement
---with the newest content.
function M:follow_tail()
  if not self:is_open() then
    return
  end
  local n = vim.api.nvim_buf_line_count(self.chat_buf)
  vim.api.nvim_win_set_cursor(self.chat_win, { n, 0 })
  self.tail_line = n
  if self.pending_new then
    self.pending_new = false
    self:refresh_chrome()
  end
end

---Disengage follow at the current position: explicit mid-buffer jumps
---(message scan, transcript grep) must not be yanked to the tail by the
---next streamed batch.
function M:unfollow()
  if self.chat_buf and vim.api.nvim_buf_is_valid(self.chat_buf) then
    self.tail_line = vim.api.nvim_buf_line_count(self.chat_buf)
  end
end

---Echo user input locally, so the "You" line never depends on admission.
---Sending is explicit engagement with the newest content: re-engage follow.
---@param text string
function M:echo_user(text)
  self:apply_op({ op = "begin_message", role = "user" })
  self:apply_op({ op = "append", text = text })
  self:apply_op({ op = "end_message" })
  self:follow_tail()
end

return M
