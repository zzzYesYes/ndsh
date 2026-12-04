# TODO

Remaining work, roughly in priority order. What already exists is inventoried
in `docs/features.md`; wire-level gaps and their rationale live in
`docs/upstream-sdk-plan.md`.

## Shipped (recent)

- Live per-session model and reasoning-effort switching; first-query routes;
  runtime-wide default (`session/set_model`, `session/set_default_model`,
  `session/query#route`).
- Session history read/replay (`session/history`), resume transcript rebuild;
  turn cancellation (`session/cancel`); sandbox write grants
  (`session/grant-writable-root`).
- Winbar model/effort/cwd per session; the context meter counts cached +
  uncached prompt tokens; `/usage` shows cache reads.
- Model picker uses each connected provider's live catalog (60s cache);
  route/stored models are fallbacks only when the scan fails.
- Route changes re-baseline the leading system prompt's model name
  (wire-plus v0.5.3); setup loads every stored provider key and can no longer
  wipe the managed route block.
- Plan mode reconciles from the session log on resume; J/K header navigation,
  blank separation after tool/thinking blocks, one-line tool folds.
- Transcript follow mode: streaming output pins the view only while the
  cursor is at the bottom; scrolling up holds the reading position (`↓ new`
  winbar marker), and returning to the bottom (`G`), leaving the transcript
  pane, sending a prompt, or reopening the panel re-engages. Fixed a latent
  WinClosed race the tests exposed: a stale scheduled handler from an
  earlier close could tear down a freshly reopened panel.
- Real session close/delete via wire-plus v0.6.0: `session/close` cancels
  and disposes the wire agent immediately, `session/delete` also removes
  the persisted dsh store entry; stock runtimes keep the local-only
  fallback.
- Session directory follows the agent: a logged `working-directory/change`
  (the `working_directory` tool) updates the winbar and registry and grants
  the new directory as a sandbox write root; resume replays it instead of
  re-asserting the old one.

## Next

1. **Release/install workflow** — cut `vX.Y.Z` tags and pin stable installs at
   `version = "^X.Y"`; keep the dev machine on `dir = ~/workspace/ndsh`.
   Document update → nvim restart (Lua modules are cached per process) and
   enable lazy's notify-only checker. ndsh has no tags today, so
   `:Lazy update` tracks every push to `main`.
2. **Approval diffs** — approval cards already correlate `tool/call`
   arguments via callId; render a real file-edit diff. Either enrich the
   approval request in wire-plus with the pending call arguments, or render
   from the correlated event (works today for edit/write arguments).
3. **Command catalog** — the sdk profile mounts only `compact`, `goal`, and
   `plan`; `export`, `feedback`, and `permission` resolve as plain prompts.
   Mount the provider plugins via the profile patch (spike the service deps)
   or expose `commands/list`; ndsh currently hardcodes the three for
   highlight/completion.
