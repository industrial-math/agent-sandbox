#!/usr/bin/env python3
"""A minimal Matrix homeserver for tests/matrix.sh (client-server API subset).

Like Synapse, it caches /sync answers for identical requests (user, since, timeout,
filter) for two minutes, so a client that takes an initial sync's next_batch as "now"
gets an old token and sees old messages again.

    tests/matrix-mock.py PORT     tokens: "bot" (the agent), "user" (@user:test),
                                  "agent2" (another agent)
    POST /test/post {"room", "body", ["reply_to"], ["as"]}   a message from @user:test
                                                             (or "as": "agent2")
    GET  /test/sent                                  what the bot posted
"""
import json, sys, threading, time, urllib.parse
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

USERS = {"bot": "@bot:test", "user": "@user:test", "agent2": "@agent2:test"}
cond = threading.Condition()
events = []          # (stream position, room, event)
joined = set()
sent = []
cache = {}           # request key -> (time, response)


def add(room, sender, content):
    with cond:
        ev = {"type": "m.room.message", "sender": sender, "content": content,
              "event_id": "$ev%d" % (len(events) + 1), "origin_server_ts": int(time.time() * 1000)}
        events.append((len(events) + 1, room, ev))
        cond.notify_all()
        return ev["event_id"]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def user(self):
        tok = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
        if tok not in USERS:
            self.reply(401, {"errcode": "M_UNKNOWN_TOKEN", "error": "unknown token"})
            return None
        return USERS[tok]

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def parts(self):
        u = urllib.parse.urlparse(self.path)
        return urllib.parse.unquote(u.path), urllib.parse.parse_qs(u.query)

    def do_GET(self):
        path, q = self.parts()
        if path == "/test/sent":
            return self.reply(200, sent)
        user = self.user()
        if not user:
            return
        if path.startswith("/_matrix/client/v3/directory/room/"):
            return self.reply(404, {"errcode": "M_NOT_FOUND", "error": "no alias"})
        if path.endswith("/state/m.room.encryption/"):
            return self.reply(404, {"errcode": "M_NOT_FOUND", "error": "not encrypted"})
        if path == "/_matrix/client/v3/sync":
            return self.sync(user, q)
        if path.startswith("/_matrix/client/v3/rooms/") and "/event/" in path:
            room, eid = path.split("/rooms/", 1)[1].split("/event/", 1)
            with cond:
                found = [e[2] for e in events if e[1] == room and e[2]["event_id"] == eid]
            if not found:
                return self.reply(404, {"errcode": "M_NOT_FOUND", "error": "no such event"})
            return self.reply(200, found[0])
        if path.startswith("/_matrix/client/v3/rooms/") and path.endswith("/messages"):
            return self.messages(path.split("/rooms/", 1)[1].rsplit("/messages", 1)[0], q)
        self.reply(404, {"errcode": "M_UNRECOGNIZED"})

    def sync(self, user, q):
        flt = q.get("filter", ["{}"])[0]
        since = q.get("since", [None])[0]
        timeout = int(q.get("timeout", ["0"])[0])
        key = (user, since, timeout, flt)
        with cond:
            hit = cache.get(key)
            if hit and time.time() - hit[0] < 120:
                return self.reply(200, hit[1])
        f = json.loads(flt)
        rooms = f.get("room", {}).get("rooms", [])
        limit = f.get("room", {}).get("timeline", {}).get("limit", 10)
        end = time.time() + timeout / 1000
        with cond:
            while True:
                if since is None:   # initial sync: never waits
                    sel = [e for e in events if e[1] in rooms]
                    sel = sel[-limit:] if limit else []
                    break
                pos = int(since.lstrip("s"))
                sel = [e for e in events if e[0] > pos and e[1] in rooms]
                if sel or time.time() >= end:
                    break
                cond.wait(max(0.0, end - time.time()))
            nb = "s%d" % len(events)
        join = {}
        for _, room, ev in sel:
            join.setdefault(room, {"timeline": {"events": [], "limited": False}})["timeline"]["events"].append(ev)
        resp = {"next_batch": nb, "rooms": {"join": join}}
        with cond:
            cache[key] = (time.time(), resp)
        self.reply(200, resp)

    def messages(self, room, q):
        # Backwards only, as the add-on uses it; tokens are stream positions "t<N>"
        limit = int(q.get("limit", ["10"])[0])
        frm = q.get("from", [None])[0]
        with cond:
            pos = int(frm.lstrip("t")) if frm else len(events) + 1
            evs = [e for e in events if e[1] == room and e[0] < pos]
        chunk = list(reversed(evs))[:limit]
        resp = {"chunk": [e[2] for e in chunk], "start": "t%d" % pos}
        if chunk:
            resp["end"] = "t%d" % chunk[-1][0]
        self.reply(200, resp)

    def do_POST(self):
        path, _ = self.parts()
        if path == "/test/post":
            b = self.body()
            content = {"msgtype": "m.text", "body": b["body"]}
            if b.get("reply_to"):
                content["m.relates_to"] = {"m.in_reply_to": {"event_id": b["reply_to"]}}
            return self.reply(200, {"event_id": add(b["room"], USERS[b.get("as") or "user"], content)})
        if not self.user():
            return
        if path.startswith("/_matrix/client/v3/join/"):
            room = path.split("/join/", 1)[1]
            joined.add(room)
            return self.reply(200, {"room_id": room})
        self.reply(404, {"errcode": "M_UNRECOGNIZED"})

    def do_PUT(self):
        path, _ = self.parts()
        user = self.user()
        if not user:
            return
        if "/send/m.room.message/" in path:
            room = path.split("/rooms/", 1)[1].split("/send/")[0]
            if room not in joined:
                return self.reply(403, {"errcode": "M_FORBIDDEN", "error": "not in the room"})
            b = self.body()
            eid = add(room, user, b)
            sent.append({"room": room, "event_id": eid, "body": b.get("body", "")})
            return self.reply(200, {"event_id": eid})
        self.reply(404, {"errcode": "M_UNRECOGNIZED"})


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
