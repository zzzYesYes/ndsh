#!/usr/bin/env python3
"""Fake dsh SDK runtime for ndsh integration tests.

Speaks the SDK wire protocol (ndjson JSON-RPC) over stdio. On session/query
it emits a scripted event sequence for the queried session id. A prompt
containing "approve" triggers a server-to-client approval/request before the
tool events, and the tool result echoes the granted outcome.

Like real dsh, wire sessions persist across processes: with FAKE_DSH_STORE
set, session/query records the session id in that file and session/resume
accepts any recorded id (plus "persisted-*" fixture ids), so a restarted
runtime resumes earlier sessions instead of starting fresh. session/close
and session/delete record their ids in <store>.closed / <store>.deleted.
With FAKE_DSH_STOCK set the fixture advertises no wire-plus marker at all
(stock runtime fallback paths).
"""
import json
import os
import sys
import time

seq = 0

# Per-session plan mode, toggled by bare /plan like the real runtime.
plan_state = {}

# Sessions opened this process (query or resume); set_model without a
# sessionId re-routes them all.
live_sessions = set()

# Route per session (provider, model, effort), set by initialize, a query
# carrying a per-session route, or set_model. The real harness records the
# selection in the session log; the fake keeps it in memory.
default_route = ("fake", "fake-v1", None)
session_routes = {}
session_presets = {}

STORE = os.environ.get("FAKE_DSH_STORE")
STOCK = os.environ.get("FAKE_DSH_STOCK")

# Directory an agent-initiated working_directory move reports. The real
# runtime logs working-directory/change and leaves permission roots fixed.
MOVED_CWD = os.environ.get("FAKE_DSH_MOVED_CWD", "/tmp/ndsh-moved")


def stock_mode():
    # Stock advertisement can be flipped per boot: integration restarts the
    # runtime after creating the marker file. A booted process's caps are
    # fixed, matching a real runtime.
    return STOCK or (STORE and os.path.exists(STORE + ".stock"))


def known_sessions():
    if not STORE:
        return set()
    try:
        with open(STORE) as f:
            return set(line.strip() for line in f if line.strip())
    except OSError:
        return set()


def mark_known(session_id):
    if not STORE:
        return
    with open(STORE, "a") as f:
        f.write(session_id + "\n")


