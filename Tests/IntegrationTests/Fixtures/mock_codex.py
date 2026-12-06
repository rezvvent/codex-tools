#!/usr/bin/env python3
"""Deterministic App Server peer. All accounts and quota signals are synthetic."""

import json
import os
from pathlib import Path
import sys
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
    "turn/start": ("v2/TurnStartResponse", {"turn": "object"}),
    "turn/interrupt": ("v2/TurnInterruptResponse", {}),
    "model/list": ("v2/ModelListResponse", {"data": "array"}),
}


def schema(directory):
    directory.mkdir(exist_ok=True)
    (directory / "ClientRequest.json").write_text(json.dumps({
        "oneOf": [
            {"properties": {"method": {"enum": [name]}}}
            for name in CONTRACT
        ]
    }))
    for path, fields in CONTRACT.values():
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
            thread = params.get("threadId", "thread-" + str(uuid.uuid4()))
            threads[thread] = params["cwd"]
            result = {"thread": {"id": thread}, "cwd": params["cwd"], "model": "fixture-model",
                      "approvalPolicy": "on-request", "sandbox": {"type": "workspaceWrite"}}
        elif method == "thread/list":
            result = {"data": [{"id": item, "preview": "fixture"} for item in threads]}
        elif method == "thread/read":
            thread = params["threadId"]
            result = {"thread": {"id": thread, "cwd": threads.get(thread), "turns": []}}
        elif method == "turn/start":
            thread = params["threadId"]
            turn = "turn-" + str(uuid.uuid4())
            result = {"turn": {"id": turn, "status": "inProgress"}}
            notify("turn/started", {"threadId": thread, "turn": result["turn"]})
            approval = "approve-" + turn
            pending[approval] = (thread, turn)
            send({"id": approval, "method": "item/commandExecution/requestApproval",
                  "params": {"threadId": thread, "turnId": turn, "command": "echo fixture"}})
        elif method == "turn/interrupt":
            notify("turn/completed", {"threadId": params["threadId"],
                                      "turn": {"id": params["turnId"], "status": "interrupted"}})
        send({"id": identifier, "result": result})


if "--version" in sys.argv:
    print("codex-cli 0.174.0")
elif "generate-json-schema" in sys.argv:
    schema(Path(sys.argv[sys.argv.index("--out") + 1]))
else:
    serve()
