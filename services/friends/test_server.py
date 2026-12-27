import concurrent.futures
import http.client
import json
import socket
import sqlite3
import tempfile
import threading
import unittest
from contextlib import closing
from pathlib import Path

from server import INVITE_TTL, MAX_BODY, MIX_PAGE, PRESENCE_TTL, Server, Store


class FriendsHTTPTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.db = Path(self.temp.name) / "friends.sqlite3"
        self.now = 1_900_000_000
        self.start()
        self.addCleanup(self.stop)
        self.a, self.b, self.c = [self.call("POST", "/accounts", {"nickname": name}, expected=201)
                                  for name in ("Alice", "Bob", "Carol")]
        self.song = {"id": "aBcD12345_-", "title": "共有する曲", "artist": "歌手",
                     "thumbnail_url": "https://i.ytimg.com/vi/aBcD12345_-/hqdefault.jpg"}
        self.other = {"id": "next12345_-", "title": "Second", "artist": ""}

    def start(self):
        self.server = Server(("127.0.0.1", 0), Store(self.db, lambda: self.now))
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": .01}, daemon=True)
        self.thread.start()

    def stop(self):
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()

    def call(self, method, route, data=None, who=None, expected=200, extra_headers=None, *, end_write=False):
        headers = {"Content-Type": "application/json"}
        headers.update(extra_headers or {})
        if who is not None:
            headers["Authorization"] = "Bearer " + who["token"]
        conn = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        try:
            if data is not None and not isinstance(data, bytes):
                data = json.dumps(data).encode()
            conn.request(method, "/v1" + route, data, headers)
            if end_write:
                conn.sock.shutdown(socket.SHUT_WR)
            response = conn.getresponse()
            value = json.loads(response.read())
            self.assertEqual(response.status, expected, value)
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            return value
        finally:
            conn.close()

    def me(self, who):
        return self.call("GET", "/me", who=who)

    def befriend(self, sender, recipient):
        self.call("POST", "/requests", {"code": recipient["code"]}, sender)
        self.call("POST", "/requests/" + sender["id"] + "/accept", who=recipient)

    def test_consent_presence_and_deletion(self):
        self.assertEqual(self.call("GET", "/me", expected=401), {"error": "unauthorized"})
        self.assertEqual(self.call("POST", "/requests", {"code": self.a["code"]}, self.a, 400)["error"], "self_request")
        for _ in range(2):
            self.call("POST", "/requests", {"code": self.b["code"]}, self.a)
        pending = self.me(self.b)["requests"]
        self.assertEqual(pending, [{"id": self.a["id"], "nickname": "Alice"}])
        self.call("POST", "/requests/" + self.a["id"] + "/accept", who=self.c, expected=404)
        self.call("POST", "/requests/" + self.a["id"] + "/decline", who=self.b)
        self.assertFalse(self.me(self.b)["friends"])
        self.assertFalse(self.me(self.b)["requests"])
        self.befriend(self.a, self.b)
        self.call("POST", "/requests/" + self.a["id"] + "/accept", who=self.b)
        self.call("PUT", "/presence", {"track": self.song}, self.a)
        self.assertEqual(self.me(self.b)["friends"][0]["now_playing"], self.song)
        self.assertEqual(self.me(self.c)["friends"], [])
        view = self.me(self.b)
        self.assertEqual(view["friends"][0]["presence_expires_in"], PRESENCE_TTL)
        for key in (self.a["code"], self.a["token"], '"taste"'):
            self.assertNotIn(key, json.dumps(view))
        self.now += PRESENCE_TTL - 1
        self.assertEqual(self.me(self.b)["friends"][0]["presence_expires_in"], 1)
        self.now += 1
        self.assertIsNone(self.me(self.b)["friends"][0]["now_playing"])
        self.assertNotIn("presence_expires_in", self.me(self.b)["friends"][0])
        self.call("PUT", "/presence", {"track": self.other}, self.a)
        self.call("PUT", "/presence", {"track": None}, self.a)
        self.assertIsNone(self.me(self.b)["friends"][0]["now_playing"])
        self.call("DELETE", "/account", who=self.a)
        self.assertFalse(self.me(self.b)["friends"])
        self.call("GET", "/me", who=self.a, expected=401)

    def test_party_target_expiration_and_invite_retry(self):
        link = "bitchord://party/ABC123?server=https%3A%2F%2Fjam.example%2Fprefix"
        endpoint = "/friends/" + self.b["id"] + "/party"
        self.call("POST", endpoint, {"link": link}, self.a, 403)
        self.befriend(self.a, self.b)
        for invalid in ("https://other.example/invite/ABC123", "bitchord://party/ABC123?server=http://u:p@example.test",
                        "bitchord://party/ABC123?server=https%3A%2F%2Fmusic.test%2F%252e%252e",
                        "bitchord://party/ABC123?server=https://music.test&server=https://other.test",
                        "bitchord://party/ABC123?server=https://[::1]extra",
                         "bitchord://party/ABC123?server=https://192.168.1",
                         "bitchord://party/ABC123?server=https://192.168.0.001",
                         "bitchord://party/ABC123?server=https://192.168.0.256",
                        "bitchord://party/ABC123?server=https://music.test/path%25C2%2581"):
            self.call("POST", endpoint, {"link": invalid}, self.a, 400)
        self.call("POST", endpoint, {"link": link}, self.a)
        self.call("POST", endpoint, {"link": link}, self.a)
        invites = self.me(self.b)["invites"]
        self.assertEqual(len(invites), 1)
        inv = invites[0]
        self.assertEqual(inv, {"id": inv["id"], "from_id": self.a["id"], "from_name": "Alice",
                               "link": link, "expires_in": INVITE_TTL})
        self.assertFalse(self.me(self.c)["invites"])
        self.call("DELETE", "/invites/" + inv["id"], who=self.c)
        self.assertEqual(self.me(self.b)["invites"], invites)
        self.call("DELETE", "/invites/" + inv["id"], who=self.b)
        self.call("POST", endpoint, {"link": link}, self.a)
        self.assertFalse(self.me(self.b)["invites"])
        self.call("POST", endpoint, {"link": "bitchord://party/DET456?server=https://[::1]:8765"}, self.a)
        self.assertEqual(len(self.me(self.b)["invites"]), 1)
        self.now += INVITE_TTL - 1
        self.assertEqual(self.me(self.b)["invites"][0]["expires_in"], 1)
        self.now += 1
        self.assertFalse(self.me(self.b)["invites"])

    def test_crossed_requests_and_concurrent_removal(self):
        pairs = ((self.a, self.b), (self.b, self.a))
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as workers:
            def both(action):
                jobs = [workers.submit(action, me, peer) for me, peer in pairs]
                for job in jobs:
                    self.assertEqual(job.result(), {"ok": True})

            both(lambda me, peer: self.call("POST", "/requests", {"code": peer["code"]}, me))
            both(lambda me, peer: self.call("POST", "/requests/" + peer["id"] + "/accept", who=me))
            for me, peer in pairs:
                view = self.me(me)
                self.assertEqual([f["id"] for f in view["friends"]], [peer["id"]])
                self.assertFalse(view["requests"])
                self.call("PUT", "/presence", {"track": self.song}, me)
                self.call("POST", "/friends/" + peer["id"] + "/party",
                          {"link": "bitchord://party/ABC123?server=http://192.168.0.2:8080"}, me)
            both(lambda me, peer: self.call("DELETE", "/friends/" + peer["id"], who=me))

        for me, peer in pairs:
            view = self.me(me)
            for key in ("friends", "requests", "invites", "mixes"):
                self.assertFalse(view[key])
            self.call("POST", "/requests/" + peer["id"] + "/accept", who=me, expected=404)
            self.call("POST", "/friends/" + peer["id"] + "/party", {"link": "bitchord://party/ABC123"}, me, 403)
            self.call("POST", "/friends/" + peer["id"] + "/mix", {"request_id": "late"}, me, 403)

    def test_durable_mix_and_opt_in(self):
        self.befriend(self.a, self.b)
        self.befriend(self.a, self.c)
        endpoint = "/friends/" + self.b["id"] + "/mix"
        req = {"request_id": "stable-key", "title": "二人のミックス"}
        self.call("POST", endpoint, req, self.a, 409)
        self.call("PUT", "/taste", {"tracks": [dict(self.song, thumbnail_url="https://private.example/image?token=secret")]}, self.a)
        self.call("POST", endpoint, req, self.a, 409)
        third = dict(self.other, id="third12345_")
        self.call("PUT", "/taste", {"tracks": [self.other, self.song, third]}, self.b)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(lambda _: self.call("POST", endpoint, req, self.a), range(6)))
        expected = results[0]
        self.assertTrue(all(value == expected for value in results))
        self.assertEqual([t["id"] for t in expected["tracks"]], [self.song["id"], self.other["id"], third["id"]])
        self.assertNotIn("thumbnail_url", expected["tracks"][0])
        for account in (self.a, self.b):
            self.assertEqual(self.me(account)["mixes"], [expected])
        self.assertEqual(self.me(self.c)["mixes"], [])
        self.call("PUT", "/taste", {"tracks": []}, self.b)
        self.stop()
        self.start()
        self.assertEqual(self.call("POST", endpoint, req, self.a), expected)
        self.assertEqual(self.call("POST", endpoint, dict(req, title="changed"), self.a, 409)["error"], "request_id_conflict")
        self.assertEqual(self.call("POST", "/friends/" + self.c["id"] + "/mix", req, self.a, 409)["error"], "request_id_conflict")
        self.call("DELETE", "/friends/" + self.b["id"], who=self.a)
        self.assertFalse(self.me(self.b)["mixes"])
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT request_id,mix_id,supplied_title FROM mix_requests").fetchall(),
                             [(req["request_id"], None, None)])
        self.call("POST", endpoint, req, self.a, 403)
        self.befriend(self.a, self.b)
        self.assertEqual(self.call("POST", endpoint, req, self.a, 410)["error"], "mix_removed")

    def test_ambiguous_or_incomplete_updates_preserve_presence(self):
        self.befriend(self.a, self.b)
        self.call("PUT", "/presence", {"track": self.song}, self.a)
        self.call("PUT", "/presence", {"track": None}, self.a, 400,
                  extra_headers={"authorization": "Bearer " + self.c["token"]})
        self.call("PUT", "/presence", {"track": None}, self.a, 400,
                  extra_headers={"content-type": "text/plain"})
        self.call("PUT", "/presence", b'{"track":null}', self.a, 400,
                  extra_headers={"Content-Length": "20"}, end_write=True)
        for body in (b'{"track":{},"track":null}', b'{"track":null,"x":NaN}',
                     b'{"track":{"id":"aBcD12345_-","title":"A","title":"B","artist":""}}'):
            self.call("PUT", "/presence", body, self.a, 400)
        self.assertEqual(self.me(self.b)["friends"][0]["now_playing"], self.song)

    def test_track_title_must_remain_visible_after_client_cleaning(self):
        for title in ("\u0081foo", "\u200b", " \u200d \ufeff "):
            self.call("PUT", "/presence", {"track": dict(self.song, title=title)}, self.a, 400)
        self.call("PUT", "/presence", {"track": dict(self.song, title="👩\u200d🎤")}, self.a)

    def test_existing_database_ignores_unreadable_tracks_and_scrubs_removed_titles(self):
        self.befriend(self.a, self.b)
        for who in (self.a, self.b):
            self.call("PUT", "/taste", {"tracks": [self.song]}, who)
        endpoint = "/friends/" + self.b["id"] + "/mix"
        req = {"request_id": "live", "title": "still shared"}
        live = self.call("POST", endpoint, req, self.a)

        # Recreate rows written by the older server, then open the same DB.
        unreadable = dict(self.other, title="\u200b")
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("""INSERT INTO mix_requests(sender,request_id,recipient,supplied_title,created_at)
                          VALUES(?,'old',?,'removed',?)""", (self.a["id"], self.b["id"], self.now))
            db.execute("UPDATE accounts SET taste=?, presence=?, presence_until=? WHERE id=?",
                       (json.dumps([unreadable]), json.dumps(unreadable), self.now + 100, self.a["id"]))
            db.execute("UPDATE mixes SET tracks=?", (json.dumps([unreadable, self.song]),))
            db.commit()
        self.stop()
        self.start()
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(dict(db.execute("SELECT request_id,supplied_title FROM mix_requests")),
                             {"old": None, "live": req["title"]})
        view = self.me(self.b)
        self.assertIsNone(view["friends"][0]["now_playing"])
        self.assertEqual(view["mixes"], [live])
        self.assertEqual(self.call("POST", endpoint, req, self.a), live)
        self.assertEqual(self.call("POST", endpoint, {"request_id": "old"}, self.a, 410)["error"], "mix_removed")
        self.assertEqual(self.call("POST", endpoint, {"request_id": "new"}, self.a, 409)["error"], "taste_required")

    def test_input_bounds_and_mix_pagination(self):
        self.befriend(self.a, self.b)
        self.call("PUT", "/taste", {"tracks": [self.song] * 21}, self.a, 400)
        self.call("PUT", "/presence", {"track": dict(self.song, id="file:///private")}, self.a, 400)
        self.call("PUT", "/presence", who=self.a, expected=413,
                  extra_headers={"Content-Length": str(MAX_BODY + 1)})
        self.call("GET", "/me?mixes_before=999999999999999999999", who=self.a, expected=400)
        for user in (self.a, self.b):
            self.call("PUT", "/taste", {"tracks": [self.song]}, user)
        endpoint = "/friends/" + self.b["id"] + "/mix"
        mixes = [self.call("POST", endpoint, {"request_id": str(i)}, self.a) for i in range(MIX_PAGE+1)]
        view = self.me(self.b)
        self.assertEqual(view["mixes"], list(reversed(mixes[1:])))
        earlier = self.call("GET", "/me?mixes_before=" + str(view["next_mixes_before"]), who=self.b)
        self.assertEqual(earlier["mixes"], mixes[:1])
        self.assertIsNone(earlier["next_mixes_before"])
        self.call("DELETE", "/account", who=self.a)
        self.assertFalse(self.me(self.b)["mixes"])

    def test_removal_preserves_daily_mix_limit_until_expiry(self):
        self.befriend(self.a, self.b)
        for who in (self.a, self.b):
            self.call("PUT", "/taste", {"tracks": [self.song]}, who)
        endpoint = "/friends/" + self.b["id"] + "/mix"
        for i in range(20):
            req = {"request_id": str(i), "title": "Shared"}
            last = self.call("POST", endpoint, req, self.a)
        self.assertEqual(self.call("POST", endpoint, req, self.a), last)
        self.call("DELETE", "/friends/" + self.a["id"], who=self.b)
        self.befriend(self.a, self.b)
        self.now += 86400 - 1
        new = {"request_id": "new"}
        self.assertEqual(self.call("POST", endpoint, new, self.a, 429)["error"], "mix_rate_limit")
        self.now += 1
        self.call("POST", endpoint, new, self.a)
        self.assertEqual(self.call("POST", endpoint, req, self.a, 410)["error"], "mix_removed")
        self.call("DELETE", "/account", who=self.b)
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM mix_requests").fetchone(), (0,))
            self.assertEqual(db.execute("PRAGMA foreign_key_check").fetchall(), [])

    def test_mix_skips_shared_song_before_taking_next_turn(self):
        self.befriend(self.a, self.b)
        alice_only = dict(self.song, id="alice12345_")
        bob_only = dict(self.song, id="bobcd12345_")
        self.call("PUT", "/taste", {"tracks": [self.song, alice_only]}, self.a)
        self.call("PUT", "/taste", {"tracks": [self.song, bob_only]}, self.b)
        mix = self.call("POST", "/friends/" + self.b["id"] + "/mix", {"request_id": "alternating"}, self.a)
        self.assertEqual(mix["tracks"], [self.song, bob_only, alice_only])

    def test_registration_budget_is_shared_behind_a_proxy(self):
        for _ in range(5):
            self.call("POST", "/accounts", {"nickname": "利用者"}, expected=201)
        limited = self.call("POST", "/accounts", {"nickname": "利用者"}, expected=429,
                            extra_headers={"X-Forwarded-For": "192.0.2.1"})
        self.assertEqual(limited, {"error": "rate_limited"})
        self.assertEqual(self.me(self.a)["id"], self.a["id"])

    def test_online_backup_includes_committed_wal(self):
        backup = self.db.with_name("backup.sqlite3")
        with closing(sqlite3.connect(self.db)) as source, closing(sqlite3.connect(backup)) as dest:
            self.assertEqual(source.execute("PRAGMA journal_mode").fetchone(), ("wal",))
            self.befriend(self.a, self.b)
            self.call("PUT", "/presence", {"track": self.song}, self.a)
            self.assertGreater(Path(str(self.db) + "-wal").stat().st_size, 0)
            source.backup(dest)
            self.assertEqual(dest.execute("PRAGMA quick_check").fetchone(), ("ok",))
        self.call("DELETE", "/account", who=self.a)
        self.stop()
        self.db = backup
        self.start()
        self.assertEqual(self.me(self.b)["friends"][0]["now_playing"], self.song)


if __name__ == "__main__":
    unittest.main()