def send(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def notify(method, params):
    send({"jsonrpc": "2.0", "method": method, "params": params})


def event(session_id, ev_type, data):
    global seq
    seq += 1
    ev = {"type": ev_type, "seq": seq, "time": 0, "data": data}
    if STORE:
        # File-backed event log, like real dsh's per-session store: serves
        # session/history across process restarts.
        with open(STORE + ".events", "a") as f:
            f.write(json.dumps({"sessionId": session_id, "event": ev}) + "\n")
    notify("session.event", {
        "sessionId": session_id,
        "event": ev,
    })


def history_of(session_id):
    if not STORE:
        return []
    events = []
    try:
        with open(STORE + ".events") as f:
            for line in f:
                rec = json.loads(line)
                if rec["sessionId"] == session_id:
                    events.append(rec["event"])
    except OSError:
        pass
    return events


def recorded_route(session_id):
    """Last model/selection in the session log, like the real projection."""
    route = None
    for ev in history_of(session_id):
        if ev["type"] == "model/selection":
            d = ev["data"]
            route = (d["provider"], d["model"], d.get("reasoningEffort"))
    return route


def text_block(text):
    return [{"type": "text", "text": text}]


def run_query(msg, explicit_route=None):
    params = msg["params"]
    session_id = params["sessionId"]
    live_sessions.add(session_id)
    text = "".join(b.get("text", "") for b in params["contentBlocks"])
    route = explicit_route or session_routes.get(session_id) or default_route
    provider, model, effort = route

    send({"jsonrpc": "2.0", "id": msg["id"], "result": {"kind": "prompt", "messageId": "m-1"}})
    notify("session.status", {"sessionId": session_id, "status": "running"})
    if explicit_route is not None:
        # wire-plus applies the route to the session before the query.
        selection = {"provider": provider, "model": model}
        if effort:
            selection["reasoningEffort"] = effort
        event(session_id, "model/selection", selection)
    event(session_id, "turn/start", {"turn": 1})
    # Session enforcement knobs, like a fresh real session's seed events.
    event(session_id, "sandbox/mode", {"mode": "workspace-write"})
    event(session_id, "approval/policy", {"policy": "ask"})
    event(session_id, "user/message", {
        "content": text_block(text), "source": {"kind": "user"},
    })
    event(session_id, "request/context", {
        "provider": provider, "model": model, "contextWindow": 128000,
    })
    if text.startswith("/plan"):
        # Bare /plan only enters plan mode; /plan off leaves. Matches the
        # real runtime: no toggle on the wire.
        stripped = text.strip()
        active = stripped != "/plan off"
        plan_state[session_id] = active
        event(session_id, "plan/mode", {"active": active})
    if "relocate" in text:
        # The agent moved the session itself (working_directory tool). The
        # harness logs the move; clients follow it in chrome and registry.
        event(session_id, "working-directory/change", {"cwd": MOVED_CWD})
    event(session_id, "assistant/message", {
        "turn": 1, "step": 1,
        "message": {"content": [
            {"type": "reasoning", "text": "thinking about the right tool"},
            {"type": "text", "text": "FAKE-INTRO: running a tool now"},
        ]},
        "usage": {"inputTokens": 12345, "outputTokens": 42},
    })

    outcome = None
    if "parallel" in text:
        # Two calls admitted in one step before either finishes, then results
        # in reverse order: the worst case for output attribution.
        event(session_id, "tool/call", {
            "turn": 1, "step": 1, "callId": "p-1", "name": "read",
            "arguments": '{"file_path": "PARALLEL-A.md"}',
        })
        event(session_id, "tool/call", {
            "turn": 1, "step": 1, "callId": "p-2", "name": "read",
            "arguments": '{"file_path": "PARALLEL-B.md"}',
        })
        event(session_id, "tool/result", {
            "turn": 1, "step": 1,
            "message": {
                "toolCallId": "p-2",
                "content": text_block("parallel output B"),
                "isError": False,
            },
        })
        event(session_id, "tool/result", {
            "turn": 1, "step": 1,
            "message": {
                "toolCallId": "p-1",
                "content": text_block("parallel output A"),
                "isError": False,
            },
        })
    elif "approve" in text:
        # Real runtime order: the tool/call event lands when the call is
        # admitted, before the approval gates its execution.
        reason = (
            "escalate sandbox to danger-full-access: test"
            if "sandbox" in text
            else "fake approval"
        )
        outcome_label = "sandbox approval outcome" if "sandbox" in text else "approval outcome"
        event(session_id, "tool/call", {
            "turn": 1, "step": 1, "callId": "c-1", "name": "bash",
            "arguments": '{"command":"needs-approval"}',
        })
        send({
            "jsonrpc": "2.0", "id": "srv-1", "method": "approval/request",
            "params": {"sessionId": session_id, "toolName": "bash", "callId": "c-1", "reason": reason},
        })
        # Block until the client's response to srv-1 arrives.
        for line in sys.stdin:
            reply = json.loads(line)
            if reply.get("id") == "srv-1":
                outcome = reply.get("result", {}).get("outcome")
                break
        event(session_id, "tool/result", {
            "turn": 1, "step": 1,
            "message": {
                "toolCallId": "c-1",
                "content": text_block("%s: %s" % (outcome_label, outcome)),
                "isError": outcome != "allowed-once",
            },
        })
    else:
        event(session_id, "tool/call", {
            "turn": 1, "step": 1, "callId": "c-1", "name": "bash",
            "arguments": '{"command":"echo hi"}',
        })
        event(session_id, "tool/result", {
            "turn": 1, "step": 1,
            "message": {
                "toolCallId": "c-1",
                "content": text_block("fake output line 1\nfake output line 2"),
                "isError": False,
            },
        })
    if "oneline" in text:
        event(session_id, "tool/call", {
            "turn": 1, "step": 2, "callId": "c-2", "name": "bash",
            "arguments": '{"command":"pwd"}',
        })
        event(session_id, "tool/result", {
            "turn": 1, "step": 2,
            "message": {
                "toolCallId": "c-2",
                "content": text_block("one line"),
                "isError": False,
            },
        })

    event(session_id, "assistant/message", {
        "turn": 1, "step": 2,
        "message": {"content": text_block("FAKE-OUTRO: %s" % text)},
    })
    event(session_id, "turn/end", {"turn": 1, "reason": "complete"})
    notify("session.status", {"sessionId": session_id, "status": "idle"})


def main():
    global default_route
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        if "method" not in msg:
            continue
        method = msg["method"]
        if method == "initialize":
            p = msg.get("params") or {}
            default_route = (
                p.get("provider") or "fake",
                p.get("model") or "fake-v1",
                p.get("reasoningEffort"),
            )
            if STORE:
                # One line per process boot: tests count them to detect
                # runtime restarts.
                with open(STORE + ".boots", "a") as f:
                    f.write("boot\n")
            result = {
                "serverInfo": {"name": "deepseek-harness-sdk-runtime", "version": "0.0.0-fake"},
            }
            if not stock_mode():
                result["ndshWirePlus"] = {
                    "version": "0.6.0",
                    "features": [
                        "session/cancel", "session/close", "session/delete",
                        "session/history",
                        "session/grant-writable-root", "session/set_model",
                        "session/set_model#session", "session/set_default_model",
                        "session/query#route", "session/set_permission",
                        "session/permission_catalog", "session/set_approval",
                    ],
                }
            send({"jsonrpc": "2.0", "id": msg["id"], "result": result})
        elif method == "session/query":
            p = msg["params"]
            sid = p["sessionId"]
            mark_known(sid)
            explicit = None
            if "provider" in p or "model" in p or "reasoningEffort" in p:
                explicit = (p.get("provider"), p.get("model"), p.get("reasoningEffort"))
                session_routes[sid] = explicit
            time.sleep(0.05)
            run_query(msg, explicit)
        elif method == "session/resume":
            sid = msg["params"]["sessionId"]
            if sid.startswith("persisted-") or sid in known_sessions():
                live_sessions.add(sid)
                # The stock SDK server re-selects its initialize route when
                # it reopens a session; wire-plus clients re-apply their own
                # recorded route right after. Emulate the first half so the
                # persistence path is exercised.
                previous = recorded_route(sid)
                if previous != default_route:
                    session_routes[sid] = default_route
                    selection = {"provider": default_route[0], "model": default_route[1]}
                    if default_route[2]:
                        selection["reasoningEffort"] = default_route[2]
                    event(sid, "model/selection", selection)
                else:
                    session_routes[sid] = previous
                send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
            else:
                send({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32602, "message": "unknown session"}})
        elif method == "session/cancel":
            sid = msg["params"]["sessionId"]
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
            event(sid, "turn/end", {"turn": 1, "reason": {"kind": "aborted", "reason": {"kind": "user"}}})
            notify("session.status", {"sessionId": sid, "status": "idle"})
        elif method == "session/close":
            sid = msg["params"]["sessionId"]
            if sid not in live_sessions:
                send({"jsonrpc": "2.0", "id": msg["id"], "error": {
                    "code": -32602, "message": 'unknown session "%s"' % sid,
                }})
                continue
            live_sessions.discard(sid)
            if STORE:
                with open(STORE + ".closed", "a") as f:
                    f.write(sid + "\n")
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
        elif method == "session/delete":
            sid = msg["params"]["sessionId"]
            # Delete covers live and persisted-only sessions; only a totally
            # unknown id is an error (the wire-plus semantics).
            if sid not in live_sessions and sid not in known_sessions() and not sid.startswith("persisted-"):
                send({"jsonrpc": "2.0", "id": msg["id"], "error": {
                    "code": -32602, "message": 'unknown session "%s"' % sid,
                }})
                continue
            live_sessions.discard(sid)
            if STORE:
                with open(STORE + ".deleted", "a") as f:
                    f.write(sid + "\n")
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
        elif method == "session/permission_catalog":
            sid = msg["params"].get("sessionId")
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {
                "options": [
                    {"value": "read-only", "name": "read-only"},
                    {"value": "workspace-write", "name": "workspace-write"},
                    {"value": "danger-full-access", "name": "danger-full-access"},
                ],
                "defaultOptions": [],
                "defaultPreset": "workspace-write",
                "current": session_presets.get(sid, "workspace-write"),
            }})
        elif method == "session/set_permission":
            p = msg["params"]
            sid = p["sessionId"]
            preset = p["preset"]
            specs = {
                "read-only": ("read-only", "ask"),
                "workspace-write": ("workspace-write", "ask"),
                "danger-full-access": ("danger-full-access", "never"),
            }
            if preset not in specs:
                send({"jsonrpc": "2.0", "id": msg["id"], "error": {
                    "code": -32602, "message": 'unknown preset "%s"' % preset,
                }})
                continue
            session_presets[sid] = preset
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"preset": preset}})
            event(sid, "permission/preset", {"preset": preset})
            event(sid, "sandbox/mode", {"mode": specs[preset][0]})
            event(sid, "approval/policy", {"policy": specs[preset][1]})
        elif method == "session/set_approval":
            p = msg["params"]
            sid = p["sessionId"]
            policy = p["policy"]
            if policy not in ("ask", "never"):
                send({"jsonrpc": "2.0", "id": msg["id"], "error": {
                    "code": -32602, "message": 'unknown approval policy "%s"' % policy,
                }})
                continue
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"policy": policy}})
            event(sid, "approval/policy", {"policy": policy})
        elif method == "session/working-directory/set":
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"cwd": msg["params"]["path"]}})
        elif method == "session/grant-writable-root":
            p = msg["params"]
            if STORE:
                with open(STORE + ".grants", "a") as f:
                    f.write(p["directory"] + "\n")
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
        elif method == "session/set_model":
            p = msg["params"]
            sid = p.get("sessionId")
            if sid is not None and sid not in live_sessions:
                send({"jsonrpc": "2.0", "id": msg["id"], "error": {
                    "code": -32602, "message": 'unknown session "%s"' % sid,
                }})
                continue
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
            effort = p.get("reasoningEffort")
            if sid is None:
                default_route = (p["provider"], p["model"], effort)
                targets = list(live_sessions)
            else:
                targets = [sid]
            for target in targets:
                session_routes[target] = (p["provider"], p["model"], effort)
                selection = {"provider": p["provider"], "model": p["model"]}
                if effort:
                    selection["reasoningEffort"] = effort
                event(target, "model/selection", selection)
                # Confirm the new route on the next request, like the real
                # request/context event.
                event(target, "request/context", {
                    "provider": p["provider"], "model": p["model"], "contextWindow": 128000,
                })
        elif method == "session/set_default_model":
            p = msg["params"]
            default_route = (p["provider"], p["model"], p.get("reasoningEffort"))
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
        elif method == "session/history":
            sid = msg["params"]["sessionId"]
            events = history_of(sid)
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {"events": events, "total": len(events)}})
        elif method == "shutdown":
            send({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
            return


if __name__ == "__main__":
    main()
