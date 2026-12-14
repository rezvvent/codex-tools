#!/usr/bin/env python3
"""Deterministic App Server peer. All accounts and quota signals are synthetic."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import signal
import sys
import termios
import time
import uuid


CONTRACT = {
    "initialize": ("v1/InitializeResponse", {"codexHome": "string"}),
    "config/read": ("v2/ConfigReadResponse", {"config": "object", "layers": "array"}),
    "account/read": ("v2/GetAccountResponse", {"account": ["null", "object"]}),
    "account/login/start": ("v2/LoginAccountResponse", {"type": "string", "loginId": "string"}),
    "account/login/cancel": ("v2/CancelLoginAccountResponse", {"status": "string"}),
    "account/logout": ("v2/LogoutAccountResponse", {}),
    "account/rateLimits/read": ("v2/GetAccountRateLimitsResponse", {"rateLimits": "object"}),
    "account/rateLimitResetCredit/consume": ("v2/ConsumeAccountRateLimitResetCreditResponse", {"outcome": "string"}),
    "account/sendAddCreditsNudgeEmail": ("v2/SendAddCreditsNudgeEmailResponse", {"status": "string"}),
    "account/usage/read": ("v2/GetAccountTokenUsageResponse", {}),
    "thread/list": ("v2/ThreadListResponse", {"data": "array"}),
    "thread/read": ("v2/ThreadReadResponse", {"thread": "object"}),
    "thread/start": ("v2/ThreadStartResponse", {"thread": "object", "cwd": "string"}),
    "thread/resume": ("v2/ThreadResumeResponse", {"thread": "object", "cwd": "string"}),
    "thread/inject_items": ("v2/ThreadInjectItemsResponse", {}),
    "turn/start": ("v2/TurnStartResponse", {"turn": "object"}),
    "turn/interrupt": ("v2/TurnInterruptResponse", {}),
    "model/list": ("v2/ModelListResponse", {"data": "array"}),
}


def schema(directory):
    directory.mkdir(exist_ok=True)
    contract = CONTRACT.copy()
    if Path(__file__).with_name("fixture-without-injection").exists():
        del contract["thread/inject_items"]
    (directory / "ClientRequest.json").write_text(json.dumps({
        "oneOf": [
            {"properties": {"method": {"enum": [name]}}}
            for name in contract
        ]
    }))
    for path, fields in contract.values():
        output = directory / (path + ".json")
        output.parent.mkdir(exist_ok=True)
        output.write_text(json.dumps({
            "type": "object",
            "required": list(fields),
            "properties": {key: {"type": kind} for key, kind in fields.items()},
        }))
    (directory / "v2/LoginAccountParams.json").write_text(json.dumps({
        "oneOf": [
            {"properties": {"type": {"enum": ["chatgpt"]}}},
            {"properties": {"type": {"enum": ["chatgptDeviceCode"]}}},
        ]
    }))


def send(message):
    sys.stdout.write(json.dumps(message, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def notify(method, params):
    send({"method": method, "params": params})


def data_at(path, default):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def limits(config):
    reset = config.get("resetsAt", int(time.time()) + 3600)
    primary = {"windowDurationMins": 90, "resetsAt": reset, "usedPercent": config.get("used", 15)}
    pool = {"limitId": "codex", "limitName": "Codex", "primary": primary, "secondary": {
        "usedPercent": 19, "windowDurationMins": 10080, "resetsAt": reset + 3600
    }}
    if config.get("blocked"):
        pool["rateLimitReachedType"] = "rate_limit_reached"
    review = {"limitId": "review", "limitName": "Review", "secondary": {
        "usedPercent": 12, "windowDurationMins": 333, "resetsAt": reset + 3600
    }}
    return {"accountId": config.get("scope", "scope-default"), "rateLimits": pool,
            "rateLimitsByLimitId": {"codex": pool, "review": review},
            "ordinaryUsageAllowed": not config.get("blocked", False), "rateLimitResetCredits": {"availableCount": 1}}


def serve():
    home = Path(os.environ["CODEX_HOME"]).resolve()
    store = home / "fixture-login.json"
    threads = {}
    pending = {}
    rejected = False
    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        identifier = request.get("id")
        params = request.get("params", {})
        if method is None:
            if identifier in pending:
                thread, turn = pending.pop(identifier)
                decision = request.get("result", {}).get("decision")
                outcome = "completed" if decision in {"accept", "decline"} else "failed"
                notify("item/agentMessage/delta", {"threadId": thread, "turnId": turn, "delta": "A synthetic answer."})
                notify("thread/tokenUsage/updated", {"threadId": thread, "turnId": turn,
                                                    "tokenUsage": {"total": {"inputTokens": 12, "outputTokens": 4}}})
                notify("turn/completed", {"threadId": thread, "turn": {"id": turn, "status": outcome}})
            continue
        if identifier is None:
            continue
        config = data_at(home / "fixture-scenario.json", {})
        result = {}
        if method == "initialize":
            result = {"codexHome": str(home), "userAgent": "fixture/0.174.0"}
        elif method == "config/read":
            actual_config = {
                "cli_auth_credentials_store": "keyring", "sqlite_home": str(home / "state"), "log_dir": str(home / "logs")
            }
            if config.get("wrongIsolation"):
                actual_config["log_dir"] = str(home.parent)
            result = {"config": actual_config, "layers": [{"name": {"type": "user", "file": str(home / "config.toml")}}]}
        elif method == "account/login/start":
            login_id = str(uuid.uuid4())
            store.write_text(json.dumps({"connected": True}))
            notify("account/login/completed", {"loginId": "old-callback", "success": False})
            notify("account/login/completed", {"loginId": login_id, "success": True})
            if params.get("type") == "chatgptDeviceCode":
                result = {"type": "chatgptDeviceCode", "loginId": login_id, "userCode": "MOCK-CODE",
                          "verificationUrl": "https://auth.openai.com/activate"}
            else:
                result = {"type": "chatgpt", "loginId": login_id, "authUrl": "https://auth.openai.com/authorize"}
        elif method == "account/login/cancel":
            result = {"status": "canceled"}
        elif method == "account/logout":
            store.unlink(missing_ok=True)
        elif method == "account/read":
            connected = data_at(store, {}).get("connected", False)
            account = {"type": "chatgpt", "email": config.get("email", "fixture@example.test"),
                       "workspaceName": config.get("workspace", "Fixture workspace"), "planType": "team"}
            result = {"account": account if connected else None, "requiresOpenaiAuth": True,
                      "userId": config.get("email", "fixture@example.test") if connected else None}
        elif method == "account/rateLimits/read":
            if config.get("rateError"):
                send({"id": identifier, "error": {"code": config["rateError"], "message": "synthetic provider limit"}})
                continue
            result = limits(config)
            if config.get("quotaNotification"):
                notify("account/rateLimits/updated", {"rateLimits": result["rateLimits"]})
        elif method == "model/list":
            if config.get("quotaNotification"):
                current = limits(config)["rateLimits"]
                notify("account/rateLimits/updated", {"rateLimits": {"limitId": "codex", "primary": current["primary"]}})
            if params.get("fixtureCrash"):
                sys.exit(7)
            if params.get("fixtureDelayMs"):
                time.sleep(params["fixtureDelayMs"] / 1000)
            if params.get("fixtureInvalid"):
                result = {"data": "incompatible"}
            else:
                result = {"data": [{
                    "id": params.get("fixtureLabel", "fixture-model"),
                    "model": params.get("fixtureLabel", "fixture-model")
                }]}
        elif method == "account/rateLimitResetCredit/consume":
            with (home / "reset-ids.txt").open("a") as log:
                log.write(params["idempotencyKey"] + "\n")
            if config.get("failFirstReset") and not rejected:
                rejected = True
                send({"id": identifier, "error": {"code": -32000, "message": "synthetic transport loss"}})
                continue
            result = {"outcome": "reset"}
        elif method == "account/sendAddCreditsNudgeEmail":
            result = {"status": "already_sent"}
        elif method in {"thread/start", "thread/resume"}:
            thread = params.get("threadId", str(uuid.uuid4()))
            threads[thread] = params["cwd"]
            result = {"thread": {"id": thread}, "cwd": params["cwd"], "model": "fixture-model",
                      "approvalPolicy": "on-request", "sandbox": {"type": "workspaceWrite"}}
        elif method == "thread/inject_items":
            thread = params["threadId"]
            (home / "fixture-cli-injected.json").write_text(json.dumps({
                "thread": thread, "cwd": threads[thread], "items": params["items"],
            }))
        elif method == "thread/list":
            result = {"data": [{"id": item, "preview": "fixture"} for item in threads]}
        elif method == "thread/read":
            thread = params["threadId"]
            legacy = data_at(home / "fixture-legacy-thread.json", {})
            result = {"thread": legacy if legacy.get("id") == thread else {
                "id": thread, "cwd": threads.get(thread), "turns": []
            }}
        elif method == "turn/start":
            thread = params["threadId"]
            turn = "turn-" + str(uuid.uuid4())
            result = {"turn": {"id": turn, "status": "inProgress"}}
            if config.get("captureTurn"):
                (home / "fixture-turn-input.json").write_text(json.dumps(params["input"]))
            notify("turn/started", {"threadId": thread, "turn": result["turn"]})
            if config.get("exhaustOnTurn"):
                notify("item/completed", {"threadId": thread, "turnId": turn, "item": {
                    "type": "commandExecution", "command": "swift test --filter Checkout", "exitCode": 0
                }})
                notify("item/completed", {"threadId": thread, "turnId": turn, "item": {
                    "type": "fileChange", "status": "completed", "changes": [{"path": "Checkout.swift"}]
                }})
                notify("item/completed", {"threadId": thread, "turnId": turn, "item": {
                    "type": "agentMessage", "text": "The checkout API keeps its current error fields."
                }})
                notify("turn/plan/updated", {"threadId": thread, "turnId": turn, "plan": [
                    {"step": "Verify checkout", "status": "completed"},
                    {"step": "Add the refund test", "status": "pending"}
                ]})
                notify("turn/completed", {"threadId": thread, "turn": {
                    "id": turn, "status": "failed", "error": {"codexErrorInfo": "usageLimitExceeded"}
                }})
            else:
                approval = "approve-" + turn
                pending[approval] = (thread, turn)
                send({"id": approval, "method": "item/commandExecution/requestApproval",
                      "params": {"threadId": thread, "turnId": turn, "command": "echo fixture"}})
        elif method == "turn/interrupt":
            notify("turn/completed", {"threadId": params["threadId"],
                                      "turn": {"id": params["turnId"], "status": "interrupted"}})
        send({"id": identifier, "result": result})


def rollout_line(kind, payload, date=None):
    timestamp = (date or datetime.now(timezone.utc)).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    return json.dumps({"timestamp": timestamp, "type": kind, "payload": payload}) + "\n"


def interactive_cli():
    home = Path(os.environ["CODEX_HOME"]).resolve()
    scenario = data_at(home / "fixture-cli.json", {})
    mode, thread, paginated = scenario["mode"], scenario["thread"], scenario["paginated"]
    tty = os.ttyname(sys.stdin.fileno())
    settings = termios.tcgetattr(sys.stdin.fileno())
    canonical_echo = termios.ECHO | termios.ICANON
    cwd = str(Path.cwd().resolve())
    profile = os.environ["CODEX_SWITCHBOARD_PROFILE"]
    if mode == "reserve":
        args = sys.argv[1:]
        resumed = None
        if "resume" in args:
            position = args.index("resume") + 1
            resumed = next((arg for arg in args[position:] if looks_like_uuid(arg)), None)
        (home / "fixture-cli-continued.json").write_text(json.dumps({
            "profile": profile, "cwd": cwd, "tty": tty, "terminal_mode": settings[3] & canonical_echo,
            "thread": resumed, "prompt": args[-1],
        }))
        sys.exit(42)

    now = datetime.now()
    directory = (home / "sessions" / now.strftime("%Y/%m/%d"))
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    rollout = directory / f"rollout-{now.strftime('%Y-%m-%dT%H-%M-%S')}-{thread}.jsonl"
    (home / "fixture-cli-started.json").write_text(json.dumps({
        "profile": profile, "cwd": cwd, "tty": tty, "terminal_mode": settings[3] & canonical_echo,
    }))
    if mode == "quota":
        settings[3] &= ~canonical_echo
        termios.tcsetattr(sys.stdin.fileno(), termios.TCSANOW, settings)
    with rollout.open("x", encoding="utf-8") as file:
        file.write(rollout_line("session_meta", {
            "id": thread, "cwd": cwd, "source": "cli", "originator": "codex_cli_rs",
            "cli_version": "0.174.0", "model_provider": "openai",
            "thread_source": "user", "history_mode": "paginated" if paginated else "legacy",
        }))
        quota_error = {"message": "Synthetic provider limit", "codex_error_info": "usage_limit_exceeded"}
        if mode == "stale":
            file.write(rollout_line("event_msg", {
                "type": "task_complete", "turn_id": "previous-turn", "error": quota_error,
            }, datetime(2025, 1, 1, tzinfo=timezone.utc)))
            file.flush()
            time.sleep(0.7)
        file.write(rollout_line("event_msg", {"type": "task_started", "turn_id": "fixture-turn"}))
        write_cli_progress(file, paginated)
        file.flush()
        time.sleep(0.7)
        outcome = {"type": "task_complete", "turn_id": "fixture-turn"}
        if mode == "quota":
            outcome["error"] = quota_error
        elif mode == "unrelated":
            outcome["error"] = {"message": "The example text says usage_limit_exceeded", "codex_error_info": "other"}
            print("Example output: usage_limit_exceeded", flush=True)
        file.write(rollout_line("event_msg", outcome))
        file.flush()
        if mode != "quota":
            time.sleep(0.7)
            sys.exit(41)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(37))
        signal.signal(signal.SIGINT, lambda *_: sys.exit(37))
        signal.alarm(20)
        while True:
            signal.pause()


def write_cli_progress(file, paginated):
    task = "Finish the CLI refund tests."
    finding = "Checkout passes. Refund assertions remain."
    changes = {"status": "completed", "changes": {"RefundTests.swift": {}}}
    command = {"command": ["swift", "test"], "exit_code": 0}
    plan = {"plan": [{"step": "Add the refund assertions", "status": "pending"}]}
    if paginated:
        for item, payload in [
            ("UserMessage", {"content": [{"type": "text", "text": task}]}),
            ("AgentMessage", {"content": [{"type": "text", "text": finding}]}),
            ("FileChange", changes),
            ("CommandExecution", command),
        ]:
            file.write(rollout_line("event_msg", {
                "type": "item_completed", "turn_id": "fixture-turn", "item": {"type": item, **payload},
            }))
        file.write(rollout_line("response_item", {
            "type": "function_call", "name": "update_plan", "arguments": json.dumps(plan),
        }))
    else:
        for event, payload in [
            ("user_message", {"message": task}), ("agent_message", {"message": finding}),
            ("patch_apply_end", changes), ("exec_command_end", command), ("plan_update", plan),
        ]:
            file.write(rollout_line("event_msg", {"type": event, **payload}))


def looks_like_uuid(value):
    try:
        uuid.UUID(value)
        return True
    except ValueError:
        return False


if "--version" in sys.argv:
    print("codex-cli 0.174.0")
elif "generate-json-schema" in sys.argv:
    schema(Path(sys.argv[sys.argv.index("--out") + 1]))
elif "app-server" not in sys.argv:
    interactive_cli()
else:
    serve()
