"""BitChord Friends API. Run this file with Python 3.10+; see README.md."""
import argparse
import hashlib
import json
import os
import re
import secrets
import sqlite3
import threading
import time
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from ipaddress import IPv4Address, IPv6Address
from pathlib import Path
from unicodedata import category
from urllib.parse import parse_qs, unquote, urlsplit
from uuid import uuid4


PRESENCE_TTL, INVITE_TTL = 100, 600
MAX_FRIENDS, MAX_REQUESTS, MIX_PAGE = 50, 50, 8
MAX_BODY = 96 * 1024
ID = r"[0-9a-f]{32}"
CODE_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
SCHEMA = """
CREATE TABLE IF NOT EXISTS accounts (
 id TEXT PRIMARY KEY, code TEXT UNIQUE NOT NULL, token_hash BLOB UNIQUE NOT NULL,
 nickname TEXT NOT NULL, taste TEXT NOT NULL DEFAULT '[]', presence TEXT, presence_until INTEGER
);
CREATE TABLE IF NOT EXISTS requests (
 sender TEXT REFERENCES accounts ON DELETE CASCADE, recipient TEXT REFERENCES accounts ON DELETE CASCADE,
 PRIMARY KEY(sender,recipient), CHECK(sender!=recipient)
);
CREATE INDEX IF NOT EXISTS requests_in ON requests(recipient);
CREATE TABLE IF NOT EXISTS friends (
 a TEXT REFERENCES accounts ON DELETE CASCADE, b TEXT REFERENCES accounts ON DELETE CASCADE,
 PRIMARY KEY(a,b), CHECK(a<b)
);
CREATE INDEX IF NOT EXISTS friends_b ON friends(b);
CREATE TABLE IF NOT EXISTS invites (
 id TEXT UNIQUE NOT NULL, sender TEXT REFERENCES accounts ON DELETE CASCADE, recipient TEXT REFERENCES accounts ON DELETE CASCADE,
 link TEXT NOT NULL, expires INTEGER NOT NULL, dismissed INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(sender,recipient)
);
CREATE INDEX IF NOT EXISTS invites_in ON invites(recipient);
CREATE TABLE IF NOT EXISTS mixes (
 seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL, sender TEXT REFERENCES accounts ON DELETE CASCADE,
 recipient TEXT REFERENCES accounts ON DELETE CASCADE, title TEXT NOT NULL, tracks TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS mixes_sender ON mixes(sender,seq);
CREATE INDEX IF NOT EXISTS mixes_recipient ON mixes(recipient,seq);
CREATE TABLE IF NOT EXISTS mix_requests (
 sender TEXT REFERENCES accounts ON DELETE CASCADE, request_id TEXT NOT NULL,
 recipient TEXT REFERENCES accounts ON DELETE CASCADE, supplied_title TEXT,
 mix_id TEXT REFERENCES mixes(id) ON DELETE SET NULL, created_at INTEGER NOT NULL, PRIMARY KEY(sender,request_id)
);
CREATE INDEX IF NOT EXISTS mix_rate ON mix_requests(sender,created_at);
CREATE INDEX IF NOT EXISTS mix_receipt ON mix_requests(mix_id);
CREATE INDEX IF NOT EXISTS mix_requests_recipient ON mix_requests(recipient);
-- Also scrub tombstones written by older versions before this cleanup existed.
UPDATE mix_requests SET supplied_title=NULL WHERE mix_id IS NULL AND supplied_title IS NOT NULL;
"""


class Problem(Exception):
    def __init__(self, status, code):
        self.status, self.code = status, code


def require(condition, code="invalid_request", status=400):
    if not condition:
        raise Problem(status, code)


def text(value, limit, empty=False):
    require(isinstance(value, str) and len(value) <= limit)
    value = value.strip()
    require(not any(category(c) in ("Cc", "Cs") for c in value))
    # FriendTrack removes control/format characters and trims whitespace. A
    # title that then vanishes would prevent decoding the entire /me snapshot.
    require(empty or any(not c.isspace() and category(c) != "Cf" for c in value))
    return value


