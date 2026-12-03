--- ndsh configuration: defaults and validation.
local M = {}

M.defaults = {
  --- Panel dock: "right" | "bottom" | "float".
  --- Overridden by the adaptive takeover rule: a single empty window
  --- always gets a full-tab layout regardless of this value.
  layout = "right",
  --- Chat column width as a fraction of &columns (right layout).
  width = 0.4,
  --- Panel height as a fraction of &lines (bottom layout).
  height = 0.3,
  --- Input window height in rows.
  input_height = 8,
  keys = {
    --- Send from the input buffer (insert and normal mode). Normal-mode
    --- <CR> also sends; insert-mode <CR> is always a plain newline.
    send = { "<C-s>" },
    --- No default keybindings: leader combos are user config. Bind in
    --- setup(), e.g. keys = { toggle = "<leader>ant", sessions =
    --- "<leader>anss", messages = "<leader>ansm", grep = "<leader>ansg",
    --- resume = "<leader>anr", model = "<leader>anM",
    --- reasoning = "<leader>ane", permission = "<leader>anp",
    --- approval = "<leader>ana", new_session = "<leader>ann" }.
    toggle = nil, ---@type string|nil
    sessions = nil, ---@type string|nil
    messages = nil, ---@type string|nil
    --- Live grep over the active transcript pane (telescope live_grep).
    grep = nil, ---@type string|nil
    resume = nil, ---@type string|nil
    model = nil, ---@type string|nil
    reasoning = nil, ---@type string|nil
    --- Live sandbox/approval preset picker (needs ndsh-dsh-wire-plus v0.5.4).
    permission = nil, ---@type string|nil
    --- Live approval-policy picker (ask/never; wire-plus v0.5.5).
    approval = nil, ---@type string|nil
    connect = nil, ---@type string|nil
    --- Plan-mode toggle in the input pane (insert and normal mode).
    plan_toggle = nil, ---@type string|nil
    new_session = nil, ---@type string|nil
    --- Optional buffer-local tab navigation inside panel windows. Useful
    --- when your global "tab" keys operate on buffers (e.g. barbar): they
    --- are meaningless inside the reserved panel windows, so bind them to
    --- real tabpage movement here. Nil leaves the global mapping alone.
    tabnext = nil, ---@type string|nil
    tabprev = nil, ---@type string|nil
  },
  --- What happens when a full-tab takeover panel closes while it is the
  --- only pane left: "quit" (exit Neovim, like :q on the last file window),
  --- "dashboard" (try config.dashboard, :Dashboard, :Alpha, snacks.dashboard),
  --- "scratch" (empty buffer), or fun(win: integer) for a custom restore.
  restore = "quit",
  --- Path of the credentials/model-selection store; nil uses
  --- stdpath("data")/ndsh/credentials.json. Tests and isolated setups
  --- point this elsewhere.
  store_path = nil, ---@type string|nil
  --- Persist the session registry (sessions.json beside the store) so
  --- conversations resume after nvim restarts.
  persist_sessions = true,
  --- Transcript markdown highlighter:
  ---   "syntax"     legacy markdown syntax, lazily highlighted by viewport
  ---                (no full-buffer parse; consistent across all sessions)
  ---   "treesitter" richer treesitter markdown, but attaching it parses the
  ---                whole transcript once — a ~0.5s hitch when resuming a
  ---                very large session. Live growth stays incremental.
  markdown_highlight = "syntax", ---@type "syntax"|"treesitter"
  --- dsh runtime connection.
  dsh = {
    --- Explicit runtime argv; nil resolves an installed `dsh`, then the
    --- managed bootstrap runtime, then the ~/workspace/deepseek-harness
    --- source checkout via pnpm.
    cmd = nil, ---@type string[]|nil
    profile = "sdk",
    --- Connect at plugin load (and when the panel opens); false connects
    --- only on :NDSHRestart.
    auto_connect = true,
    --- Pins for the managed bootstrap runtime (:NDSHInstallRuntime): the
    --- @deepseek-ai/dsh npm version and the Node.js release that runs it.
    --- Bump together when the wire protocol moves.
    version = "0.2.2-rc.5",
    node_version = "26.13.1",
    provider = "deepseek-official",
    model = "deepseek-flash",
    --- Extra routes offered by :NDSHModel, e.g.
    --- { provider = "anthropic", model = "claude-sonnet-4-5", label = "Claude Sonnet" }.
    models = {}, ---@type table[]
    --- Reasoning effort sent at initialize; nil = adapter default. Switch it
    --- live with :NDSHReasoning (per session; :NDSHReasoning! for the default).
    reasoning_effort = nil, ---@type string|nil
    --- Effort levels offered by :NDSHReasoning; ids are adapter-owned (the
    --- DeepSeek adapter supports off/low/high/max).
    reasoning_efforts = { "off", "low", "high", "max" },
    max_tokens = nil, ---@type integer|nil
    --- Receive approval/request server prompts for every tool grant.
    approval = true,
    --- Sandbox mode for the runtime process (dsh's DSH_PERMISSION_MODE).
    --- nil inherits dsh's default (workspace-write) or a shell-provided
    --- value. Applies to NEW sessions only: a resumed session keeps the
    --- sandbox mode recorded in its session log. "danger-full-access"
    --- disables the sandbox and makes dsh reject any remaining approval ask;
    --- "read-only" confines writes to none.
    permission = nil, ---@type "read-only"|"workspace-write"|"danger-full-access"|nil
    --- Answer approval requests without prompting: "off" asks; "sandbox"
    --- auto-allows only dsh's sandbox-escalation asks; "all" auto-allows
    --- every approval. Decisions are logged at info. Requires approval = true.
    auto_approve = "off", ---@type "off"|"sandbox"|"all"
    --- Receive user-question/ask server prompts.
    user_questions = true,
    --- Extra environment for the runtime process; stored credentials for
    --- the active provider merge on top at spawn time.
    env = {}, ---@type table<string, string>
  },
  --- Client log: one file per nvim process at stdpath("state")/ndsh/logs/,
  --- pruned to the newest 10. level: "off" | "error" | "warn" | "info" |
  --- "debug" (debug adds full wire frames; secrets are never logged).
  log = { level = "info" }, ---@type table
  --- Providers offered by :NDSHConnect. `env` lists the variables the  --- provider authenticates with; `default_model` prefill the model prompt.
  --- `models_url` + `auth` ("bearer" | "anthropic") enable live model
  --- discovery; `console_url` points at the provider's key page;
  --- `account_login` offers browser login (the dsh account flow persists
  --- the token in the dsh profile, no API key needed). `route` marks a
  --- pi-ai adapter route that ndsh manages in the sdk profile's patch layer
  --- (lua/ndsh/routes.lua); the provider id is the route id.
  providers = {
    {
      id = "deepseek-official",
      label = "DeepSeek (official)",
      env = { "DEEPSEEK_API_KEY" },
      default_model = "deepseek-flash",
      models_url = "https://api.deepseek.com/models",
      auth = "bearer",
      console_url = "https://platform.deepseek.com/api_keys",
      account_login = true,
    },
    {
      id = "moonshotai",
      label = "Kimi (kimi.ai)",
      env = { "MOONSHOT_API_KEY" },
      default_model = "kimi-k2-0905-preview",
      models_url = "https://api.moonshot.ai/v1/models",
      auth = "bearer",
      console_url = "https://platform.kimi.ai/console/api-keys",
      route = {
        id = "moonshotai",
        defaultContextWindow = 262144,
        defaultMaxTokens = 65536,
        defaultInput = { "text" },
        models = { { id = "kimi-k2-0905-preview" } },
      },
    },
    {
      id = "moonshotai-cn",
      label = "Kimi (kimi.com)",
      env = { "MOONSHOT_API_KEY" },
      default_model = "kimi-k2-0905-preview",
      models_url = "https://api.moonshot.cn/v1/models",
      auth = "bearer",
      console_url = "https://platform.kimi.com",
      route = {
        id = "moonshotai-cn",
        defaultContextWindow = 262144,
        defaultMaxTokens = 65536,
        defaultInput = { "text" },
        models = { { id = "kimi-k2-0905-preview" } },
      },
    },
    {
      -- Kimi Code plan keys are a separate product from the Moonshot
      -- platform keys: they authenticate against api.kimi.com/coding, not
      -- api.moonshot.cn|ai. No balance endpoint on this host.
      id = "kimi-coding",
      label = "Kimi for Coding (kimi.com)",
      env = { "KIMI_API_KEY" },
      default_model = "kimi-k2-0905-preview",
      models_url = "https://api.kimi.com/coding/v1/models",
      auth = "bearer",
      console_url = "https://www.kimi.com/coding",
      route = {
        id = "kimi-coding",
        defaultContextWindow = 262144,
        defaultMaxTokens = 65536,
        defaultInput = { "text" },
        models = { { id = "kimi-k2-0905-preview" } },
      },
    },
    {
      id = "anthropic",
      label = "Anthropic",
      env = { "ANTHROPIC_API_KEY" },
      default_model = "claude-sonnet-4-5",
      models_url = "https://api.anthropic.com/v1/models",
      auth = "anthropic",
      console_url = "https://console.anthropic.com/settings/keys",
      route = {
        id = "anthropic",
        defaultInput = { "text" },
        models = { { id = "claude-sonnet-4-5", contextWindow = 1000000, maxTokens = 64000 } },
      },
    },
    {
      id = "openai",
      label = "OpenAI",
      env = { "OPENAI_API_KEY" },
      default_model = "gpt-5",
      models_url = "https://api.openai.com/v1/models",
      auth = "bearer",
      console_url = "https://platform.openai.com/api-keys",
      route = { id = "openai", defaultInput = { "text" }, models = { { id = "gpt-5" } } },
    },
  },
}

local function is_list(v)
  return type(v) == "table" and (v[1] ~= nil or next(v) == nil)
end

---Merge user options over defaults and validate.
---@param opts table|nil
---@return table
function M.resolve(opts)
  opts = opts or {}
  local cfg = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts)
  assert(
    cfg.layout == "right" or cfg.layout == "bottom" or cfg.layout == "float",
    ("ndsh: layout must be 'right', 'bottom' or 'float', got %q"):format(tostring(cfg.layout))
  )
  assert(type(cfg.width) == "number" and cfg.width > 0 and cfg.width < 1, "ndsh: width must be in (0, 1)")
  assert(type(cfg.height) == "number" and cfg.height > 0 and cfg.height < 1, "ndsh: height must be in (0, 1)")
  assert(type(cfg.input_height) == "number" and cfg.input_height >= 1, "ndsh: input_height must be >= 1")
  assert(is_list(cfg.keys.send), "ndsh: keys.send must be a list of key strings")
  assert(
    cfg.restore == "quit"
      or cfg.restore == "dashboard"
      or cfg.restore == "scratch"
      or type(cfg.restore) == "function",
    "ndsh: restore must be 'quit', 'dashboard', 'scratch' or a function"
  )
  assert(
    cfg.markdown_highlight == "syntax" or cfg.markdown_highlight == "treesitter",
    ("ndsh: markdown_highlight must be 'syntax' or 'treesitter', got %q"):format(
      tostring(cfg.markdown_highlight)
    )
  )
  assert(
    cfg.dsh.permission == nil
      or cfg.dsh.permission == "read-only"
      or cfg.dsh.permission == "workspace-write"
      or cfg.dsh.permission == "danger-full-access",
    ("ndsh: dsh.permission must be nil, 'read-only', 'workspace-write' or 'danger-full-access', got %q"):format(
      tostring(cfg.dsh.permission)
    )
  )
  assert(
    cfg.dsh.auto_approve == "off" or cfg.dsh.auto_approve == "sandbox" or cfg.dsh.auto_approve == "all",
    ("ndsh: dsh.auto_approve must be 'off', 'sandbox' or 'all', got %q"):format(
      tostring(cfg.dsh.auto_approve)
    )
  )
  assert(
    cfg.dsh.auto_approve == "off" or cfg.dsh.approval == true,
    "ndsh: dsh.auto_approve requires dsh.approval = true (the client must receive approval requests)"
  )
  return cfg
end

return M
