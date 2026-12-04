--- Runtime layer: owns the dsh process, the initialize handshake, and the
--- wire demux. Knows nothing about conversations or UI: every session event
--- is routed to callbacks by the session id embedded in the notification.
local Job = require("ndsh.job")
local Protocol = require("ndsh.protocol")
local log = require("ndsh.log")

local M = {}
M.__index = M

---Environment entries derived from the resolved dsh config. `dsh.permission`
---maps to dsh's DSH_PERMISSION_MODE (the sdk profile reads it to pick the
---sandbox mode and the matching approval policy); an explicit dsh.env entry
---wins so a shell-provided mode can always override the ndsh default.
---@param cfg table resolved ndsh config
---@return table<string, string>
function M._permission_env(cfg)
  local dsh = cfg and cfg.dsh or {}
  if dsh.permission and (dsh.env or {}).DSH_PERMISSION_MODE == nil then
    return { DSH_PERMISSION_MODE = dsh.permission }
  end
  return {}
end

---Resolve the runtime argv: explicit dsh.cmd, an installed dsh, the managed
---bootstrap runtime (:NDSHInstallRuntime), or the source checkout used for
---development.
---@param cfg table
---@return string[]|nil cmd, string|nil err
function M.resolve_cmd(cfg)
  if cfg.dsh.cmd then
    return cfg.dsh.cmd
  end
  if vim.fn.exepath("dsh") ~= "" then
    return { "dsh", "--profile", cfg.dsh.profile }
  end
  local managed = require("ndsh.bootstrap").runtime_cmd(cfg)
  if managed then
    return managed
  end
  local checkout = vim.fn.expand("~/workspace/deepseek-harness")
  if vim.fn.isdirectory(checkout) == 1 then
    local pnpm = vim.fn.exepath("pnpm")
    if pnpm == "" then
      -- Common standalone install location outside PATH.
      local candidate = vim.fn.expand("~/.local/share/pnpm/bin/pnpm")
      if vim.fn.executable(candidate) == 1 then
        pnpm = candidate
      end
    end
    if pnpm ~= "" then
      return { pnpm, "-C", checkout, "dsh", "--profile", cfg.dsh.profile }
    end
  end
  return nil, "no dsh executable found; set dsh.cmd in setup() or run :NDSHInstallRuntime"
end

---@class NdsRuntimeCallbacks
---@field on_event fun(session_id: string, event: table) session-log event
---@field on_status fun(session_id: string, status: string) "running"|"idle"
---@field on_state fun(state: string) "starting"|"ready"|"error"|"stopped"
---@field on_notify fun(msg: string, level: integer)
---@field on_approval fun(params: table, respond: fun(result: any|nil, err: table|nil))
---@field on_user_question fun(params: table, respond: fun(result: any|nil, err: table|nil))

---@param cfg table resolved ndsh config
---@param cb NdsRuntimeCallbacks
function M.new(cfg, cb)
  return setmetatable({
    cfg = cfg,
    cb = cb,
    state = "stopped",
    queue = {}, ---@type { session_id: string, text: string, route: table|nil }[] prompts before ready
    resume_queue = {}, ---@type { session_id: string, cb: function }[] resumes before ready
    log = {}, ---@type string[] stderr ring buffer for :NDSHLog
    job = nil,
    protocol = nil,
    caps = nil, ---@type { version: string, features: string[] }|nil wire-plus capability marker
  }, M)
end

local function set_state(self, state)
  if self.state ~= state then
    log.info("runtime:", self.state, "->", state)
  end
  self.state = state
  self.cb.on_state(state)
end

function M:_on_exit(code)
  if self.protocol then
    self.protocol:fail_all({ code = -32000, message = "runtime exited (code " .. tostring(code) .. ")" })
  end
  set_state(self, "error")
  self.cb.on_notify("ndsh: runtime exited (code " .. tostring(code) .. "); :NDSHRestart to respawn", vim.log.levels.ERROR)
end

function M:_notification(method, params)
  if method == "session.event" then
    if params and params.sessionId then
      self.cb.on_event(params.sessionId, params.event)
    end
  elseif method == "session.status" then
    if params and params.sessionId then
      self.cb.on_status(params.sessionId, params.status)
    end
  end
end