def track(value):
    require(isinstance(value, dict) and isinstance(value.get("id"), str) and re.fullmatch(r"[A-Za-z0-9_-]{11}", value["id"]))
    result = {"id": value["id"], "title": text(value.get("title"), 200), "artist": text(value.get("artist"), 160, empty=True)}
    art = value.get("thumbnail_url")
    # Share only catalogue images, never signed URLs, local paths or private-library addresses.
    if isinstance(art, str) and len(art) <= 1024 and re.fullmatch(
        r"https://(?:i[0-9]*\.ytimg\.com|(?:lh|yt)[0-9]+\.(?:googleusercontent\.com|ggpht\.com))/[A-Za-z0-9_/.%=+~,:-]+", art
    ):
        result["thumbnail_url"] = art
    return result


def stored_track(value):
    # Older versions accepted some titles that the Apple client can't decode.
    # Skip only that entry, without rewriting a user's stored mix or taste.
    try:
        return track(value)
    except Problem:
        return None


def stored_tracks(raw):
    return [song for value in json.loads(raw) if (song := stored_track(value)) is not None]


def party_link(value):
    value = text(value, 2048)
    m = re.fullmatch(r"bitchord://party/[A-Za-z0-9]{6}(?:\?server=([^&#]+))?", value)
    require(m, "invalid_invite")
    if m[1] is None:
        return value
    try:
        def decode(part):
            require(not re.search(r"%(?![a-fA-F0-9]{2})", part), "invalid_invite")
            return unquote(part, errors="strict")
        server = decode(m[1])
        address = urlsplit(server)
        # urlsplit alone can discard trailing characters after an IPv6 literal.
        require(address.scheme in ("https", "http") and address.hostname and address.port != 0
                and re.fullmatch(r"(?:\[[0-9a-fA-F:.]+\]|[A-Za-z0-9.-]+)(?::[0-9]+)?", address.netloc)
                and "?" not in server and "#" not in server and "\\" not in server
                and not any(c.isspace() or category(c) == "Cc" for c in server), "invalid_invite")
        host = address.hostname
        if ":" in host:
            IPv6Address(host)
        elif re.fullmatch(r"[0-9.]+", host):
            # Match ServerUrl on the receiving device. Short forms and octets
            # with leading zeros are not unambiguous dotted-decimal addresses.
            IPv4Address(host)
        elif host != "localhost":
            labels = host.split(".")
            require(len(host) <= 253 and len(labels) >= 2 and all(
                re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels
            ), "invalid_invite")
        for part in address.path.split("/"):
            piece = decode(part)
            require(piece not in (".", "..") and not any(c in "/\\" or category(c) == "Cc" for c in piece), "invalid_invite")
    except (ValueError, UnicodeError):
        raise Problem(400, "invalid_invite") from None
    return value


def packed(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def unique_fields(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs))
    return fields


def invalid_constant(_):
    # Python's decoder otherwise accepts NaN and Infinity outside JSON.
    raise Problem(400, "invalid_request")


def alternate(first, second):
    result, seen = [], set()
    streams = (iter(first), iter(second))
    while True:
        previous_count = len(result)
        for stream in streams:
            for song in stream:
                if song["id"] not in seen:
                    seen.add(song["id"])
                    result.append(song)
                    break
        if len(result) == previous_count:
            return result


def mix_json(row):
    return {"id": row["id"], "title": row["title"], "from_name": row["from_name"], "tracks": stored_tracks(row["tracks"])}


