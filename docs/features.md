# ndsh features

The full inventory: what ndsh does, and the key or command that drives it.
Global keys are user config (`keys` in `setup()`, all nil by default) — the
`<leader>an*` bindings below are the README example, not defaults.
Panel-local keys are buffer-local to the panel and stable.

## Panel

The panel is two ordinary windows: message pane (readonly transcript) over
input pane. Layout adapts: with no file buffer up (empty window, dashboard,
scratch) it takes over the whole tab; with code buffers open it docks
(`layout = "right" | "bottom" | "float"`, `width`/`height` fractions).
Closing a full-tab takeover restores what was there — dashboards and other
wipe-hidden buffers are preserved across cycles — or quits like `:q` on the
last window (`restore = "quit" | "dashboard" | "scratch" | fun(win)`).

| Action | Key / command |
|---|---|
| Toggle the panel | `toggle` key, `:NDSHToggle` |
| Open / close explicitly | `:NDSHOpen` / `:NDSHClose` |
| Close panel (from pane) | `q` in the message pane |
| Jump to input | `i` in the message pane |

The transcript auto-follows streaming output only while the cursor is at
the bottom: scroll up to read history mid-turn and the view holds (the
winbar shows `↓ new` for pending output); pressing `G`, leaving the pane,
or sending a prompt resumes following.

## Sessions

One runtime multiplexes any number of conversations, each with its own
transcript, status, and wire session. Sessions are provisional until their
first message — toggling around never fills the store with empties. Names
auto-title from the first prompt (a `/rename`d name is kept).

| Action | Key / command |
|---|---|
| New session | `new_session` key, `:NDSHNew [name]`, `/new [name]` in the input |
| Session navigator | `sessions` key, `:NDSHSessions` — telescope preview shows the transcript tail; `<C-d>` deletes the entry (confirm) |
| Resume last session | `resume` key, `:NDSHResume` |
| Rename | `:NDSHRename [name]`, `/rename <name>` |
| Delete current | `:NDSHDelete` — falls back to the next session, or a fresh provisional one; with wire-plus ≥ v0.6.0 the wire session is cancelled/disposed and its persisted store entry removed (stock runtimes: local-only) |

