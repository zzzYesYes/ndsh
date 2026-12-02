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
  (wire-plus v0.5.2); setup loads every stored provider key and can no longer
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

## Not planned

- **SDK model-catalog query**: superseded by live provider HTTP discovery,
  now the picker's source of truth.
- **Upstream fork/PR**: upstream does not accept external PRs; extensions live
  in [ndsh-dsh-wire-plus](https://github.com/zzzYesYes/dsh-wire-plus).
- **Store import**: parked (see
  `/home/zzz/.opencode/plan/ndsh-import-store-sessions.md`).
