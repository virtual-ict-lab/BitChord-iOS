import concurrent.futures
import http.client
import json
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

    def call(self, method, route, data=None, who=None, expected=200, extra_headers=None):
        headers = {"Content-Type": "application/json"}
        headers.update(extra_headers or {})
        if who is not None:
            headers["Authorization"] = "Bearer " + who["token"]
        conn = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        try:
            conn.request(method, "/v1" + route, None if data is None else json.dumps(data).encode(), headers)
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
        for key in (self.a["code"], self.a["token"], '"taste"'):
            self.assertNotIn(key, json.dumps(view))
        self.now += PRESENCE_TTL
        self.assertIsNone(self.me(self.b)["friends"][0]["now_playing"])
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
                        "bitchord://party/ABC123?server=https://music.test&server=https://other.test"):
            self.call("POST", endpoint, {"link": invalid}, self.a, 400)
        self.call("POST", endpoint, {"link": link}, self.a)
        self.call("POST", endpoint, {"link": link}, self.a)
        invites = self.me(self.b)["invites"]
        self.assertEqual(len(invites), 1)
        inv = invites[0]
        self.assertEqual(inv, {"id": inv["id"], "from_id": self.a["id"], "from_name": "Alice", "link": link})
        self.assertFalse(self.me(self.c)["invites"])
        self.call("DELETE", "/invites/" + inv["id"], who=self.c)
        self.assertEqual(self.me(self.b)["invites"], invites)
        self.call("DELETE", "/invites/" + inv["id"], who=self.b)
        self.call("POST", endpoint, {"link": link}, self.a)
        self.assertFalse(self.me(self.b)["invites"])
        self.call("POST", endpoint, {"link": "bitchord://party/DET456"}, self.a)
        self.assertEqual(len(self.me(self.b)["invites"]), 1)
        self.now += INVITE_TTL
        self.assertFalse(self.me(self.b)["invites"])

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
        self.call("POST", endpoint, req, self.a, 403)
        self.befriend(self.a, self.b)
        self.assertEqual(self.call("POST", endpoint, req, self.a, 410)["error"], "mix_removed")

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