4. **Multi-agent control center (ACP)** — the target is bigger than
   dsh-native sessions: ndsh should manage agents running in DIFFERENT
   harnesses. ACP (Agent Client Protocol, JSON-RPC over stdio) is becoming
   the interop standard, and proprietary models increasingly bind to their
   own harnesses (Claude Code, Gemini CLI, Codex, …), so a dsh-only client
   cannot be the whole story. dsh itself already ships an ACP SERVER
   (@deepseek-ai/dsh-acp, "automation-only ACP server for driving dsh
   agents over JSON-RPC stdio"), so dsh agents are already drivable by any
   ACP client — ndsh would be that client for dsh AND foreign harnesses.
   Direction: add an ACP-client backend beside the dsh wire-plus runtime —
   one conversation registry with multiple backends, each backend
   normalizing prompt/stream/approval/cancel into ndsh's projection ops,
   the winbar carrying the harness badge, the session navigator
   aggregating all backends. Keep wire-plus for dsh-native depth
   (history, per-session routes, permission presets); use ACP wherever it
   is the harness's own protocol. Milestones: (a) spike an ACP stdio
   client against one external harness; (b) normalize its event model into
   projection ops; (c) multi-backend registry + navigator. Related, cheaper
   precursor: dsh-native subagent visibility — the stock wire already emits
   subagent.started/finished and child session.event streams, all dropped
   today; render them as inline markers / collapsible blocks in the parent
   conversation.
5. **Wire auth flows** — dsh has PKCE browser login and pi-ai authorization
   flows, but the SDK wire has no login method; ndsh detours through
   `dsh web`. Low priority.
6. **dsh upgrade** — current runtime is 0.2.2-rc.5. Re-evaluate 0.2.3 when a
   usable rc lands; re-verify the wire-plus patch and the action-card/fence
   rendering after the bump.
7. **Token-level streaming (deferred, not urgent)** — opt-in chunk
   notification (`agent/assistant-stream` → `session/stream`) so the chat
   writer's incremental append can render per token. Larger wire-plus
   change (v0.6.0) plus a `stream` option, writer tail-line appends and
   commit-reconcile in ndsh; the full design is captured in the session of
   2026-12-04. Pick it up only if the typewriter feel is wanted.

## Perf: resume replay (fixed)

- **History replay pinned the cursor after every event.** Resuming
  `ndsh-6-5537` spent **91 s** between the last `session/history` response
  and the following `session/working-directory/set` (log 16:36:07 → 16:37:38;
  ~1.4k events, ~4 MB, 17.5k transcript lines). Measured: replaying 300
  events through the real writer took **6.0 s** with the per-event
  `nvim_win_set_cursor` and **0.10 s** without it; with treesitter attached
  and a change pending, one `nvim_win_set_cursor` costs **17–66 ms** (vs
  0.01 ms for `vim.fn.cursor()`), so the pin dominated.
- The tree now brackets replay with `chat.begin_replay`/`end_replay`
  (treesitter suspended, folds queued), skips the pin and chrome in
  `apply_event`, and scrolls once at the end. Verified on the repaired
  session: **3.9 s** end-to-end (runtime boot + resume + history), 18,973
  lines, 452 folds; the raw replay measured **25 ms**.
- **Markdown highlighting is a global config choice.** `markdown_highlight`
  defaults to `"syntax"`: legacy markdown, highlighted lazily by viewport.
  `"treesitter"` is opt-in and richer, but attaching it parses the whole
  transcript once (~520 ms on 17.5k lines) — a hitch on large resumes, not a
  mid-session switch. Live growth is incremental in either mode. Header/tool
  extmarks are independent of the choice.

## Perf: input stalls while output lands (fixed)

- **Root cause:** Neovim's main loop is single-threaded, and every wire frame
  was decoded, logged, projected and written into the chat buffer inline in
  the job callback, so keystrokes waited behind that work. Costs that
  stacked: `log.short` ran `vim.inspect` on the whole frame before
  truncating it to 200 chars, and callers evaluated it eagerly (even with
  debug logging off); at debug level every line was also written and
  flushed per frame; `apply_event` re-pinned the cursor and redrew after
  every event.
- **Logging is now lazy, bounded and buffered.** Callers pass raw values and
  the level gate returns before any formatting (measured: eager inspect of a
  20 KB frame cost **0.34 ms per frame**; the gated call is now ~0). When
  debug IS on, `log.short` uses a bounded serializer (depth 2, 160 chars per
  string, 1 KB total) instead of `vim.inspect` — **0.001 ms** on the same
  frame, and immune to payload size. Writes batch and flush on a 250 ms
  timer (errors and VimLeavePre flush eagerly).
- **Rendering moved off the frame path.** `_route_event` only enqueues; a
  scheduled drain projects and renders with an **8 ms budget per tick**,
  rescheduling leftovers so input interleaves. Cursor pinning / unread
  marking happen once per tick per conversation (`conv:after_events`), not
  per event. Approval and user-question prompts flush the queue first, so
  callId correlation still sees the tool/call event; turn/end transcript
  saves moved into the drain, and VimLeavePre flushes before saving.
- Covered by smoke tests: routed events render nothing inline, the drain
  applies them and pins once, unknown-session events drop quietly, and a
  queued turn/end persists the transcript.
- Remaining bound: a single pathological event (e.g. one multi-MB tool
  result) still renders inside one tick; chunking a single op is not done.

## QoL backlog (investigated, not scheduled)

1. **Queued prompts are echoed too early** — sending while a turn runs works:
   dsh queues the prompt as a follow-up turn (`agent.followup`), but `_on_send`
   renders the user block immediately. The running turn's remaining output
   then lands below it, so the queued prompt visually rolls up ahead of
   output produced before it was admitted, and a cancelled turn discards the
   queued follow-up while its echo stays behind. Fix direction: mark the
   prompt pending and render it only when the wire `user/message` (source kind
   "user") arrives — the live/projection split that currently hides that
   event must flip together — or keep the local echo as a distinct "queued"
   block with an indicator, and retire it when the queue is discarded
   (abort/runtime stop).

2. **Markdown tables render as raw pipes** — cosmetic: the transcript shows
   tables verbatim (`| a | b |` with uneven columns). Neither highlighter
   helps — legacy `syntax` and treesitter both only color, never lay out;
   fixing it means a writer-level transform in chat.append (detect
   header/separator/row blocks, pad cells to display width, fence-tracked so
   example tables in code blocks stay verbatim). Parked 2026-12-04: judged a
   cosmetic limit of showing markdown in nvim, not ndsh functionality.

## Robustness (deferred)

1. **Binary tool output lands in the transcript verbatim.** A `bash` result
   that `cat`-ed a 20 KB ELF binary put NUL bytes into the chat buffer, and the
   transcript save then died with `E974: Expected a Number or a String, Blob
   found` — a Lua string containing NUL becomes a Blob across the Lua->Vim
   boundary, and `writefile()` rejects Blobs inside a List. The buffer itself
   is fine: it stores and redraws the line, so this is a persistence bug, not a
   rendering one. `persist.to_lines` now strips NULs and stringifies
   non-strings, so a save can no longer abort, but the bytes still reach the
   file as one unreadable line and are replayed on resume.
   Fix direction: detect non-text tool results at render time (NULs present, or
   a high ratio of non-printable/invalid-UTF-8 bytes) and substitute a
   placeholder such as `[binary output, 20 KB — not shown]`; optionally cap the
   length of a single rendered line. Low priority: it takes a tool that emits
   binary, no data is lost anymore, and the current cost is one garbage line
   plus its tokens.

## Perf: live rendering of long transcripts (suspected)

1. **Nvim itself may struggle to render a very long chat buffer.** This session
   reached ~15k lines / ~900 KB of transcript, and the suspicion is that the
   cost sits in nvim's rendering path rather than on the wire: syntax
   highlighting over the buffer, extmarks (headers, tool folds, approval
   cards), fold/sign recomputation, and full redraws after every append, all
   scaling with line count. Known data point: attaching treesitter to a
   17.5k-line transcript costs ~520 ms once (see above); `markdown_highlight =
   "syntax"` skips that parse but still highlights per viewport.
   Measure before changing anything: keystroke-to-echo latency and scroll
   redraw time at 5k / 10k / 20k lines, highlighting off vs syntax vs
   treesitter, folds on vs off; profile a large append and a scroll burst with
   `:profile`. Fix direction if confirmed: bound what the buffer holds (render
   the tail only and page older content in on demand, or move history to a
   separate read-only buffer), keep highlighting viewport-local, create
   extmarks lazily. Low priority until measured — resume replay is already
   gated and fast.

## Token economy (deferred)

1. **Cut read/grep output, not just bash.** rtk 1.3.0 plus
   `dsh-rtk-minimal` are installed in the sdk profile (machine-local, not
   repo state; rollback with `dsh plugin --profile sdk remove
   dsh-rtk-minimal`). The plugin only rewrites the `bash` tool
   (`exec.name == "bash"`); dsh's native `read`/`grep` results bypass it,
   and those are the largest remaining token source. Options, cheapest
   first: tune the native `spill-policy` (`maxInlineTokens` 12500 → ~10000)
   and `tool-result-pruner` (8192/4096/1024 → 6144/3072/768) in
   `~/.dsh/profiles/sdk/cordis.patch.yml`; or write a no-peer
   `tools/post-execute` head/tail compressor that defers to spill. Plugin
   candidates are not clean fits: `@wingsbutterfly/dsh-rtk` compacts
   bash/read/grep but needs `@deepseek-ai/{cordis,dsh-tools,dsh-commands,
   dsh-system-prompt}` (missing from the sdk profile, peers off),
   `dsh-rtk-workbench` imports cordis and targets the web UI, `dsh-sift`
   pins `<0.2`, and `dsh-sieve` pins `0.2.1-rc.*`. Measure with
   `rtk gain` and real usage first; bash output is only part of the bill.

## Not planned

- **SDK model-catalog query**: superseded by live provider HTTP discovery,
  now the picker's source of truth.
- **Upstream fork/PR**: upstream does not accept external PRs; extensions live
  in [ndsh-dsh-wire-plus](https://github.com/zzzYesYes/dsh-wire-plus).
- **Store import**: parked (see
  `/home/zzz/.opencode/plan/ndsh-import-store-sessions.md`).
