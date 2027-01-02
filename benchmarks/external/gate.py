"""Restrict a benchmark client to one tab. Relay actual Blood responses unchanged."""
import json
import subprocess
import sys
from pathlib import Path

READ = {"read", "snapshot", "screenshot"}
ACT = {"click", "fill", "press", "select", "check", "uncheck", "click-xy", "drag-xy", "scroll"}
FLAGS = {"--main", "--interactive", "--compact", "--diff", "--max", "--rows", "--limit",
         "--find", "--context", "--meta", "--query", "--selector", "--full-page"}
LOCAL = {"--snapshot", "--heal", "--double", "--css", "--press", "--click", "--set",
         "--shift", "--alt", "--ctrl", "--meta", "--allow-submit"}


def allowed(params, live):
    if not isinstance(params, dict) or params.get("name") != "browser":
        return False
    data = params.get("arguments")
    if not isinstance(data, dict) or data.keys() - {"backend", "args", "timeoutSec"}:
        return False
    a = data.get("args")
    if (data.get("backend", "chrome") != "chrome" or not isinstance(a, list)
            or not all(isinstance(s, str) and "\x00" not in s for s in a)
            or len(a) < 2 or a[1] != "active" or a[0] not in (READ if live else READ | ACT)):
        return False
    if a[0] == "screenshot":
        return a[2:] in (["view.png"], ["view.png", "--full-page"])
    if any(v.startswith("--") and v not in (FLAGS if live else FLAGS | LOCAL) for v in a[2:]):
        return False
    if "--allow-submit" in a and (a[0] != "click" or not a[2].startswith("@e")):
        return False
    return True


def main():
    live = sys.argv[1] == "live"
    with subprocess.Popen(sys.argv[2:], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as blood:
        try:
            for line in sys.stdin.buffer:
                message = json.loads(line)
                method = message.get("method")
                call = method == "tools/call"
                if method in ("notifications/initialized", "notifications/cancelled"):
                    blood.stdin.write(line)
                    blood.stdin.flush()
                    continue
                if method not in ("initialize", "ping", "tools/list") and not (
                        call and allowed(message.get("params"), live)):
                    if "id" in message:
                        print(json.dumps(dict(jsonrpc="2.0", id=message["id"],
                              error=dict(code=-32602, message="Outside the benchmark tool policy"))), flush=True)
                    continue
                blood.stdin.write(line)
                blood.stdin.flush()
                response = json.loads(blood.stdout.readline())
                if response["id"] != message["id"]:
                    raise ValueError("Unexpected response from Blood")
                result = response.get("result", {})
                if method == "tools/list":
                    result["tools"] = [t for t in result["tools"] if t["name"] == "browser"]
                if call and result.get("content") and not result.get("isError"):
                    with Path(".calls").open("a") as out:
                        print(message["params"]["arguments"]["args"][0], file=out)
                print(json.dumps(response), flush=True)
        finally:
            blood.stdin.close()
            blood.stdout.close()


if __name__ == "__main__":
    main()
