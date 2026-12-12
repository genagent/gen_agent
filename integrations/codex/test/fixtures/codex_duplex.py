#!/usr/bin/env python3
"""Small app-server fixture for the real CodexWrapper port transport."""

import json
import os
import sys
import time
from pathlib import Path

pid = os.getpid()
directory = Path(os.environ["GEN_AGENT_DUPLEX_DIR"])
with (directory / "pids").open("a") as file:
    print(pid, file=file)

turn = 0
thread = f"thread-{pid}"
interrupted = None
unacknowledged = None
ignore_interrupt = False
never_settle = False


def emit(*messages):
    # Put the acceptance and immediate notifications in a single write.
    print("\n".join(json.dumps(message) for message in messages), flush=True)


def response(request, result):
    return {"id": request["id"], "result": result}


def notice(method, **params):
    return {"method": method, "params": {"threadId": thread, **params}}


def item_event(method, turn_id, item):
    return notice(method, turnId=turn_id, item=item)


def completion(turn_id, status="completed"):
    return notice("turn/completed", turn={"id": turn_id, "status": status, "items": []})


for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    params = request.get("params", {})
    with (directory / "requests").open("a") as file:
        print(line.strip(), file=file)

    if method == "initialize":
        emit(response(request, {"userAgent": "fixture"}))
    elif method in ("thread/start", "thread/resume"):
        thread = params.get("threadId", thread)
        if method == "thread/resume" and (directory / "missing_resume").exists():
            emit({"id": request["id"], "error": {
                "code": -32600, "message": f"no rollout found for thread id {thread}",
            }})
        else:
            emit(response(request, {"thread": {"id": thread}}))
    elif method == "turn/interrupt":
        if ignore_interrupt:
            continue
        interrupted = params["turnId"]
        if unacknowledged is not None:
            emit(unacknowledged)
            unacknowledged = None
        emit(response(request, {}))
        if never_settle:
            continue
        # Force the immediately following ask to wait for settlement.
        time.sleep(0.2)
        emit(completion(interrupted, "interrupted"))
    elif method == "turn/start":
        turn += 1
        turn_id = f"turn-{pid}-{turn}"
        accepted = response(request, {"turn": {"id": turn_id, "status": "inProgress"}})
        prompt = params["input"][0]["text"]
        stale = []
        if interrupted:
            stale_item = {"id": "stale", "type": "agentMessage", "text": "stale answer"}
            stale = [
                completion(interrupted),
                item_event("item/completed", interrupted, stale_item),
                notice("error", error={"message": "stale interrupt error"}),
            ]
            interrupted = None

        if prompt == "wait for acceptance":
            unacknowledged = accepted
            emit(notice("turn/started", turn={"id": turn_id, "status": "inProgress"}))
            continue

        if prompt == "die":
            emit(accepted)
            print("private app-server stderr", file=sys.stderr, flush=True)
            sys.exit(23)

        if prompt in ("wait", "wait to finish", "ignore interrupt", "never settle"):
            ignore_interrupt = prompt == "ignore interrupt"
            never_settle = prompt == "never settle"
            waiting = {"type": "agentMessage", "id": "waiting", "text": "waiting"}
            emit(accepted, *stale, item_event("item/completed", turn_id, waiting))
            if prompt == "wait to finish":
                deadline = time.monotonic() + 5
                while not (directory / "finish").exists():
                    if time.monotonic() > deadline:
                        sys.exit("timed out waiting for the finish marker")
                    time.sleep(0.01)
            else:
                continue
            emit(
                notice("item/agentMessage/delta", turnId=turn_id, itemId="finished", delta="finished"),
                completion(turn_id),
            )
            continue

        if prompt == "fail after interrupt":
            emit(accepted, *stale, completion(turn_id, "failed"))
            continue

        if prompt == "fail":
            emit(
                accepted,
                notice("error", error={"message": "fixture failure"}),
                completion(turn_id, "failed"),
            )
            continue

        text = f"pid={pid} turn={turn}"
        agent_message = {"type": "agentMessage", "id": "answer", "text": text}
        commentary = {"type": "agentMessage", "id": "commentary", "text": "working"}
        tools = [
            {"type": "commandExecution", "id": "command", "command": "echo hi", "exitCode": 0,
             "aggregatedOutput": "hi", "durationMs": 5},
            {"type": "fileChange", "id": "file", "changes": []},
            {"type": "mcpToolCall", "id": "mcp", "server": "fixture", "tool": "test"},
            {"type": "webSearch", "id": "search", "query": "fixture"},
            {"type": "collabAgentToolCall", "id": "collab", "receiverThreadIds": ["other"]},
            {"type": "reasoning", "id": "reasoning", "summary": ["summary"], "content": []},
            {"type": "todoList", "id": "todos", "items": []},
            {"type": "error", "id": "error-item", "message": "activity error"},
        ]
        tool_events = [
            item_event(method, turn_id, item)
            for item in tools
            for method in ("item/started", "item/completed")
        ]
        usage_events = []
        if prompt != "no usage":
            usage_events.append(notice("thread/tokenUsage/updated", turnId=turn_id, tokenUsage={
                "total": {"inputTokens": turn * 10, "outputTokens": turn * 5,
                          "cachedInputTokens": 0, "reasoningOutputTokens": 0},
            }))
        first_delta = "retracted draft" if prompt == "rewrite text" else text[:4]
        emit(
            accepted,
            *stale,
            item_event("item/completed", turn_id, commentary),
            *tool_events,
            notice("item/agentMessage/delta", turnId=turn_id, itemId="answer", delta=first_delta),
            notice("item/agentMessage/delta", turnId=turn_id, itemId="answer", delta=text[4:]),
            item_event("item/completed", turn_id, agent_message),
            *usage_events,
            completion(turn_id),
        )