class Store:
    def __init__(self, filename, clock=time.time):
        self.filename, self.clock = filename, clock
        with closing(self.connect()) as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.executescript(SCHEMA)

    def connect(self):
        db = sqlite3.connect(self.filename, timeout=5, isolation_level=None)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        return db

    def handle(self, method, path, query, authorization, body):
        with closing(self.connect()) as db:
            db.execute("BEGIN" if method == "GET" else "BEGIN IMMEDIATE")
            try:
                result = self.route(db, method, path, query, authorization, body)
                db.commit()
                return result
            except Exception:
                db.rollback()
                raise

    def route(self, db, method, path, query, auth, body):
        if path == "/v1/accounts" and method == "POST":
            nickname = text(body.get("nickname"), 48)
            token = secrets.token_urlsafe(32)
            uid = uuid4().hex
            while True:
                code = "".join(secrets.choice(CODE_ALPHABET) for _ in range(10))
                if not db.execute("SELECT 1 FROM accounts WHERE code=?", (code,)).fetchone():
                    break
            db.execute("INSERT INTO accounts(id,code,nickname,token_hash) VALUES(?,?,?,?)",
                       (uid, code, nickname, hashlib.sha256(token.encode()).digest()))
            return {"id": uid, "nickname": nickname, "code": code, "token": token}
        require(re.fullmatch(r"Bearer [A-Za-z0-9_-]{43}", auth or ""), "unauthorized", 401)
        user = db.execute("SELECT * FROM accounts WHERE token_hash=?", (hashlib.sha256(auth[7:].encode()).digest(),)).fetchone()
        require(user, "unauthorized", 401)
        uid, now = user["id"], int(self.clock())
        if path == "/v1/me" and method == "GET":
            return self.me(db, user, query, now)
        require(not query)
        if path == "/v1/account" and method == "DELETE":
            db.execute("DELETE FROM accounts WHERE id=?", (uid,))
        elif path == "/v1/presence" and method == "PUT":
            require("track" in body)
            playing = None if body["track"] is None else packed(track(body["track"]))
            db.execute("UPDATE accounts SET presence=?,presence_until=? WHERE id=?", (playing, now + PRESENCE_TTL if playing else None, uid))
        elif path == "/v1/taste" and method == "PUT":
            values = body.get("tracks")
            require(isinstance(values, list) and len(values) <= 20)
            songs = alternate([track(value) for value in values], [])
            db.execute("UPDATE accounts SET taste=? WHERE id=?", (packed(songs), uid))
        elif path == "/v1/requests" and method == "POST":
            code = text(body.get("code"), 10).upper()
            target = db.execute("SELECT id FROM accounts WHERE code=?", (code,)).fetchone()
            require(target, "code_not_found", 404)
            peer = target["id"]
            require(peer != uid, "self_request")
            if not self.friends(db, uid, peer) and not db.execute("SELECT 1 FROM requests WHERE sender=? AND recipient=?", (uid, peer)).fetchone():
                for field, account in (("sender", uid), ("recipient", peer)):
                    count = db.execute("SELECT COUNT(*) FROM requests WHERE " + field + "=?", (account,)).fetchone()[0]
                    require(count < MAX_REQUESTS, "request_limit", 409)
                db.execute("INSERT INTO requests VALUES(?,?)", (uid, peer))
        elif method == "POST" and (m := re.fullmatch(rf"/v1/requests/({ID})/(accept|decline)", path)):
            peer, action = m.groups()
            removed = db.execute("DELETE FROM requests WHERE sender=? AND recipient=?", (peer, uid)).rowcount
            if action == "accept" and not self.friends(db, uid, peer):
                require(removed, "request_not_found", 404)
                for account in (uid, peer):
                    count = db.execute("SELECT COUNT(*) FROM friends WHERE a=? OR b=?", (account, account)).fetchone()[0]
                    require(count < MAX_FRIENDS, "friend_limit", 409)
                db.execute("INSERT INTO friends VALUES(?,?)", sorted((peer, uid)))
                db.execute("DELETE FROM requests WHERE sender=? AND recipient=?", (uid, peer))
        elif method == "DELETE" and (m := re.fullmatch(rf"/v1/friends/({ID})", path)):
            peer = m[1]
            db.execute("DELETE FROM friends WHERE a=? AND b=?", sorted((uid, peer)))
            # Retain only the receipt needed to block a stale retry and count
            # daily usage. ON DELETE SET NULL below clears its mix reference.
            db.execute("""UPDATE mix_requests SET supplied_title=NULL
                          WHERE (sender=? AND recipient=?) OR (sender=? AND recipient=?)""", (uid, peer, peer, uid))
            for table in ("requests", "invites", "mixes"):
                db.execute(f"DELETE FROM {table} WHERE (sender=? AND recipient=?) OR (sender=? AND recipient=?)", (uid, peer, peer, uid))
        elif method == "POST" and (m := re.fullmatch(rf"/v1/friends/({ID})/(party|mix)", path)):
            peer, action = m.groups()
            require(self.friends(db, uid, peer), "not_friends", 403)
            if action == "party":
                link = party_link(body.get("link"))
                previous = db.execute("SELECT link,expires FROM invites WHERE sender=? AND recipient=?", (uid, peer)).fetchone()
                if not previous or previous["link"] != link or previous["expires"] <= now:
                    db.execute("INSERT OR REPLACE INTO invites VALUES(?,?,?,?,?,0)", (uuid4().hex, uid, peer, link, now + INVITE_TTL))
            else:
                return self.create_mix(db, user, peer, body, now)
        elif method == "DELETE" and (m := re.fullmatch(rf"/v1/invites/({ID})", path)):
            db.execute("UPDATE invites SET dismissed=1 WHERE id=? AND recipient=?", (m[1], uid))
        else:
            raise Problem(404, "not_found")
        return {"ok": True}

    @staticmethod
    def friends(db, uid, peer):
        return db.execute("SELECT 1 FROM friends WHERE a=? AND b=?", sorted((uid, peer))).fetchone() is not None

    @staticmethod
    def create_mix(db, user, peer, body, now):
        key = body.get("request_id")
        require(isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,96}", key), "invalid_request_id")
        uid = user["id"]
        title = None if body.get("title") is None else text(body["title"], 120)
        receipt = db.execute("SELECT * FROM mix_requests WHERE sender=? AND request_id=?", (uid, key)).fetchone()
        if receipt:
            require(receipt["recipient"] == peer, "request_id_conflict", 409)
            require(receipt["mix_id"], "mix_removed", 410)
            require(receipt["supplied_title"] == title, "request_id_conflict", 409)
            row = db.execute("SELECT m.*,? AS from_name FROM mixes m WHERE id=?", (user["nickname"], receipt["mix_id"])).fetchone()
            return mix_json(row)
        other = db.execute("SELECT nickname,taste FROM accounts WHERE id=?", (peer,)).fetchone()
        first, second = stored_tracks(user["taste"]), stored_tracks(other["taste"])
        require(first and second, "taste_required", 409)
        count = db.execute("SELECT COUNT(*) FROM mix_requests WHERE sender=? AND created_at>?", (uid, now-86400)).fetchone()[0]
        require(count < 20, "mix_rate_limit", 429)
        songs = alternate(first, second)
        label = title or f'{user["nickname"]} × {other["nickname"]}'
        mid = uuid4().hex
        db.execute("INSERT INTO mixes(id,sender,recipient,title,tracks) VALUES(?,?,?,?,?)", (mid, uid, peer, label, packed(songs)))
        db.execute("INSERT INTO mix_requests VALUES(?,?,?,?,?,?)", (uid, key, peer, title, mid, now))
        return {"id": mid, "title": label, "from_name": user["nickname"], "tracks": songs}

    @staticmethod
    def me(db, user, query, now):
        uid = user["id"]
        require(not query or set(query) == {"mixes_before"})
        cursor = query.get("mixes_before", [str(2**63 - 1)])
        require(len(cursor) == 1 and re.fullmatch(r"[1-9][0-9]{0,18}", cursor[0]) and int(cursor[0]) <= 2**63 - 1)
        peers = db.execute("""SELECT id,nickname,presence,presence_until FROM accounts WHERE id IN
            (SELECT b FROM friends WHERE a=? UNION ALL SELECT a FROM friends WHERE b=?) ORDER BY nickname,id""", (uid, uid))
        friends = []
        for p in peers:
            friend = {"id": p["id"], "nickname": p["nickname"], "now_playing": None}
            if p["presence"] and p["presence_until"] and p["presence_until"] > now:
                song = stored_track(json.loads(p["presence"]))
                if song:
                    friend.update(now_playing=song, presence_expires_in=p["presence_until"] - now)
            friends.append(friend)
        requests = db.execute("""SELECT a.id,a.nickname FROM requests r JOIN accounts a ON r.sender=a.id
                                 WHERE recipient=? ORDER BY a.nickname,a.id""", (uid,))
        invites = db.execute("""SELECT i.id,i.sender AS from_id,a.nickname AS from_name,i.link,i.expires-? AS expires_in FROM invites i
                              JOIN accounts a ON i.sender=a.id WHERE i.recipient=? AND i.dismissed=0
                              AND i.expires>? ORDER BY i.expires DESC,i.id""", (now, uid, now))
        mixes = db.execute("""SELECT m.*,a.nickname AS from_name FROM mixes m JOIN accounts a ON m.sender=a.id
                            WHERE (m.sender=? OR m.recipient=?) AND m.seq<? ORDER BY m.seq DESC LIMIT ?""",
                           (uid, uid, int(cursor[0]), MIX_PAGE + 1)).fetchall()
        return {"id": uid, "nickname": user["nickname"], "code": user["code"], "friends": friends,
                "requests": [dict(r) for r in requests], "invites": [dict(i) for i in invites],
                "mixes": [mix_json(m) for m in mixes[:MIX_PAGE]],
                "next_mixes_before": mixes[MIX_PAGE-1]["seq"] if len(mixes) > MIX_PAGE else None}

    def expire(self):
        with closing(self.connect()) as db:
            now = int(self.clock())
            db.execute("UPDATE accounts SET presence=NULL,presence_until=NULL WHERE presence_until<=?", (now,))
            db.execute("DELETE FROM invites WHERE expires<=?", (now,))


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Requests, codes, authorization and bodies are private.

    def reply(self, status, payload):
        data = packed(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def send_error(self, code, message=None, explain=None):
        self.reply(code, {"error": "unsupported_method" if code == 501 else "invalid_request"})

    def dispatch(self):
        try:
            require(len(self.path) <= 256 and self.path.startswith("/") and not self.path.startswith("//"))
            path, _, query = self.path.partition("?")
            params = parse_qs(query, keep_blank_values=True, max_num_fields=5)
            create = path == "/v1/accounts" and self.command == "POST"
            self.server.check_rate(self.client_address[0], create)
            require(self.headers.get("Transfer-Encoding") is None)
            # Multiple credentials are ambiguous, not proof of a revoked token.
            require(len(self.headers.get_all("Authorization", [])) <= 1)
            lengths = self.headers.get_all("Content-Length", [])
            require(len(lengths) <= 1 and (not lengths or re.fullmatch(r"[0-9]{1,10}", lengths[0])))
            length = int(lengths[0]) if lengths else 0
            require(length <= MAX_BODY, "body_too_large", 413)
            body = {}
            if length:
                require(self.command in ("POST", "PUT") and len(self.headers.get_all("Content-Type", [])) == 1
                        and self.headers.get_content_type() == "application/json")
                raw = self.rfile.read(length)
                require(len(raw) == length)
                body = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_fields, parse_constant=invalid_constant)
                require(isinstance(body, dict))
            require(not query or (self.command == "GET" and path == "/v1/me"))
            result = self.server.store.handle(self.command, path, params, self.headers.get("Authorization"), body)
            self.reply(201 if create else 200, result)
        except Problem as e:
            self.reply(e.status, {"error": e.code})
        except (ValueError, RecursionError, UnicodeError):
            self.reply(400, {"error": "invalid_request"})
        except sqlite3.Error:
            self.reply(503, {"error": "database_unavailable"})

    do_GET = do_PUT = do_POST = do_DELETE = dispatch


