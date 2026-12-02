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

## Next

1. **Real session close/delete** — add `session/close` and `session/delete` to
   wire-plus. Today `:NDSHDelete` is client-side only: the wire agent keeps
   running until the runtime exits and the dsh store entry remains on disk.
   Close should cancel and drop the agent; delete should also remove the
   persisted session. Keep the local-delete fallback for stock runtimes.
2. **Release/install workflow** — cut `vX.Y.Z` tags and pin stable installs at
   `version = "^X.Y"`; keep the dev machine on `dir = ~/workspace/ndsh`.
   Document update → nvim restart (Lua modules are cached per process) and
   enable lazy's notify-only checker. ndsh has no tags today, so
   `:Lazy update` tracks every push to `main`.
3. **Approval diffs** — approval cards already correlate `tool/call`
   arguments via callId; render a real file-edit diff. Either enrich the
   approval request in wire-plus with the pending call arguments, or render
   from the correlated event (works today for edit/write arguments).
4. **Token-level streaming** — opt-in chunk notification so the chat writer's
   incremental `append()` can render per token. Larger wire-plus change;
   defer until the typewriter feel is wanted.
5. **Command catalog** — the sdk profile mounts only `compact`, `goal`, and
   `plan`; `export`, `feedback`, and `permission` resolve as plain prompts.
   Mount the provider plugins via the profile patch (spike the service deps)
   or expose `commands/list`; ndsh currently hardcodes the three for
   highlight/completion.
6. **Wire auth flows** — dsh has PKCE browser login and pi-ai authorization
   flows, but the SDK wire has no login method; ndsh detours through
   `dsh web`. Low priority.
7. **dsh upgrade** — current runtime is 0.2.2-rc.5. Re-evaluate 0.2.3 when a
   usable rc lands; re-verify the wire-plus patch and the action-card/fence
   rendering after the bump.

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

## QoL backlog (investigated, not scheduled)

1. **Input stalls while output lands** — not a race: Neovim's main loop is
   single-threaded, and every wire frame is decoded, logged, projected and
   written into the chat buffer inline in the job callback, so keystrokes
   wait for that work. Costs that stack: `log.short` runs `vim.inspect` on
   the whole frame before truncating it to 200 chars, and callers evaluate it
   eagerly (even when debug logging is off), so every event pays to inspect
   full tool results; at debug level every line is also written and flushed;
   large payloads go into one `nvim_buf_set_lines` and the markdown
   highlighter reparses/redraws synchronously; `apply_event` also re-pins the
   cursor and redraws after every event whenever the panel is open, even
   unfocused.
   Fix direction: bound `log.short` (inspect with a depth/size cap, buffered
   writes) and move rendering off the frame path — queue events, drain them on
   a scheduled tick with a time budget, and append large blocks in chunks so
   input can interleave.
2. **Auto-follow drags you out of history** — `apply_event` pins the chat
   cursor to the last line after every event whenever the conversation is
   open, with no follow-mode state, so reading history is impossible while a
   turn runs. Fix direction: follow only while the cursor is at the bottom
   (or the user explicitly returns with `G`); stop following when it moves
   up; re-arm on returning to the bottom or re-entering the chat window, and
   surface pending output in the winbar (e.g. "↓ new"). Cover with a smoke
   test: apply events while the cursor is at the top and assert the view stays
   put.
3. **Queued prompts are echoed too early** — sending while a turn runs works:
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
