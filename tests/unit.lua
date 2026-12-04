--- Unit tests for the transport and protocol layers (no process spawned).
--- Run from the repo root:
---   nvim --headless -u NONE --cmd "set rtp+=." -l tests/unit.lua
local failures = 0
local function check(name, cond)
  if cond then
    print("ok   - " .. name)
  else
    failures = failures + 1
    print("FAIL - " .. name)
  end
end

local job = require("ndsh.job")
local Protocol = require("ndsh.protocol")

-- Framing: jobstart delivers line-split lists; the first item continues the
-- previous chunk's partial line and only the last item may be partial.
do
  local frames = {}
  local feed = job.framer(function(line)
    frames[#frames + 1] = line
  end)
  feed({ '{"a":1', '{"b":2}', '{"c"' }) -- 2 complete frames, third partial
  feed({ ':3}', '' }) -- completes the third frame
  check("framing across chunks", vim.deep_equal(frames, { '{"a":1', '{"b":2}', '{"c":3}' }))

  local frames2 = {}
  local feed2 = job.framer(function(line)
    frames2[#frames2 + 1] = line
  end)
  feed2({ "one", "two", "three", "" }) -- empty tail: all complete
  check("framing multiple complete lines", vim.deep_equal(frames2, { "one", "two", "three" }))
end

-- Protocol request/response correlation and error mapping.
do
  local sent = {}
  local proto = Protocol.new({
    send = function(line)
      sent[#sent + 1] = vim.json.decode(line)
    end,
  }, {
    on_notification = function() end,
    on_request = function() end,
  })

  local got_result, got_err
  proto:request("initialize", { cwd = "/x" }, function(result, err)
    got_result, got_err = result, err
  end)
  check("request encodes method and id", sent[1].method == "initialize" and sent[1].id == 1 and sent[1].params.cwd == "/x")
  proto:handle_line(vim.json.encode({ jsonrpc = "2.0", id = 1, result = { serverInfo = { name = "n", version = "v" } } }))
  check("response resolves pending request", got_result and got_result.serverInfo.name == "n" and got_err == nil)

  proto:request("boom", nil, function(result, err)
    got_result, got_err = result, err
  end)
  proto:handle_line(vim.json.encode({ jsonrpc = "2.0", id = 2, error = { code = -32603, message = "bad" } }))
  check("error response rejects pending request", got_err and got_err.code == -32603)

  -- Notification dispatch.
  local notified
  proto.handlers.on_notification = function(method, params)
    notified = { method = method, params = params }
  end
  proto:handle_line(vim.json.encode({ jsonrpc = "2.0", method = "session.status", params = { status = "running" } }))
  check("notification dispatched", notified and notified.method == "session.status" and notified.params.status == "running")

  -- Malformed lines are ignored.
  proto:handle_line("this is not json")
  check("malformed line ignored", true)

  -- Async server request: respond later, answer carries our result.
  sent = {}
  local respond_fn
  proto.handlers.on_request = function(_, _, respond)
    respond_fn = respond
  end
  proto:handle_line(vim.json.encode({ jsonrpc = "2.0", id = "srv-9", method = "approval/request", params = { toolName = "bash" } }))
  check("server request defers response", #sent == 0 and respond_fn ~= nil)
  respond_fn({ outcome = "allowed-once" })
  check("async response encoded", sent[1].id == "srv-9" and sent[1].result.outcome == "allowed-once")

  -- fail_all rejects everything pending.
  local failed = 0
  proto:request("a", nil, function(_, err)
    if err then
      failed = failed + 1
    end
  end)
  proto:request("b", nil, function(_, err)
    if err then
      failed = failed + 1
    end
  end)
  proto:fail_all({ code = -32000, message = "dead" })
  check("fail_all rejects pending requests", failed == 2)
end

-- Projection against real wire shapes.
do
  local projection = require("ndsh.projection")
  local ops = projection.project({
    type = "assistant/message",
    data = { turn = 1, step = 1, message = { content = { { type = "reasoning", text = "hidden" }, { type = "text", text = "shown" } } } },
  })
  check(
    "assistant text extracted, reasoning becomes its own op",
    ops[1].op == "reasoning" and ops[3].op == "append" and ops[3].text == "shown"
  )

  local synthetic = projection.project({
    type = "user/message",
    data = { content = { { type = "text", text = "hello" } }, source = { kind = "user" } },
  })
  check("wire user/message not rendered (echoed locally at send)", #synthetic == 0)

  local failed = projection.project({
    type = "turn/end",
    data = { turn = 1, reason = { kind = "error", error = { message = "model exploded" } } },
  })
  check(
    "failed turn surfaces error op",
    failed[1].op == "status" and failed[2] ~= nil and failed[2].op == "error" and failed[2].text:find("model exploded", 1, true) ~= nil
  )

  local call = projection.project({
    type = "tool/call",
    data = { callId = "c", name = "bash", arguments = '{\n  "command": "ls"\n}' },
  })
  check("tool call summary is one line", call[1].summary == '{ "command": "ls" }')

  local mode = projection.project({ type = "plan/mode", data = { active = true } })
  check("plan/mode projects a mode op", #mode == 1 and mode[1].op == "mode" and mode[1].active == true)

  local sandbox = projection.project({ type = "sandbox/mode", data = { mode = "workspace-write" } })
  check(
    "sandbox/mode projects a chrome op",
    #sandbox == 1 and sandbox[1].op == "sandbox" and sandbox[1].mode == "workspace-write"
  )
  local approval = projection.project({ type = "approval/policy", data = { policy = "ask" } })
  check(
    "approval/policy projects a chrome op",
    #approval == 1 and approval[1].op == "approval" and approval[1].policy == "ask"
  )
  local moved = projection.project({ type = "working-directory/change", data = { cwd = "/w/moved" } })
  check(
    "working-directory/change projects a cwd op",
    #moved == 1 and moved[1].op == "cwd" and moved[1].path == "/w/moved"
  )
  check(
    "relative working-directory changes are ignored",
    #projection.project({ type = "working-directory/change", data = { cwd = "rel" } }) == 0
  )

  check(
    "wire command classification",
    require("ndsh.commands").is_wire_command("/plan")
      and require("ndsh.commands").is_wire_command("/goal ship it")
      and require("ndsh.commands").is_wire_command("/compact")
      and not require("ndsh.commands").is_wire_command("/new")
      and not require("ndsh.commands").is_wire_command("/unknown-cmd")
      and not require("ndsh.commands").is_wire_command("plan")
      and not require("ndsh.commands").is_wire_command("hello /plan")
  )
  check(
    "permission/approval are local slash commands",
    vim.tbl_contains(require("ndsh.commands").names(), "permission")
      and vim.tbl_contains(require("ndsh.commands").names(), "approval")
  )

  local cancelled = projection.project({
    type = "turn/end",
    data = { turn = 1, reason = { kind = "aborted", reason = { kind = "user" } } },
  })
  check(
    "aborted turn projects a notice, not an error",
    cancelled[1].op == "status"
      and cancelled[2] ~= nil
      and cancelled[2].op == "notice"
      and cancelled[2].text == "turn cancelled"
  )

  -- Replay mode (history rebuild): real user input renders; synthetic
  -- user-role content stays hidden.
  local replay = projection.project({
    type = "user/message",
    data = { content = { { type = "text", text = "typed by the user" } }, source = { kind = "user" } },
  }, true)
  check(
    "replay renders real user input",
    #replay == 3 and replay[1].role == "user" and replay[2].text == "typed by the user"
  )
  local synthetic = projection.project({
    type = "user/message",
    data = { content = { { type = "text", text = "injected" } }, source = { kind = "agent" } },
  }, true)
  check("replay hides synthetic user content", #synthetic == 0)

  local with_usage = projection.project({
    type = "assistant/message",
    data = {
      turn = 1,
      step = 1,
      message = { content = { { type = "text", text = "hi" } } },
      usage = { inputTokens = 1000, outputTokens = 10 },
    },
  })
  check(
    "assistant usage projects usage op",
    with_usage[#with_usage].op == "usage"
      and with_usage[#with_usage].input == 1000
      and with_usage[#with_usage].output == 10
      and with_usage[#with_usage].prompt == 1000
  )
  local cached_usage = projection.project({
    type = "assistant/message",
    data = {
      turn = 1,
      step = 1,
      message = { content = { { type = "text", text = "hi" } } },
      usage = { inputTokens = 314, outputTokens = 166, totalTokens = 9737, cacheReadTokens = 9257 },
    },
  })
  local u = cached_usage[#cached_usage]
  check(
    "cached prompt still counts toward the context meter",
    u.op == "usage" and u.input == 314 and u.cached == 9257 and u.prompt == 9571
  )

  -- Tool-only steps carry no text; they must not render a bare header.
  local tool_only = projection.project({
    type = "assistant/message",
    data = { turn = 1, step = 1, message = { content = {} } },
  })
  check("tool-only message renders no header", #tool_only == 0)
  local reasoning_only = projection.project({
    type = "assistant/message",
    data = { turn = 1, step = 1, message = { content = { { type = "reasoning", text = "hmm" } } } },
  })
  check(
    "reasoning-only message renders thinking without header",
    #reasoning_only == 1 and reasoning_only[1].op == "reasoning"
  )

  local route = projection.project({
    type = "request/context",
    data = { provider = "p", model = "m", contextWindow = 128000 },
  })
  check(
    "request/context projects route op",
    route[1].op == "route" and route[1].model == "m" and route[1].window == 128000
  )
  check("request/context does not claim an effort", route[1].effort_set == nil)

  local selection = projection.project({
    type = "model/selection",
    data = { provider = "p2", model = "m2", reasoningEffort = "high" },
  })
  check(
    "model/selection projects a per-session route with effort",
    selection[1].op == "route"
      and selection[1].provider == "p2"
      and selection[1].model == "m2"
      and selection[1].effort == "high"
      and selection[1].effort_set == true
  )
  local auto_selection = projection.project({
    type = "model/selection",
    data = { provider = "p2", model = "m2" },
  })
  check(
    "model/selection without effort signals auto",
    auto_selection[1].effort_set == true and auto_selection[1].effort == nil
  )

  local header_route = projection.project({
    type = "request/header",
    data = { header = { config = { provider = "p3", model = "m3", reasoningEffort = "low" } } },
  })
  check(
    "request/header projects the effective route",
    header_route[1].op == "route" and header_route[1].model == "m3" and header_route[1].effort == "low"
  )
  local header_auto = projection.project({
    type = "request/header",
    data = {
      header = {
        config = { provider = "p3", model = "m3", reasoningEffort = "low" },
        adapterDefaults = { reasoningEffort = true },
      },
    },
  })
  check(
    "adapter-defaulted header effort reads as auto",
    header_auto[1].effort_set == true and header_auto[1].effort == nil
  )

  local with_reasoning = projection.project({
    type = "assistant/message",
    data = {
      turn = 1,
      step = 1,
      message = {
        content = {
          { type = "reasoning", text = "let me think" },
          { type = "reasoning", text = "  " },
          { type = "text", text = "answer" },
        },
      },
    },
  })
  check(
    "readable reasoning projects a reasoning op first",
    with_reasoning[1].op == "reasoning"
      and with_reasoning[1].text == "let me think"
      and with_reasoning[2].op == "begin_message"
  )

  local encrypted_only = projection.project({
    type = "assistant/message",
    data = {
      turn = 1,
      step = 1,
      message = { content = { { type = "reasoning", text = "" }, { type = "text", text = "answer" } } },
    },
  })
  check("encrypted/empty reasoning is skipped", encrypted_only[1].op == "begin_message")
end

-- Credential store roundtrip and file permissions.
do
  local credentials = require("ndsh.credentials")
  local path = vim.fn.tempname() .. "/credentials.json"
  credentials.set("deepseek-official", { env = { DEEPSEEK_API_KEY = "sk-test" }, model = "deepseek-v4-flash" }, path)
  credentials.set("anthropic", { env = { ANTHROPIC_API_KEY = "sk-ant" }, model = "claude-sonnet-4-5" }, path)
  local entry = credentials.get("deepseek-official", path)
  check("credentials roundtrip", entry ~= nil and entry.env.DEEPSEEK_API_KEY == "sk-test" and entry.model == "deepseek-v4-flash")
  check(
    "credentials env_for",
    credentials.env_for("anthropic", path).ANTHROPIC_API_KEY == "sk-ant" and next(credentials.env_for("unknown", path)) == nil
  )
  local all_env = credentials.env_all(path)
  check(
    "credentials env_all merges every provider",
    all_env.DEEPSEEK_API_KEY == "sk-test" and all_env.ANTHROPIC_API_KEY == "sk-ant"
  )
  check("credentials env_all skips the reserved route key", all_env._current == nil)
  local perms = vim.fn.getfperm(path)
  check("credentials file is owner-only", perms == "rw-------")

  credentials.set_current("anthropic", "claude-sonnet-4-5", path)
  local current = credentials.current(path)
  check(
    "current route roundtrip",
    current ~= nil and current.provider == "anthropic" and current.model == "claude-sonnet-4-5"
  )
  check(
    "set_current syncs provider model",
    credentials.get("anthropic", path).model == "claude-sonnet-4-5"
  )
  check(
    "current ignores credential entries",
    credentials.current(path).provider ~= "deepseek-official"
  )
  vim.fn.delete(vim.fn.fnamemodify(path, ":h"), "rf")
end

-- Local slash command registry.
do
  local commands = require("ndsh.commands")
  check("commands.names includes rename", vim.tbl_contains(commands.names(), "rename"))
  local renamed
  local conv = {
    rename = function(_, name)
      renamed = name
    end,
  }
  check("run handles /rename", commands.run(conv, "/rename work") and renamed == "work")
  check("run passes unknown commands through", not commands.run(conv, "/compact please"))
  check("run passes ordinary text through", not commands.run(conv, "hello /rename"))
  check(
    "wire commands pass through untouched",
    not commands.run(conv, "/compact") and not commands.run(conv, "/goal finish this")
  )
  check(
    "wire_names mirrors the sdk-profile command set",
    table.concat(commands.wire_names(), ",") == "compact,goal,plan"
  )
  -- Completion: silent off-slash, completes after "/".
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "plain text" })
  check("completion silent off slash", commands.complete(1, "") == -2)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "/re" })
  check(
    "completion starts after the slash",
    commands.complete(1, "re") == 0
  )
  local items = commands.complete(0, "re")
  check(
    "completion offers local command",
    #items == 1 and items[1].word == "rename" and items[1].menu == "[local]"
  )
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "/pl" })
  local words = {}
  for _, item in ipairs(commands.complete(0, "pl")) do
    words[#words + 1] = item.word
  end
  table.sort(words)
  check("completion offers wire commands", table.concat(words, ",") == "plan")
end

-- Spinner: a running conversation shows the animated frame in its winbar.
do
  local config = require("ndsh.config")
  local Conversation = require("ndsh.conversation")
  local cfg = config.resolve({ restore = "scratch" })
  check("markdown_highlight defaults to syntax", cfg.markdown_highlight == "syntax")
  check(
    "markdown_highlight accepts treesitter",
    pcall(config.resolve, { markdown_highlight = "treesitter" })
  )
  check(
    "markdown_highlight rejects unknown modes",
    not pcall(config.resolve, { markdown_highlight = "auto" })
  )
  check(
    "permission accepts the dsh sandbox modes",
    pcall(config.resolve, { dsh = { permission = "danger-full-access" } })
      and pcall(config.resolve, { dsh = { permission = "read-only" } })
  )
  check(
    "permission rejects an unknown mode",
    not pcall(config.resolve, { dsh = { permission = "sandbox" } })
  )
  check(
    "auto_approve accepts the three policies",
    pcall(config.resolve, { dsh = { auto_approve = "sandbox" } })
      and pcall(config.resolve, { dsh = { auto_approve = "all" } })
  )
  check(
    "auto_approve rejects an unknown policy",
    not pcall(config.resolve, { dsh = { auto_approve = "always" } })
  )
  check(
    "auto_approve requires approval requests",
    not pcall(config.resolve, { dsh = { auto_approve = "all", approval = false } })
  )
  local frames = { "|", "/", "-", "\\" }
  local frame_idx = 1
  -- The branch lookup spawns a child process in production; keep this unit
  -- test deterministic and offline.
  local real_git = package.loaded["ndsh.git"]
  package.loaded["ndsh.git"] = {
    branch = function(_, cb)
      cb(nil)
    end,
  }
  local cwd_hook
  local conv = Conversation.new(cfg, { id = "unit-1", name = "unit" }, {
    on_send = function() end,
    should_quit = function() return false end,
    restore = function() end,
    conn_state = function()
      return "ready"
    end,
    spinner_frame = function()
      return frames[frame_idx]
    end,
    status_changed = function() end,
    cwd_changed = function(c)
      cwd_hook = c.cwd
    end,
  })
  conv:open()
  conv:set_status("running")
  local winbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
  check("spinner frame shown while running", winbar:find(" |", 1, true) ~= nil)
  frame_idx = 2
  conv:refresh_chrome()
  winbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
  check("spinner frame advances", winbar:find(" /", 1, true) ~= nil)
  conv:set_status("idle")
  winbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
  check("idle restores word status", winbar:find(" idle", 1, true) ~= nil)
  -- Chrome layout: the transcript pane carries the session cwd and branch,
  -- the input pane keeps status/model/effort/plan/context only.
  conv.cwd = "/w/x"
  conv.branch = "main"
  conv:refresh_chrome()
  local chatbar = vim.api.nvim_get_option_value("winbar", { win = conv.chat_win })
  local inputbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
  check("transcript winbar shows the session cwd", chatbar:find("/w/x", 1, true) ~= nil)
  check("transcript winbar shows the git branch", chatbar:find("main", 1, true) ~= nil)
  check("transcript winbar right-aligns the session chrome", chatbar:find("%=", 1, true) ~= nil)
  check("input winbar drops the ndsh prefix", inputbar:find("ndsh", 1, true) == nil)
  check("input winbar no longer shows the directory", inputbar:find("/w/x", 1, true) == nil)
  check(
    "input winbar puts effort after the model",
    inputbar:find("deepseek-flash · auto", 1, true) ~= nil
  )
  check(
    "input winbar shows sandbox and approval policy",
    (function()
      conv.sandbox_mode = "workspace-write"
      conv.approval_policy = "ask"
      conv.cfg.dsh.auto_approve = "sandbox"
      conv:refresh_chrome()
      inputbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
      return inputbar:find("ww·ask+", 1, true) ~= nil
    end)()
  )
  conv.cfg.dsh.auto_approve = "off"
  conv:refresh_chrome()
  inputbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
  check("input winbar shows plain ask when auto-approval is off", inputbar:find("ww·ask", 1, true) ~= nil)
  conv.sandbox_mode = "danger-full-access"
  conv.approval_policy = "never"
  conv:refresh_chrome()
  inputbar = vim.api.nvim_get_option_value("winbar", { win = conv.input_win })
  check("input winbar warns on full access", inputbar:find("full·never", 1, true) ~= nil)
  conv.branch = nil
  conv:refresh_chrome()
  chatbar = vim.api.nvim_get_option_value("winbar", { win = conv.chat_win })
  check("transcript winbar omits a missing branch", chatbar:find("main", 1, true) == nil)
  -- A live cwd op (agent-initiated move) repaints and reaches the registry
  -- hook; a replayed one only adopts the logged directory.
  conv:apply_op({ op = "cwd", path = "/w/y" })
  chatbar = vim.api.nvim_get_option_value("winbar", { win = conv.chat_win })
  check(
    "cwd op moves the session chrome",
    conv.cwd == "/w/y" and chatbar:find("/w/y", 1, true) ~= nil
  )
  check("cwd op notifies the registry hook", cwd_hook == "/w/y")
  cwd_hook = nil
  conv.replaying = true
  conv:apply_op({ op = "cwd", path = "/w/z" })
  conv.replaying = nil
  check("replayed cwd op does not re-grant", conv.cwd == "/w/z" and cwd_hook == nil)
  conv:hide()
  package.loaded["ndsh.git"] = real_git
end

-- Winbar formatting: display-width truncation and the cwd/branch budget.
do
  local chrome = require("ndsh.ui.chrome")
  check("chrome truncates with a trailing ellipsis", chrome.truncate("abcdefghij", 6) == "abcde…")
  check(
    "chrome truncates the middle of a branch",
    chrome.truncate_middle("user/feature-1234", 12):find("…", 1, true) ~= nil
  )
  local short = chrome.shorten_path("/home/user/very/long/project", 20)
  check(
    "chrome shortens a path to its tail",
    short:sub(-#("project")) == "project" and vim.fn.strdisplaywidth(short) <= 20
  )
  check("chrome escapes statusline percent", chrome.escape("a%b") == "a%%b")
  local bar = chrome.transcript_winbar({ width = 40, name = "s", cwd = "/w/x", branch = "a/very/long/branch-name" })
  check("chrome winbar right-aligns", bar:find("%=", 1, true) ~= nil)
  check(
    "chrome winbar escapes a percent in the cwd",
    chrome.transcript_winbar({ width = 40, name = "s", cwd = "/w/%x" }):find("%%x", 1, true) ~= nil
  )
  local narrow = chrome.transcript_winbar({ width = 14, name = "s", cwd = "/w/x", branch = "main" })
  check(
    "chrome drops the branch when narrow",
    narrow:find("main", 1, true) == nil and narrow:find("/w/x", 1, true) ~= nil
  )
  local pending = chrome.transcript_winbar({ width = 40, name = "s", pending = true, cwd = "/w/x" })
  check(
    "chrome winbar shows the new-output marker",
    pending:find("↓ new", 1, true) ~= nil and pending:find("NDSHNewOutput", 1, true) ~= nil
  )
  check(
    "chrome winbar omits the marker when caught up",
    chrome.transcript_winbar({ width = 40, name = "s", cwd = "/w/x" }):find("↓ new", 1, true) == nil
  )
  local narrow_pending = chrome.transcript_winbar({ width = 14, name = "s", pending = true, cwd = "/w/x", branch = "main" })
  check(
    "chrome keeps the marker within a narrow budget",
    narrow_pending:find("↓ new", 1, true) ~= nil and narrow_pending:find("main", 1, true) == nil
  )
end

-- Git branch lookup: async, cached, and nullable.
do
  if vim.fn.executable("git") == 1 then
    local git = require("ndsh.git")
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    vim.fn.system({ "git", "-C", dir, "init", "-q" })
    vim.fn.system({ "git", "-C", dir, "checkout", "-q", "-b", "main" })
    vim.fn.system({
      "git",
      "-C",
      dir,
      "-c",
      "user.email=test@example.com",
      "-c",
      "user.name=test",
      "commit",
      "-q",
      "--allow-empty",
      "-m",
      "seed",
    })
    local got
    local main_loop
    git.branch(dir, function(branch)
      got = branch
      -- Calls reaching this callback repaint winbars; window APIs must be
      -- legal here, i.e. not a fast event context (E5560).
      main_loop = pcall(vim.api.nvim_win_is_valid, 0)
    end, true)
    check("git branch resolves", vim.wait(5000, function()
      return got ~= nil
    end, 20) and got == "main")
    check("git branch callback runs on the main loop", main_loop == true)
    vim.fn.system({ "git", "-C", dir, "checkout", "-q", "-b", "dev" })
    got = nil
    git.branch(dir, function(branch)
      got = branch
    end, true)
    check("git branch re-reads after checkout", vim.wait(5000, function()
      return got == "dev"
    end, 20))
    local plain = vim.fn.tempname()
    vim.fn.mkdir(plain, "p")
    local missing = "unset"
    git.branch(plain, function(branch)
      missing = branch
    end, true)
    check("git branch is nil outside a repository", vim.wait(5000, function()
      return missing ~= "unset"
    end, 20) and missing == nil)
    vim.fn.delete(dir, "rf")
    vim.fn.delete(plain, "rf")
  end
end

-- Markdown highlighter modes: syntax is lazy legacy markdown; treesitter is
-- opt-in (with a syntax fallback when the parser is unavailable).
do
  local chat = require("ndsh.ui.chat")
  local syntax_buf = chat.create({}, "unit-md-syntax", "syntax")
  check(
    "syntax mode enables legacy markdown",
    vim.api.nvim_get_option_value("syntax", { buf = syntax_buf }) == "markdown"
  )
  check(
    "syntax mode leaves treesitter off",
    not (vim.treesitter.highlighter and vim.treesitter.highlighter.active[syntax_buf])
  )
  local ts_buf = chat.create({}, "unit-md-ts", "treesitter")
  local parser_ok = pcall(vim.treesitter.language.add, "markdown")
  if parser_ok then
    check(
      "treesitter mode attaches the highlighter",
      vim.treesitter.highlighter and vim.treesitter.highlighter.active[ts_buf] ~= nil
    )
  else
    check(
      "missing parser falls back to syntax",
      vim.api.nvim_get_option_value("syntax", { buf = ts_buf }) == "markdown"
    )
  end
  vim.api.nvim_buf_delete(syntax_buf, { force = true })
  vim.api.nvim_buf_delete(ts_buf, { force = true })
end

-- Folds created while the chat pane is hidden are applied when it appears.
do
  local chat = require("ndsh.ui.chat")
  local buf = chat.create({}, "fold-deferred-test", "syntax")
  chat.reasoning(buf, "hidden reason one\nhidden reason two")
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = 40,
    height = 6,
    style = "minimal",
  })
  vim.api.nvim_set_option_value("foldmethod", "manual", { win = win })
  vim.api.nvim_set_option_value("foldenable", true, { win = win })
  chat.flush_deferred(buf)
  local fold = vim.api.nvim_win_call(win, function()
    return { vim.fn.foldlevel(1), vim.fn.foldclosed(1), vim.fn.foldclosedend(1) }
  end)
  check(
    "hidden reasoning folds when the pane returns",
    fold[1] == 1 and fold[2] == 1 and fold[3] == 3
  )
  vim.api.nvim_win_close(win, true)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- Sandbox mode env and automatic approval policy.
do
  local Runtime = require("ndsh.runtime")
  local cfg = { dsh = { permission = "danger-full-access", env = {} } }
  check(
    "dsh.permission maps to DSH_PERMISSION_MODE",
    Runtime._permission_env(cfg).DSH_PERMISSION_MODE == "danger-full-access"
  )
  check(
    "explicit dsh.env wins over dsh.permission",
    Runtime._permission_env({
      dsh = { permission = "danger-full-access", env = { DSH_PERMISSION_MODE = "read-only" } },
    }).DSH_PERMISSION_MODE == nil
  )
  check(
    "no permission means no injected env",
    next(Runtime._permission_env({ dsh = { env = {} } })) == nil
  )

  local prompts = require("ndsh.ui.prompts")
  local escalation = "escalate sandbox to danger-full-access: write outside the workspace"
  check("sandbox escalation is recognised", prompts.is_sandbox_escalation(escalation))
  check("ordinary approvals are not escalations", not prompts.is_sandbox_escalation("allow bash?"))
  check("auto off never approves", prompts.auto_outcome({ reason = escalation }, "off") == nil)
  check(
    "auto sandbox approves only escalations",
    prompts.auto_outcome({ reason = escalation }, "sandbox") == "allowed-once"
      and prompts.auto_outcome({ reason = "other" }, "sandbox") == nil
  )
  check(
    "auto all approves everything",
    prompts.auto_outcome({ reason = "other" }, "all") == "allowed-once"
      and prompts.auto_outcome({}, "all") == "allowed-once"
  )
end

-- Session registry persistence roundtrip.
do
  local persist = require("ndsh.persist")
  local config = require("ndsh.config")
  local dir = vim.fn.tempname()
  local cfg = config.resolve({ store_path = dir .. "/credentials.json" })
  persist.save(cfg, { { id = "wire-1", name = "old chat", created = 100, last_active = 200, cwd = "/proj" } })
  local loaded = persist.load(cfg)
  check(
    "persist roundtrip",
    #loaded == 1
      and loaded[1].id == "wire-1"
      and loaded[1].name == "old chat"
      and loaded[1].last_active == 200
      and loaded[1].cwd == "/proj"
  )
  persist.save_transcript(cfg, "wire-1", { "❯ You", "hello", "", "● ndsh", "hi" })
  local transcript = persist.load_transcript(cfg, "wire-1")
  check(
    "transcript roundtrip",
    transcript ~= nil and #transcript == 5 and transcript[1] == "❯ You" and transcript[5] == "hi"
  )
  persist.delete_transcript(cfg, "wire-1")
  check("transcript deleted", persist.load_transcript(cfg, "wire-1") == nil)
  local empty = persist.load(config.resolve({ store_path = vim.fn.tempname() .. "/c.json" }))
  check("persist empty when file missing", #empty == 0)
  vim.fn.delete(dir, "rf")
end

-- Provider balance adapters parse provider-specific payloads.
do
  local api = require("ndsh.provider_api")
  local ds = api.balance_adapters["deepseek-official"].parse({
    balance_infos = { { currency = "CNY", total_balance = "23.97", granted_balance = "0.00", topped_up_balance = "23.97" } },
  })
  check("deepseek balance adapter", ds == "23.97 CNY (topped-up 23.97)")
  local kimi = api.balance_adapters.moonshotai.parse({
    data = { available_balance = 49.58894, voucher_balance = 46.58893, cash_balance = 3.00001 },
  })
  check("kimi balance adapter", kimi == "$49.59 (cash $3.00, voucher $46.59)")
  check(
    "balance adapters reject junk",
    api.balance_adapters.moonshotai.parse({}) == nil and api.balance_adapters["deepseek-official"].parse({}) == nil
  )
end

-- Client log: level gating, file creation, truncation helper.
do
  local dir = vim.fn.tempname()
  vim.env.XDG_STATE_HOME = dir
  local log = require("ndsh.log")
  log.setup({ log = { level = "info" } })
  log.info("hello info")
  log.debug("hidden debug")
  log.warn("hello warn")
  if log.flush then
    log.flush()
  end
  local file = log.current_file()
  check("log file created", file ~= nil and vim.fn.filereadable(file) == 1)
  local content = table.concat(vim.fn.readfile(file), "\n")
  check(
    "info and warn logged, debug gated out",
    content:find("hello info", 1, true) ~= nil
      and content:find("hello warn", 1, true) ~= nil
      and content:find("hidden debug", 1, true) == nil
  )
  check("log.short truncates long values", #log.short(("x"):rep(500)) < 210)
  -- The serializer is bounded: a wire frame carrying a huge tool result
  -- must not cost (or produce) more than the caps, however deep it nests.
  local huge = { output = ("y"):rep(100000), nested = { deeper = { deepest = ("z"):rep(100000) } } }
  check("log.short bounds huge nested values", #log.short(huge, 2000) <= 2000)
  check("log.short caps nesting depth", log.short({ a = { b = { c = 1 } } }):find("{…}", 1, true) ~= nil)
  check("log.short keeps small tables readable", log.short({ b = "x", a = 1 }):find("a = 1", 1, true) ~= nil)
  vim.env.XDG_STATE_HOME = nil
  vim.fn.delete(dir, "rf")
end

-- pi-ai route management: routes.json drives the managed patch block.
do
  local routes = require("ndsh.routes")
  local config = require("ndsh.config")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.env.DSH_HOME = dir
  local cfg = config.resolve({ store_path = dir .. "/credentials.json" })
  local patch_file = dir .. "/profiles/sdk/cordis.patch.yml"

  local kimi_route = {
    id = "moonshotai",
    defaultContextWindow = 262144,
    models = { { id = "kimi-k2-0905-preview" } },
  }
  check("ensure_route writes the managed block", routes.ensure_route(cfg, kimi_route) == true)
  local patch = table.concat(vim.fn.readfile(patch_file), "\n")
  check(
    "patch contains the route",
    patch:find("moonshotai", 1, true) ~= nil and patch:find("ndsh:managed%-routes") ~= nil
  )
  check("ensure_route is idempotent", routes.ensure_route(cfg, kimi_route) == false)

  -- Foreign content survives; the managed block is replaced wholesale.
  local lines = vim.fn.readfile(patch_file)
  table.insert(lines, 1, "# user header")
  vim.fn.writefile(lines, patch_file)
  check("ensure_model appends to a managed route", routes.ensure_model(cfg, "moonshotai", "kimi-k2-thinking") == true)
  patch = table.concat(vim.fn.readfile(patch_file), "\n")
  check("user content preserved", patch:find("# user header", 1, true) ~= nil)
  check("model appended to the route", patch:find("kimi-k2-thinking", 1, true) ~= nil)
  check("is_route", routes.is_route(cfg, "moonshotai") and not routes.is_route(cfg, "openai"))

  vim.env.DSH_HOME = nil
  vim.fn.delete(dir, "rf")
end

if failures > 0 then
  print(("%d check(s) failed"):format(failures))
  vim.cmd("cquit 1")
end
print("all unit checks passed")
vim.cmd("quitall!")