Sessions persist across nvim restarts: the registry (`sessions.json`) plus a
rendered transcript per session (`transcripts/<id>.md`) beside the store.
Restored sessions return detached; activating one reloads its transcript and
resumes the wire session with full context — dsh resolves stored sessions
across project directories, so resume works from any cwd. The message-pane
winbar shows the SESSION's recorded cwd, right-aligned with its current git
branch (never nvim's process cwd, so they can never disagree); `/cwd [dir]`
moves a session — default nvim's cwd — persisted on
the wire (`session/working-directory/set`) and re-asserted on resume. A
session the agent moves itself (its `working_directory` tool) is followed
too: the `working-directory/change` event updates the registry and winbar,
and the new directory is granted as a sandbox write root, since dsh resolves
workspace-write against the session's immutable header cwd. With wire-plus
installed (automatic on the managed runtime), the transcript is rebuilt from
the wire session's durable event log (`session/history`) — real events
replayed through the real projection, restoring folds, tool states, plan
mode, and the context meter; the file copy stays as the instant path
(navigator preview) and the stock-runtime fallback. Replay suspends
markdown parsing and creates folds once at the end, so large sessions
resume fast. The transcript highlighter is fixed for the conversation's
lifetime by `markdown_highlight`: `"syntax"` (default) uses lazy legacy
markdown, while `"treesitter"` is richer but parses the whole transcript
when attached — a one-time hitch on very large resumes, not a mid-session
switch.

## Transcript navigation

| Action | Key / command |
|---|---|
| Scan messages | `messages` key, `:NDSHMessages`, `s` in the message pane — telescope picker, fuzzy on full text, live preview |
| Grep transcript | `grep` key, `:NDSHGrep` — live ripgrep over a temp mirror of the pane; selecting jumps to the matching transcript line |
| Next / previous block | `J` / `K` in the message pane — lands on block headers, folds stay closed; one way, no wrap |
| Folds | `<Tab>` / `za` toggle, `zR` / `zM` open/close all |
| Search | `/` (native) |

## Models and reasoning

`:NDSHConnect` picks a provider, stores its API key (owner-only at
`stdpath("data")/ndsh/credentials.json`), and offers the provider's live
model catalog (fetched over HTTP; free text fallback). `:NDSHModel` switches
models — the active route, configured `dsh.models`, each connected
provider's **live catalog** (the source of truth, cached for 60 seconds),
and an "other model…" free-text entry per connected provider. A stale
route/stored model is not offered just because it was used before; if a
live scan fails, the managed route's declared models and the stored model
are shown as fallbacks with a warning. If the provider no longer lists the
active model, it stays visible marked `current (not in catalog)`.
`:NDSHReasoning` switches reasoning effort (`off`/`low`/`high`/`max` on the
DeepSeek adapter; `auto` = adapter default).

Both switch the **active session only**: each session records its own route
and effort in the harness log, so two chats can run different models at the
same time. The pick applies instantly (wire-plus `session/set_model` with a
sessionId), without restarting the runtime; a running turn finishes on the
old route and the next turn uses the new one. A route picked before the
first message rides that first query, so the first step already uses it.

With a bang (`:NDSHModel!` / `:NDSHReasoning!`), or with no session open,
the pick changes the runtime default and every live session instead. A
bang model switch moves every session to that model; a bang effort switch
changes only the effort, preserving each session's model.

Per-session routes and efforts survive nvim restarts: ndsh persists them in
the session registry and re-applies them after resume (the stock resume
re-selects the initialize route first). A runtime without wire-plus v0.5
degrades to the runtime-wide path with a notice.

A switch also refreshes the model name in the leading system prompt. On
`in-history` routes (DeepSeek) a continuation otherwise only appends prompt
updates, leaving the first prompt naming the old model; wire-plus starts a
fresh request series on a route change (and on the resume re-apply), which
re-baselines that first prompt with the current model.

The input pane winbar shows agent status, model, and reasoning effort on the
left (`idle · deepseek-flash · high`); right-aligned are the plan-mode state
and context usage (`plan · 12k/128k · 10%`). The message pane's winbar carries the
session name plus, right-aligned, the session cwd and current git branch;
long names, paths, and branches are shortened with an ellipsis to fit the
window. The `plan` text is highlighted
(`NDSHModePlanActive`) when plan mode is on and greyed out
(`NDSHModePlanInactive`) when off.

## Input pane

`<C-s>` sends (insert and normal mode; `keys.send`); insert `<CR>` is a plain
newline, normal `<CR>` sends. `/` offers `<C-x><C-u>` completion with live
highlighting for local (`/new`, `/rename`) and runtime (`/compact`, `/goal`,
`/plan`) commands. `keys.tabnext`/`tabprev` can remap buffer-style tab keys
to real tabpages inside the panel.

## Plan mode

`/plan` toggles plan mode (state-aware: it becomes `/plan off` on the wire
when already active — no manual "off" typing); `/plan on|off` still forces
a state. The winbar's `plan` text lights up when on and greys out when off.
Wire commands (`/plan`, `/goal`, `/compact`) render as
dim notices, never as user messages. `keys.plan_toggle` (e.g. `<S-Tab>`)
optionally binds an input-pane toggle in insert and normal mode.

## Interrupt a turn

`Esc` (normal mode, either pane) cancels the running turn — opencode-style.
The wire settles it as an aborted turn with a dim "turn cancelled" notice
and the status returns to idle. This rides on `session/cancel`, which the
stock SDK server does not expose: ndsh installs
[ndsh-dsh-wire-plus](https://github.com/zzzYesYes/dsh-wire-plus), a small
cordis plugin that subclasses the stock server, and mounts it in the sdk
profile in place of the stock server (setup does this automatically in the
background when the managed bootstrap runtime is in use; a stock runtime
just declines the method with a notify).

## Approvals and questions

Tool approvals (`dsh.approval`) and structured user questions
(`dsh.user_questions`) arrive as server requests answered through `vim.ui`:
allow once / reject / cancel, with the tool's arguments shown when the
`tool/call` event arrived first. Dismissing is never an approval.

dsh's sandbox asks for approval when a confined command needs to write
outside the session's working directory (`escalate sandbox to
danger-full-access`). `dsh.auto_approve = "sandbox"` answers those
automatically (logged at info, no prompt); `"all"` answers every approval;
`"off"` (the default) asks. `dsh.permission` selects the sandbox mode for
**new** sessions (`read-only`, `workspace-write`, `danger-full-access`);
resumed sessions keep the mode recorded in their session log. The SDK wire
has no live permission-preset switch, so a mode change applies on the next
runtime start, and existing sessions keep their logged mode.

The input winbar shows the effective enforcement compactly: sandbox mode and
approval policy (`ww·ask`, `full·never`), with `ask+` when sandbox
escalations are auto-allowed and `auto` when every approval is. `full` and
`never` are warning-highlighted.

Live switching: `:NDSHPermission` (or `keys.permission`, e.g.
`<leader>anp`) opens the runtime's permission-preset picker and switches the
active session through `wire-plus` v0.5.4's `session/set_permission`; the
session's `sandbox/mode`/`approval/policy` events update the winbar. A
preset argument (`:NDSHPermission danger-full-access`) switches directly.
Stock runtimes and older wire-plus builds show a notice and keep the
restart-based path.

`:NDSHApproval` (`keys.approval`, e.g. `<leader>ana`, or `/approval`) picks
the approval mode: `ask` prompts, `ask+` auto-allows sandbox escalations
while prompting the rest, `auto` auto-allows every approval, `never` rejects
every approval ask. The last three are ndsh client-side auto-approval on top
of dsh's `ask` policy; `never` is dsh's reject-all policy. Switching modes
updates `dsh.auto_approve` in memory (until nvim restarts) and the sandbox
mode stays as-is, so the permission preset becomes `custom`. The winbar
shows the resulting pair (e.g. `full·ask+`). This needs wire-plus v0.5.5.
`:NDSHPermission` / `/permission [preset]` switches the sandbox/approval
preset; the approval mode can then be refined independently.

Option questions always end with a "Type your own answer…" entry for free
text, and `multiSelect` questions open a telescope multi-picker (`<Tab>`
marks, `<CR>` confirms; a plain `vim.ui.select` fallback stays
single-select).

## Defaults and precedence

A **new** session does not inherit the active session's route; it uses the
runtime default, resolved when the runtime starts:

| Value | Resolution (first wins) |
|---|---|
| Model/provider | explicit `setup({ dsh = { provider = ..., model = ... } })` → `credentials.json` `_current` → `deepseek-official`/`deepseek-flash` |
| Reasoning effort | explicit `dsh.reasoning_effort` → `_current.reasoning_effort` → adapter default (`auto`) |

Setting **either** `dsh.provider` or `dsh.model` makes the stored route
(provider, model **and** effort) ignored; set both to pin the startup
route. `:NDSHModel!` / `:NDSHReasoning!` update the live runtime default
and rewrite `_current`, so they change the default for new sessions and
future nvim runs. Without the bang, only the active session changes; its
route/effort is persisted in `sessions.json` and re-applied on resume. A
resumed session also keeps its logged `sandbox/mode` / `approval/policy`,
which outrank deployment defaults.

| Value | Resolution |
|---|---|
| Sandbox mode | `dsh.permission` → `dsh.env.DSH_PERMISSION_MODE` → inherited shell env → profile default `workspace-write`; read at runtime start, **new sessions only** |
| Approval policy | derived by the sdk profile: `danger-full-access` → `never`, otherwise `ask` |
| `ask+` / `auto` | ndsh `dsh.auto_approve` (`"off"`/`"sandbox"`/`"all"`), process-wide client-side; live changes are in memory until nvim restarts |
| Permission preset | profile `permission.presets` + `defaultPreset`; live `/permission`; an independent approval switch derives `custom` |

`:NDSHPermission` / `/permission [preset]` switch a preset live (wire-plus
0.5.4+); `:NDSHApproval` / `/approval [ask|ask+|auto|never]` switch the
mode (wire-plus 0.5.5+). Keys are all nil by default and only come from
`setup()`.

## Usage

`/usage` (or `:NDSHUsage`) prints two transcript notices: a session token
summary (billed input/output totals plus current context fill, always
available from the wire) and the provider's account balance. Balance APIs
are provider-specific; `provider_api.lua` ships adapters for DeepSeek (CNY,
topped-up/granted breakdown) and Kimi platform keys (USD, cash/voucher).
The Kimi Code plan exposes no public quota endpoint (the console and the
official CLI's local backend serve it), so its balance line says so plainly
— the session summary still works. Providers may override with
`balance = { url, parse }` in config.

## Connecting providers

`:NDSHConnect` lists the configured providers. DeepSeek offers two paths:
pasting an API key (masked entry, validated against the model catalog
before storing, with the console URL in the prompt) or browser login, which
boots the managed runtime in web profile so you can complete the account
login in the browser; the token persists in the dsh profile and needs no
API key afterwards.

**Multi-provider via pi-ai routes.** The runtime's pi-ai adapter ships ~25
provider routes (moonshotai, moonshotai-cn, anthropic, openai, google,
groq, mistral, openrouter, xai…) but mounts dormant until a route is
configured. ndsh manages that for you (`lua/ndsh/routes.lua`): connecting a
route provider writes the route into a marked block of
`~/.dsh/profiles/sdk/cordis.patch.yml` (source of truth: `routes.json`
beside the credentials store; your own patch content is untouched), and
picking a discovered model in `:NDSHModel` auto-declares it on the route.
Presets included: Kimi `kimi.ai` and Kimi `kimi.com` — independent
platforms with independent keys, pick the one matching where your key was
created — Anthropic, and OpenAI. More presets are one table entry away.

## Runtime

The runtime connects at plugin load and when the panel opens
(`dsh.auto_connect`). Resolution order: `dsh.cmd`, `dsh` on `$PATH`, the
managed bootstrap runtime, then `~/workspace/deepseek-harness` via pnpm.
With nothing resolvable, first use offers to download a pinned Node.js
(`dsh.node_version`) and `@deepseek-ai/dsh` (`dsh.version`) into
`stdpath("data")/ndsh/bootstrap`; `:NDSHInstallRuntime` repeats or repairs
it. `:NDSHStop` / `:NDSHRestart` manage the process; `:NDSHLog` shows its
captured stderr.

## Configuration reference

`setup({})` fields (see `:help ndsh-config` for details):

| Field | Default | Meaning |
|---|---|---|
| `layout` | `"right"` | `"right"` \| `"bottom"` \| `"float"` dock (empty tabs always take over) |
| `width` / `height` | `0.4` / `0.3` | dock size as a fraction of the editor |
| `input_height` | `8` | input pane rows |
| `keys` | all nil | see above; `send` defaults to `{ "<C-s>" }` |
| `restore` | `"quit"` | takeover-close behavior: `"quit"` \| `"dashboard"` \| `"scratch"` \| `fun(win)` |
| `store_path` | nil | credentials/session store location |
| `persist_sessions` | `true` | registry + transcripts survive restarts |
| `markdown_highlight` | `"syntax"` | `"syntax"` lazy legacy markdown, or `"treesitter"` richer but with a full-buffer parse on attach |
| `dsh.cmd` | nil | explicit runtime argv |
| `dsh.auto_connect` | `true` | connect at plugin load |
| `dsh.provider` / `dsh.model` | deepseek | active route |
| `dsh.models` | `{}` | extra routes for `:NDSHModel` |
| `dsh.reasoning_effort` | nil | effort at initialize; nil = server default |
| `dsh.reasoning_efforts` | off/low/high/max | picker choices for `:NDSHReasoning` |
| `dsh.version` / `dsh.node_version` | pinned | managed bootstrap versions |
| `dsh.approval` / `dsh.user_questions` | `true` | server request bridges |
| `dsh.permission` | nil | sandbox mode for new sessions; nil keeps dsh's default |
| `dsh.auto_approve` | `"off"` | `"sandbox"` auto-allows sandbox escalations, `"all"` every approval |
| `dsh.env` | `{}` | extra runtime environment |
