"""The screen helper without a screen: answers what it is told to, and writes down what it is asked."""

import json
import sys

log = open(sys.argv[1], "a", buffering=1)
labels = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
front = {"app": "Notes", "bundle": "com.apple.Notes", "pid": 50, "title": "All Notes"} | labels.get("front", {})
for line in sys.stdin:
    r = json.loads(line)
    log.write(line)
    answer = {"id": r["id"], "ok": True}
    match r["do"]:
        case "ready":
            answer |= {"accessibility": labels.get("accessibility", True), "screen": True}
        case "look":
            answer |= {"jpeg": "/9j/", "screen": [0, 0, 2000, 1000], "front": front, "changed": labels.get("changed", 1)}
            if r.get("film"):
                answer["clip"] = "AAAA"
        case "at":
            answer |= {"element": {"label": labels.get(str(int(r["x"])), ""), "role": "AXButton", "on": labels.get("on")}, "window": front}
        case "menu":
            answer |= {"open": labels.get("menu", False)}
        case "focus":
            answer |= {"element": {}, "front": front}
        case "games":
            answer |= {"games": labels.get("games", [])}
        case "activate":
            front = next(g for g in labels["games"] if g["pid"] == r["pid"]) | {"title": ""}
        case "open" if r["what"] == "nothing":
            answer = {"id": r["id"], "ok": False, "error": "no app called nothing on this Mac"}
        case "click" if r["x"] == 1998:
            print(json.dumps({"event": "takeover"}), flush=True)
    print(json.dumps(answer), flush=True)