class Server(ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self, address, store):
        self.store = store
        self.slots = threading.BoundedSemaphore(24)
        self.rate_lock = threading.Lock()
        self.buckets = {}
        self.maintenance = time.monotonic() + 60
        super().__init__(address, Handler)

    def get_request(self):
        conn, address = super().get_request()
        conn.settimeout(10)
        return conn, address

    def process_request(self, request, address):
        self.slots.acquire()
        try:
            super().process_request(request, address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # A closed mobile connection must not emit a raw request/traceback.
        pass

    def check_rate(self, ip, create):
        with self.rate_lock:
            now = time.monotonic()
            key = ip, create
            count, until = self.buckets.get(key, (0, 0))
            if now >= until:
                if len(self.buckets) >= 4096:
                    self.buckets = {k: v for k, v in self.buckets.items() if v[1] > now}
                    require(key in self.buckets or len(self.buckets) < 4096, "rate_limited", 429)
                count, until = 0, now + (600 if create else 60)
            require(count < (8 if create else 240), "rate_limited", 429)
            self.buckets[key] = (count + 1, until)

    def service_actions(self):
        if time.monotonic() >= self.maintenance:
            self.maintenance = time.monotonic() + 60
            try:
                self.store.expire()
            except sqlite3.Error:
                pass  # Reads also enforce the deadline; retry physical cleanup next minute.


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", default=str(Path.home() / ".bitchord-friends.sqlite3"))
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    os.umask(0o077)
    with Server((args.bind, args.port), Store(args.db)) as service:
        try:
            service.serve_forever()
        except KeyboardInterrupt:
            pass
