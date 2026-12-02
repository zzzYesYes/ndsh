# Wire extensions: remaining gaps

ndsh consumes the dsh SDK protocol (`dsh --profile sdk`) as an external
client. Extensions live in
[ndsh-dsh-wire-plus](https://github.com/zzzYesYes/dsh-wire-plus), a cordis
plugin that subclasses the stock SDK server and is mounted in the sdk
profile's patch layer. Upstream does not accept external PRs, so this is the
extension channel; this document records gaps that still need a wire method or
a harness change, with the reason.

## Solved downstream (wire-plus)

- `session/set_model` (runtime-wide and optional per-session) and
  `session/set_default_model`; `session/query` accepts provider/model/effort
  for a session's first query.
- `session/history` (paged event read) — resume rebuilds the real transcript.
- `session/cancel` — interrupt the active turn.
- `session/grant-writable-root` — write access after `/cwd`.
- Route changes mark a new request series so the leading system prompt's
  `{{model}}` line is re-baselined (v0.5.2).

## Remaining

1. **Token-level streaming.** `agent/assistant-stream` chunks reach the Web
   Session-follow adapter, not SDK clients; they see output only when
   `assistant/message` commits. An opt-in chunk notification would unlock
   typewriter rendering — the chat writer's incremental `append()` already
   supports it.
2. **Session lifecycle.** No `session/close` or `session/delete`; client-side
   deletion leaves the wire agent running until the runtime exits and leaves
   the dsh store entry on disk. Next wire-plus candidate.
3. **Approval arguments/diffs.** The approval request carries toolName,
   callId, and reason; arguments arrive separately in `tool/call`. Correlating
   works in the common order, but enriching the request (or rendering the diff
   client-side from the call) would make edit approvals robust.
4. **Command catalog.** The sdk profile mounts only `compact`/`goal`/`plan`;
   `export`, `feedback`, and `permission` resolve as plain prompts. Mount the
   provider plugins via the profile patch (spike the service dependencies) or
   expose `commands/list`; ndsh hardcodes the three for highlight/completion.
5. **Auth flows.** dsh has PKCE browser login and pi-ai authorization flows,
   but no wire login method; ndsh detours through `dsh web`. Low priority.

## Not needed

- **Model catalog query.** The live provider `/models` HTTP scan is now the
  picker's source of truth (60-second cache); the SDK does not need to expose
  it.

## Until then

- Model switching is live per session via wire-plus; stock runtimes still
  restart the runtime.
- Resume rebuilds the historical transcript from `session/history`.
- Assistant output renders per committed message, not per token.
