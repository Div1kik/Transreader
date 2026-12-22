import json
import os
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request

from transreader_server import build_server


class ServerTestCase(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.db_path = os.path.join(self.tmpdir.name, "test.db")
        self.server = build_server(self.db_path, "127.0.0.1", 0)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(
            target=self.server.serve_forever, daemon=True
        )
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=3)
        self.tmpdir.cleanup()

    def request(self, method, path, payload=None, token=None):
        url = f"http://127.0.0.1:{self.port}{path}"
        data = None
        headers = {}
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
            headers["Content-Type"] = "application/json"
        if token:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(
            url, data=data, headers=headers, method=method
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode("utf-8"))

    def register(self, username="reader", password="secret123"):
        status, body = self.request(
            "POST",
            "/api/auth/register",
            {"username": username, "password": password},
        )
        self.assertEqual(status, 201, body)
        return body["token"]

    def test_health(self):
        status, body = self.request("GET", "/api/health")
        self.assertEqual(status, 200)
        self.assertTrue(body["ok"])

    def test_register_and_login(self):
        token = self.register("Alice", "qwerty1")
        self.assertTrue(len(token) >= 32)

        status, body = self.request("GET", "/api/me", token=token)
        self.assertEqual(status, 200)
        self.assertEqual(body["username"], "Alice")

        status, body = self.request(
            "POST", "/api/auth/login", {"username": "alice", "password": "qwerty1"}
        )
        self.assertEqual(status, 200)
        self.assertIn("token", body)

        status, _ = self.request(
            "POST", "/api/auth/login", {"username": "alice", "password": "wrong"}
        )
        self.assertEqual(status, 401)

    def test_register_validation_and_duplicates(self):
        status, _ = self.request(
            "POST", "/api/auth/register", {"username": "a", "password": "secret1"}
        )
        self.assertEqual(status, 400)
        status, _ = self.request(
            "POST", "/api/auth/register", {"username": "valid", "password": "123"}
        )
        self.assertEqual(status, 400)
        self.register("valid", "secret1")
        status, _ = self.request(
            "POST", "/api/auth/register", {"username": "VALID", "password": "other1"}
        )
        self.assertEqual(status, 400)

    def test_requires_auth(self):
        status, _ = self.request("GET", "/api/sync/changes?since=0")
        self.assertEqual(status, 401)
        status, _ = self.request("POST", "/api/sync/push", {"items": []})
        self.assertEqual(status, 401)
        status, _ = self.request(
            "GET", "/api/sync/changes?since=0", token="bad-token"
        )
        self.assertEqual(status, 401)

    def test_push_and_pull(self):
        token = self.register()
        item = {
            "collection": "books",
            "id": "book-1",
            "updated_at": 1000,
            "deleted": False,
            "data": {"id": "book-1", "title": "Книга", "lastPageIndex": 5},
        }
        status, body = self.request(
            "POST", "/api/sync/push", {"items": [item]}, token=token
        )
        self.assertEqual(status, 200)
        self.assertEqual(len(body["applied"]), 1)
        self.assertEqual(body["rejected"], [])

        status, body = self.request("GET", "/api/sync/changes?since=0", token=token)
        self.assertEqual(status, 200)
        self.assertEqual(len(body["items"]), 1)
        got = body["items"][0]
        self.assertEqual(got["id"], "book-1")
        self.assertEqual(got["data"]["title"], "Книга")
        self.assertEqual(got["updated_at"], 1000)
        cursor = body["server_time"]
        self.assertGreaterEqual(cursor, 1000)

        # Повторный pull с курсором ничего не возвращает.
        status, body2 = self.request(
            "GET", f"/api/sync/changes?since={cursor}", token=token
        )
        self.assertEqual(body2["items"], [])

    def test_lww_rejects_older_updates(self):
        token = self.register()
        items = [
            {
                "collection": "dictionary",
                "id": "word",
                "updated_at": 5000,
                "data": {"translatedText": "новая"},
            }
        ]
        self.request("POST", "/api/sync/push", {"items": items}, token=token)

        older = [
            {
                "collection": "dictionary",
                "id": "word",
                "updated_at": 4000,
                "data": {"translatedText": "старая"},
            }
        ]
        status, body = self.request(
            "POST", "/api/sync/push", {"items": older}, token=token
        )
        self.assertEqual(status, 200)
        self.assertEqual(body["applied"], [])
        self.assertEqual(len(body["rejected"]), 1)

        status, changelog = self.request(
            "GET", "/api/sync/changes?since=0", token=token
        )
        self.assertEqual(changelog["items"][0]["data"]["translatedText"], "новая")

    def test_tombstone_deletion(self):
        token = self.register()
        self.request(
            "POST",
            "/api/sync/push",
            {
                "items": [
                    {
                        "collection": "bookmarks",
                        "id": "b-1",
                        "updated_at": 100,
                        "data": {"quoteText": "цитата"},
                    }
                ]
            },
            token=token,
        )
        status, body = self.request(
            "POST",
            "/api/sync/push",
            {
                "items": [
                    {
                        "collection": "bookmarks",
                        "id": "b-1",
                        "updated_at": 200,
                        "deleted": True,
                        "data": {},
                    }
                ]
            },
            token=token,
        )
        self.assertEqual(status, 200)
        self.assertEqual(len(body["applied"]), 1)

        status, changelog = self.request(
            "GET", "/api/sync/changes?since=150", token=token
        )
        self.assertEqual(len(changelog["items"]), 1)
        self.assertTrue(changelog["items"][0]["deleted"])

    def test_users_are_isolated(self):
        token_a = self.register("user_a", "secret1")
        token_b = self.register("user_b", "secret2")
        self.request(
            "POST",
            "/api/sync/push",
            {
                "items": [
                    {
                        "collection": "books",
                        "id": "private",
                        "updated_at": 10,
                        "data": {"title": "A"},
                    }
                ]
            },
            token=token_a,
        )
        status, body = self.request(
            "GET", "/api/sync/changes?since=0", token=token_b
        )
        self.assertEqual(body["items"], [])

    def test_logout_invalidates_token(self):
        token = self.register()
        status, _ = self.request("POST", "/api/auth/logout", {}, token=token)
        self.assertEqual(status, 200)
        status, _ = self.request("GET", "/api/me", token=token)
        self.assertEqual(status, 401)


    def request_raw(self, method, path, data, token=None):
        url = f"http://127.0.0.1:{self.port}{path}"
        headers = {"Content-Type": "application/octet-stream"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(
            url, data=data, headers=headers, method=method
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    def test_user_files_upload_download_list_delete(self):
        token = self.register()
        payload = bytes(range(256)) * 10
        status, raw = self.request_raw(
            "POST", "/api/files/upload?key=comics/book1/ch0/0000.jpg", payload, token
        )
        self.assertEqual(status, 200, raw[:200])

        status, raw = self.request_raw(
            "GET", "/api/files/download?key=comics/book1/ch0/0000.jpg", None, token
        )
        self.assertEqual(status, 200)
        self.assertEqual(raw, payload)

        status, body = self.request("GET", "/api/files/list", token=token)
        self.assertEqual(status, 200)
        self.assertEqual(len(body["files"]), 1)
        self.assertEqual(body["files"][0]["key"], "comics/book1/ch0/0000.jpg")
        self.assertEqual(body["files"][0]["size"], len(payload))

        status, body = self.request(
            "POST",
            "/api/files/delete",
            {"key": "comics/book1/ch0/0000.jpg"},
            token=token,
        )
        self.assertEqual(status, 200)
        self.assertTrue(body["removed"])
        status, _ = self.request_raw(
            "GET", "/api/files/download?key=comics/book1/ch0/0000.jpg", None, token
        )
        self.assertEqual(status, 404)
        status, body = self.request("GET", "/api/files/list", token=token)
        self.assertEqual(body["files"], [])

    def test_user_files_are_isolated(self):
        token_a = self.register("files_a", "secret1")
        token_b = self.register("files_b", "secret2")
        self.request_raw(
            "POST", "/api/files/upload?key=secret.txt", b"private", token_a
        )
        status, _ = self.request_raw(
            "GET", "/api/files/download?key=secret.txt", None, token_b
        )
        self.assertEqual(status, 404)
        status, body = self.request("GET", "/api/files/list", token=token_b)
        self.assertEqual(body["files"], [])

    def test_files_require_auth(self):
        status, _ = self.request_raw(
            "POST", "/api/files/upload?key=x.bin", b"abc", None
        )
        self.assertEqual(status, 401)
        status, _ = self.request_raw(
            "GET", "/api/files/download?key=x.bin", None, None
        )
        self.assertEqual(status, 401)
        status, _ = self.request("GET", "/api/files/list")
        self.assertEqual(status, 401)

    def test_shared_publish_flow(self):
        owner = self.register("owner1", "secret1")
        other = self.register("other1", "secret2")
        publish = {
            "title": "Общая книга",
            "author": "Автор",
            "series": "Цикл",
            "series_index": 2,
            "format": "CBZ",
            "data": {"pages": [{"pageIndex": 0, "file": "comics/ch0/0000.jpg"}]},
            "files": ["comics/ch0/0000.jpg", "cover.jpg"],
        }
        status, body = self.request(
            "POST", "/api/shared/publish", publish, token=owner
        )
        self.assertEqual(status, 201, body)
        book_id = body["id"]

        # Черновик не виден и не финализируется без файлов.
        status, lst = self.request("GET", "/api/shared/list", token=other)
        self.assertEqual(lst["items"], [])
        status, _ = self.request(
            "POST", "/api/shared/finalize", {"id": book_id}, token=owner
        )
        self.assertEqual(status, 400)

        image = b"\xff\xd8fake-jpeg-data"
        status, raw = self.request_raw(
            "POST",
            f"/api/shared/file?book={book_id}&path=comics/ch0/0000.jpg",
            image,
            owner,
        )
        self.assertEqual(status, 200, raw[:200])
        status, raw = self.request_raw(
            "POST",
            f"/api/shared/file?book={book_id}&path=cover.jpg",
            b"cover",
            owner,
        )
        self.assertEqual(status, 200)

        # Чужой пользователь не может загружать файлы в чужую публикацию.
        status, _ = self.request_raw(
            "POST",
            f"/api/shared/file?book={book_id}&path=cover.jpg",
            b"hack",
            other,
        )
        self.assertEqual(status, 403)

        status, body = self.request(
            "POST", "/api/shared/finalize", {"id": book_id}, token=owner
        )
        self.assertEqual(status, 200, body)

        status, lst = self.request("GET", "/api/shared/list", token=other)
        self.assertEqual(len(lst["items"]), 1)
        item = lst["items"][0]
        self.assertEqual(item["title"], "Общая книга")
        self.assertEqual(item["series"], "Цикл")
        self.assertEqual(item["series_index"], 2)
        self.assertEqual(item["owner"], "owner1")
        self.assertFalse(item["mine"])
        self.assertTrue(item["has_cover"])
        self.assertEqual(item["size_bytes"], len(image) + 5)

        status, lst_owner = self.request("GET", "/api/shared/list", token=owner)
        self.assertTrue(lst_owner["items"][0]["mine"])

        status, found = self.request(
            "GET", "/api/shared/list?q=" + urllib.parse.quote("Общая"), token=other
        )
        self.assertEqual(len(found["items"]), 1)
        status, empty = self.request(
            "GET", "/api/shared/list?q=nomatch", token=other
        )
        self.assertEqual(empty["items"], [])

        status, got = self.request("GET", f"/api/shared/get?id={book_id}", token=other)
        self.assertEqual(status, 200)
        self.assertEqual(got["book"]["data"]["pages"][0]["pageIndex"], 0)
        paths = {f["path"] for f in got["book"]["files"]}
        self.assertEqual(paths, {"comics/ch0/0000.jpg", "cover.jpg"})

        status, raw = self.request_raw(
            "GET",
            f"/api/shared/file?book={book_id}&path=comics/ch0/0000.jpg",
            None,
            other,
        )
        self.assertEqual(status, 200)
        self.assertEqual(raw, image)

        # Удалить может только владелец.
        status, _ = self.request(
            "POST", "/api/shared/remove", {"id": book_id}, token=other
        )
        self.assertEqual(status, 404)
        status, body = self.request(
            "POST", "/api/shared/remove", {"id": book_id}, token=owner
        )
        self.assertEqual(status, 200)
        status, lst = self.request("GET", "/api/shared/list", token=other)
        self.assertEqual(lst["items"], [])
        status, _ = self.request_raw(
            "GET",
            f"/api/shared/file?book={book_id}&path=comics/ch0/0000.jpg",
            None,
            other,
        )
        self.assertEqual(status, 404)

    def test_shared_publish_validation(self):
        token = self.register("validator", "secret1")
        status, _ = self.request(
            "POST",
            "/api/shared/publish",
            {"title": "", "format": "FB2", "data": {}, "files": []},
            token=token,
        )
        self.assertEqual(status, 400)
        status, _ = self.request(
            "POST",
            "/api/shared/publish",
            {"title": "X", "format": "EXE", "data": {}, "files": []},
            token=token,
        )
        self.assertEqual(status, 400)
        status, _ = self.request(
            "POST",
            "/api/shared/publish",
            {
                "title": "X",
                "format": "FB2",
                "data": {},
                "files": ["../escape.txt"],
            },
            token=token,
        )
        self.assertEqual(status, 400)
        status, _ = self.request(
            "POST",
            "/api/shared/publish",
            {"title": "X", "format": "FB2", "data": {}, "files": []},
        )
        self.assertEqual(status, 401)


if __name__ == "__main__":
    unittest.main()
