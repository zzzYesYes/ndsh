# TODO

Next steps for ndsh, roughly in priority order.

## Done: docs + session UX batch

README rewritten in the standard plugin shape with docs/features.md as the
detailed inventory; CI runs all six suites; sessions auto-title from the
first prompt and stay provisional until it; the navigator previews
transcript tails and deletes entries with <C-d>; the reasoning-effort
picker and winbar indicator ship with per-route persistence.

## Release + install workflow

- **Tagged releases**: cut `vX.Y.Z` tags and point stable installs at
  `version = "^X.Y"` so `:Lazy update ndsh` only moves between releases
  instead of every push to `main`; keep the dev machine on
  `dir = "~/workspace/ndsh"` so edits need no Lazy update. Document the
  update → restart cycle (Lua modules are cached per process) and enable
  lazy's notify-only `checker` so release availability is visible.

## Rendering

- ~~Multi-select user questions~~ — shipped: custom-answer entry on every
  option list, telescope multi-picker for multiSelect, single-select
  fallback otherwise.
- **Approval diffs**: the card shows tool arguments via tool/call
  correlation; rendered diffs for file edits need the arguments on the
  approval request itself (upstream).

## Upstream (fork of deepseek-harness)

Per docs/upstream-sdk-plan.md, in priority order:

1. ~~Mid-session model switch (`session/set_model`)~~ — shipped via
   wire-plus v0.5: runtime-wide or per-session selection, plus a route
   carried on the first query. ndsh switches the active session live.
2. Session history read (`session/history`) — unblocks transcript rebuild
   after resume.
3. Token-level streaming notification — unblocks typewriter rendering;
   the chat writer's incremental `append()` path is ready for it.
4. Model catalog query — replaces the HTTP discovery in
   lua/ndsh/models_catalog.lua.
5. Command catalog — upstream PR to mount the full builtin set in the sdk
   profile, or a profile patch today.
6. `session/close` + `session/delete` — real deletion, not just detach.
7. Approval requests carrying tool arguments/diffs — unblocks richer
   approval cards without callId correlation.
8. ~~Turn cancellation on the SDK wire~~ — shipped via
   [ndsh-dsh-wire-plus](https://github.com/zzzYesYes/dsh-wire-plus): a
   cordis plugin subclassing the stock SDK server, mounted in place of it
   via the profile patch layer. Esc cancels the running turn. Ships
   session/cancel, session/history (transcript rebuild on resume: real
   events replayed through the projection, restoring folds, tool states,
   plan mode and the context meter), and session/set_model (runtime-wide
   and per-session, plus session/query route). Next wire-plus candidate:
   approval requests carrying tool arguments/diffs.
9. ~~Runtime adapters beyond deepseek-official~~ — solved differently:
   the pi-ai adapter ships ~25 provider routes dormant; ndsh manages them
   programmatically (lua/ndsh/routes.lua writes the sdk profile patch).
   Remaining polish: richer presets (routes declare models by hand; ndsh
   presets carry defaults and auto-extend discovered models), more balance
   adapters per route, `dsh.models` route awareness.
10. SDK-wire auth flows: dsh has PKCE browser login (dsh-deepseek-account)
    and pi-ai registers authorization flows, but the SDK wire exposes no
    login method — ndsh's browser login detours through `dsh web`.