function M:_request(method, params, respond)
  if method == "approval/request" then
    self.cb.on_approval(params, respond)
  elseif method == "user-question/ask" then
    self.cb.on_user_question(params, respond)
  else
    respond(nil, { code = -32601, message = "ndsh: unsupported server request " .. method })
  end
end

function M:start()
  if self.state == "starting" or self.state == "ready" then
    return
  end
  local cmd, err = M.resolve_cmd(self.cfg)
  if not cmd then
    set_state(self, "error")
    self.cb.on_notify("ndsh: " .. err, vim.log.levels.ERROR)
    return
  end
  -- Wire extensions (session/cancel, session/history): install + mount
  -- ndsh-dsh-wire-plus in the background when the managed bootstrap runtime
  -- is in use; a no-op once installed, an upgrade when the pin moves.
  if cmd[1]:find("ndsh/bootstrap", 1, true) then
    local cfg = self.cfg
    vim.schedule(function()
      require("ndsh.wire_plus").ensure(cfg, function(ok, werr)
        if not ok then
          self.cb.on_notify("ndsh: wire-plus setup skipped: " .. tostring(werr), vim.log.levels.WARN)
        end
      end)
    end)
  end
  -- Generation guard: callbacks from a previous (killed) process must not
  -- touch the new protocol or state. stop() invalidates the generation.
  self.gen = (self.gen or 0) + 1
  local gen = self.gen
  self.caps = nil
  set_state(self, "starting")
  -- Every stored provider key rides the process environment: per-session
  -- switching can move a session to another provider after initialize, and
  -- dsh's adapters read their key from the process. Static dsh.env entries
  -- merge underneath, and the initialize provider's own entry wins any
  -- shared variable name.
  local credentials = require("ndsh.credentials")
  local env = vim.tbl_extend("force", M._permission_env(self.cfg), self.cfg.dsh.env or {})
  env = vim.tbl_extend("force", env, credentials.env_all(self.cfg.store_path))
  env = vim.tbl_extend("force", env, credentials.env_for(self.cfg.dsh.provider, self.cfg.store_path))
  local ok, job_or_err = pcall(Job.spawn, cmd, {
    env = next(env) and env or nil,
    on_frame = function(line)
      if self.gen == gen and self.protocol then
        self.protocol:handle_line(line)
      end
    end,
    on_stderr = function(line)
      -- Runtime logs are noisy by nature (boot warnings, provider traces);
      -- keep a ring buffer for :NDSHLog instead of notifying every line.
      self.log[#self.log + 1] = line
      if #self.log > 200 then
        table.remove(self.log, 1)
      end
      log.debug("runtime stderr:", line)
    end,
    on_exit = function(code)
      if self.gen ~= gen then
        return
      end
      self:_on_exit(code)
    end,
  })
  if not ok then
    set_state(self, "error")
    self.cb.on_notify(tostring(job_or_err), vim.log.levels.ERROR)
    return
  end
  self.job = job_or_err
  self.protocol = Protocol.new({
    send = function(line)
      self.job:send(line)
    end,
  }, {
    on_notification = function(method, params)
      self:_notification(method, params)
    end,
    on_request = function(method, params, respond)
      self:_request(method, params, respond)
    end,
  })
  local init = {
    cwd = vim.uv.cwd(),
    provider = self.cfg.dsh.provider,
    model = self.cfg.dsh.model,
    approvalRequests = self.cfg.dsh.approval,
    capabilities = { userQuestions = self.cfg.dsh.user_questions },
  }
  if self.cfg.dsh.reasoning_effort then
    init.reasoningEffort = self.cfg.dsh.reasoning_effort
  end
  if self.cfg.dsh.max_tokens then
    init.maxTokens = self.cfg.dsh.max_tokens
  end
  self.protocol:request("initialize", init, function(result, init_err)
    if init_err then
      if self.state == "stopped" then
        return -- rejected by an intentional stop during shutdown; not a failure
      end
      set_state(self, "error")
      self.cb.on_notify("ndsh: initialize failed: " .. vim.inspect(init_err), vim.log.levels.ERROR)
      return
    end
    if type(result) == "table" and type(result.ndshWirePlus) == "table" then
      self.caps = result.ndshWirePlus
      log.info("wire-plus", { version = self.caps.version, features = self.caps.features })
    end
    set_state(self, "ready")
    local queue = self.queue
    self.queue = {}
    for _, item in ipairs(queue) do
      self:send(item.session_id, item.text, item.route)
    end
    local resumes = self.resume_queue
    self.resume_queue = {}
    for _, item in ipairs(resumes) do
      self:resume(item.session_id, item.cb)
    end
  end)
end

---Whether the running wire-plus advertises an extension feature. Stock
---runtimes (and older wire-plus versions) return false.
---@param feature string
---@return boolean
function M:supports(feature)
  if type(self.caps) ~= "table" or type(self.caps.features) ~= "table" then
    return false
  end
  return vim.tbl_contains(self.caps.features, feature)
end

---Queue or send one user prompt on one wire session. `route` ({provider,
---model, effort?}) rides the query when wire-plus supports per-session
---routes, so the first step already uses the conversation's route; stock
---runtimes ignore it and use the initialize route.
---@param session_id string
---@param text string
---@param route table|nil
function M:send(session_id, text, route)
  if self.state == "error" or self.state == "stopped" then
    self.cb.on_notify("ndsh: runtime not running; use :NDSHRestart", vim.log.levels.WARN)
    return
  end
  if self.state ~= "ready" then
    self.queue[#self.queue + 1] = { session_id = session_id, text = text, route = route }
    return
  end
  local params = {
    sessionId = session_id,
    contentBlocks = { { type = "text", text = text } },
  }
  if route and route.provider and route.model and self:supports("session/query#route") then
    params.provider = route.provider
    params.model = route.model
    if route.effort then
      params.reasoningEffort = route.effort
    end
  end
  self.protocol:request("session/query", params, function(_, err)
    if err then
      self.cb.on_notify("ndsh: prompt rejected: " .. vim.inspect(err), vim.log.levels.ERROR)
    end
  end)
end

---Captured stderr lines (ring buffer, newest last).
---@return string[]
function M:logs()
  return self.log
end

---Resume a persisted session on the wire. Queues until the runtime is
---ready, like send(). cb receives (result, err).
---@param session_id string
---@param cb fun(result: any, err: table|nil)
function M:resume(session_id, cb)
  if self.state ~= "ready" then
    self.resume_queue[#self.resume_queue + 1] = { session_id = session_id, cb = cb }
    return
  end
  self.protocol:request("session/resume", { sessionId = session_id }, cb)
end

---Abort a session's active turn (session/cancel, provided by the
---ndsh-dsh-wire-plus server; a stock runtime rejects the method).
---@param session_id string
---@param cb fun(err: table|nil)|nil
function M:cancel(session_id, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/cancel", { sessionId = session_id }, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Close a wire session (session/close, wire-plus v0.6.0): cancels any
---active turn and disposes the agent immediately, instead of leaving it
---running until the runtime exits. A stock runtime rejects the method.
---@param session_id string
---@param cb fun(err: table|nil)|nil
function M:close(session_id, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/close", { sessionId = session_id }, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Delete a wire session (session/delete, wire-plus v0.6.0): close semantics
---plus removal of the persisted dsh store entry. A stock runtime rejects
---the method.
---@param session_id string
---@param cb fun(err: table|nil)|nil
function M:delete(session_id, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/delete", { sessionId = session_id }, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Fetch a session's wire event log (session/history, wire-plus extension),
---paging until the whole log is read. Truncating the replay would drop the
---latest plan/model selections and rebuild stale chrome. cb receives
---(events|nil, err).
---@param session_id string
---@param cb fun(events: table[]|nil, err: table|nil)
function M:history(session_id, cb)
  if self.state ~= "ready" then
    return cb(nil, { message = "runtime not ready" })
  end
  local all = {}
  local function fetch(offset, pages)
    if self.state ~= "ready" or not self.protocol then
      return cb(all)
    end
    self.protocol:request("session/history", {
      sessionId = session_id,
      offset = offset,
      limit = 500,
    }, function(result, err)
      if err then
        return cb(nil, err)
      end
      local events = (result and result.events) or {}
      vim.list_extend(all, events)
      local total = result and result.total or 0
      local next_offset = offset + #events
      -- Stop on the last page, an empty page (defensive), or an absurd
      -- page count so a broken server cannot spin forever.
      if #events == 0 or next_offset >= total or pages >= 100 then
        return cb(all)
      end
      fetch(next_offset, pages + 1)
    end)
  end
  fetch(0, 0)
end

---Set a session's working directory on the wire
---(session/working-directory/set; the harness logs the change into the
---session, so it persists).
---@param session_id string
---@param path string
---@param cb fun(cwd: string|nil, err: table|nil)|nil
function M:set_cwd(session_id, path, cb)
  if self.state ~= "ready" then
    if cb then
      cb(nil, { message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/working-directory/set", { sessionId = session_id, path = path }, function(result, err)
    if cb then
      cb(result and result.cwd or nil, err)
    end
  end)
end

---Grant a session write access under a directory beyond its header cwd
---(session/grant-writable-root, wire-plus extension). Runtime-only per the
---sandbox contract; callers re-register after resume.
---@param session_id string
---@param directory string
---@param cb fun(err: table|nil)|nil
function M:grant_writable_root(session_id, directory, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/grant-writable-root", { sessionId = session_id, directory = directory }, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Read the deployment's permission-preset catalog for the picker.
---`sessionId` adds the session's current preset when the session is known.
---@param session_id string|nil
---@param cb fun(catalog: table|nil, err: table|nil)
function M:permission_catalog(session_id, cb)
  if self.state ~= "ready" then
    return cb(nil, { message = "runtime not ready" })
  end
  self.protocol:request("session/permission_catalog", { sessionId = session_id }, cb)
end

---Switch one session's sandbox mode + approval policy preset
---(session/set_permission, wire-plus v0.5.4).
---@param session_id string
---@param preset string
---@param cb fun(err: table|nil)|nil
function M:set_permission(session_id, preset, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/set_permission", { sessionId = session_id, preset = preset }, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Switch one session's approval policy (ask/never) independently of its
---sandbox preset (session/set_approval, wire-plus v0.5.5).
---@param session_id string
---@param policy string
---@param cb fun(err: table|nil)|nil
function M:set_approval(session_id, policy, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/set_approval", { sessionId = session_id, policy = policy }, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Session/set_model params for one route.
---@param provider string
---@param model string
---@param effort string|nil
local function model_params(provider, model, effort)
  local params = { provider = provider, model = model }
  if effort then
    params.reasoningEffort = effort
  end
  return params
end

---Switch the runtime route live (session/set_model, wire-plus extension):
---updates the server default and re-selects on every live agent. A stock
---runtime rejects the method; callers fall back to a restart.
---@param provider string
---@param model string
---@param effort string|nil
---@param cb fun(err: table|nil)|nil
function M:set_model(provider, model, effort, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/set_model", model_params(provider, model, effort), function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Update the route used by sessions created later
---(session/set_default_model, wire-plus v0.5.1+), without touching live
---agents. Runtime-wide effort switches use this and then re-select each
---session's own route so per-session models survive.
---@param provider string
---@param model string
---@param effort string|nil
---@param cb fun(err: table|nil)|nil
function M:set_default_model(provider, model, effort, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  self.protocol:request("session/set_default_model", model_params(provider, model, effort), function(_, err)
    if cb then
      cb(err)
    end
  end)
end

---Switch one live session's route (session/set_model with sessionId,
---wire-plus v0.5+). Leaves the server default and every other session
---untouched.
---@param session_id string
---@param provider string
---@param model string
---@param effort string|nil
---@param cb fun(err: table|nil)|nil
function M:set_session_model(session_id, provider, model, effort, cb)
  if self.state ~= "ready" then
    if cb then
      cb({ message = "runtime not ready" })
    end
    return
  end
  local params = model_params(provider, model, effort)
  params.sessionId = session_id
  self.protocol:request("session/set_model", params, function(_, err)
    if cb then
      cb(err)
    end
  end)
end

function M:stop()
  -- Invalidate first: callbacks from the dying process are then ignored,
  -- and stop() itself owns the quiet "stopped" state transition. The state
  -- flips before pending requests fail so their callbacks see "stopped".
  self.gen = (self.gen or 0) + 1
  if self.job then
    self.job:kill()
    self.job = nil
  end
  if self.state ~= "stopped" then
    set_state(self, "stopped")
  end
  if self.protocol then
    self.protocol:fail_all({ code = -32000, message = "stopped" })
    self.protocol = nil
  end
end

function M:restart()
  self:stop()
  self:start()
end

return M
