#!/usr/bin/env python3
"""TransReader sync server.

Минимальный сервер синхронизации и общей библиотеки на стандартной
библиотеке Python: SQLite + HTTP (ThreadingHTTPServer) + файловое хранилище.
Авторизация: логин/пароль (PBKDF2) и bearer-токены сессий.

API синхронизации:
  GET  /api/health
  POST /api/auth/register  {"username","password"} -> {"token","username"}
  POST /api/auth/login     {"username","password"} -> {"token","username"}
  POST /api/auth/logout
  GET  /api/me
  GET  /api/sync/changes?since=<ms>
  POST /api/sync/push      {"items":[{"collection","id","updated_at","deleted","data"}]}
Файлы пользователя (приватный бэкап):
  POST /api/files/upload?key=<key>   (тело — байты файла)
  GET  /api/files/download?key=<key>
  POST /api/files/delete             {"key": "..."}
  GET  /api/files/list
Общая библиотека (публикация только вручную):
  POST /api/shared/publish   {"title","author","series","series_index","format","data","files":[...]}
  POST /api/shared/file?book=<id>&path=<path>   (тело — байты файла, только владелец)
  POST /api/shared/finalize  {"id": <id>}
  GET  /api/shared/list?q=<поиск>
  GET  /api/shared/get?id=<id>
  GET  /api/shared/file?book=<id>&path=<path>
  POST /api/shared/remove    {"id": <id>}
"""

import argparse
import hashlib
import json
import os
import secrets
import shutil
import sqlite3
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_BODY_BYTES = 64 * 1024 * 1024
PBKDF2_ITERATIONS = 120_000
VALID_COLLECTIONS = {
    "books",
    "bookmarks",
    "dictionary",
    "book_content",
    "comic_pages",
}
VALID_FORMATS = {"FB2", "EPUB", "TXT", "PDF", "CBZ", "CBR"}
USERNAME_MIN = 3
USERNAME_MAX = 32
PASSWORD_MIN = 4
MAX_SHARED_FILES = 1000


def now_ms() -> int:
    return int(time.time() * 1000)


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac(
        "sha256", password.encode("utf-8"), salt, PBKDF2_ITERATIONS
    )
    return f"pbkdf2${PBKDF2_ITERATIONS}${salt.hex()}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    try:
        method, iters_s, salt_hex, hash_hex = stored.split("$")
        if method != "pbkdf2":
            return False
        iters = int(iters_s)
        salt = bytes.fromhex(salt_hex)
        expected = bytes.fromhex(hash_hex)
    except (ValueError, AttributeError):
        return False
    digest = hashlib.pbkdf2_hmac(
        "sha256", password.encode("utf-8"), salt, iters
    )
    return secrets.compare_digest(digest, expected)


def valid_username(username: str) -> bool:
    if not (USERNAME_MIN <= len(username) <= USERNAME_MAX):
        return False
    for ch in username:
        if not (ch.isalnum() or ch in "._-"):
            return False
    return True


def safe_rel_path(path: str) -> bool:
    if not isinstance(path, str) or not path or len(path) > 240:
        return False
    if path.startswith("/") or "\\" in path or "\x00" in path:
        return False
    parts = path.split("/")
    for part in parts:
        if part in ("", ".", ".."):
            return False
    return True


class Store:
    def __init__(self, db_path: str, files_dir: str):
        self.db_path = db_path
        self.files_dir = files_dir
        os.makedirs(self.files_dir, exist_ok=True)
        self._init_db()

    def connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=30)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA busy_timeout=30000")
        conn.execute("PRAGMA journal_mode=WAL")
        return conn

    def _init_db(self) -> None:
        conn = self.connect()
        try:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS users (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    username TEXT NOT NULL UNIQUE COLLATE NOCASE,
                    password_hash TEXT NOT NULL,
                    created_at INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS sessions (
                    token TEXT PRIMARY KEY,
                    user_id INTEGER NOT NULL,
                    created_at INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS sync_items (
                    user_id INTEGER NOT NULL,
                    collection TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    updated_at INTEGER NOT NULL,
                    deleted INTEGER NOT NULL DEFAULT 0,
                    data TEXT NOT NULL DEFAULT '{}',
                    PRIMARY KEY (user_id, collection, item_id)
                );
                CREATE INDEX IF NOT EXISTS idx_sync_items_updated
                    ON sync_items(user_id, updated_at);
                CREATE TABLE IF NOT EXISTS user_files (
                    user_id INTEGER NOT NULL,
                    file_key TEXT NOT NULL,
                    disk_name TEXT NOT NULL,
                    size INTEGER NOT NULL DEFAULT 0,
                    updated_at INTEGER NOT NULL,
                    PRIMARY KEY (user_id, file_key)
                );
                CREATE TABLE IF NOT EXISTS shared_books (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    owner_id INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    author TEXT NOT NULL DEFAULT '',
                    series TEXT NOT NULL DEFAULT '',
                    series_index INTEGER NOT NULL DEFAULT 0,
                    format TEXT NOT NULL,
                    data_json TEXT NOT NULL DEFAULT '{}',
                    files_json TEXT NOT NULL DEFAULT '[]',
                    ready INTEGER NOT NULL DEFAULT 0,
                    downloads INTEGER NOT NULL DEFAULT 0,
                    created_at INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS shared_files (
                    book_id INTEGER NOT NULL,
                    path TEXT NOT NULL,
                    disk_name TEXT NOT NULL,
                    size INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (book_id, path)
                );
                """
            )
            conn.commit()
        finally:
            conn.close()

    # --- пользователи и сессии ---

    def register(self, username: str, password: str):
        username = username.strip()
        if not valid_username(username):
            raise ValueError(
                "Логин: 3–32 символа, буквы, цифры, точка, дефис, подчёркивание"
            )
        if len(password) < PASSWORD_MIN:
            raise ValueError(
                f"Пароль должен быть не короче {PASSWORD_MIN} символов"
            )
        conn = self.connect()
        try:
            exists = conn.execute(
                "SELECT id FROM users WHERE username = ? COLLATE NOCASE",
                (username,),
            ).fetchone()
            if exists:
                raise ValueError("Пользователь с таким логином уже существует")
            cur = conn.execute(
                "INSERT INTO users (username, password_hash, created_at) VALUES (?, ?, ?)",
                (username, hash_password(password), now_ms()),
            )
            user_id = cur.lastrowid
            token = secrets.token_hex(32)
            conn.execute(
                "INSERT INTO sessions (token, user_id, created_at) VALUES (?, ?, ?)",
                (token, user_id, now_ms()),
            )
            conn.commit()
            return token, username
        finally:
            conn.close()

    def login(self, username: str, password: str):
        username = username.strip()
        conn = self.connect()
        try:
            row = conn.execute(
                "SELECT id, username, password_hash FROM users WHERE username = ? COLLATE NOCASE",
                (username,),
            ).fetchone()
            if row is None or not verify_password(password, row["password_hash"]):
                raise ValueError("Неверный логин или пароль")
            token = secrets.token_hex(32)
            conn.execute(
                "INSERT INTO sessions (token, user_id, created_at) VALUES (?, ?, ?)",
                (token, row["id"], now_ms()),
            )
            conn.commit()
            return token, row["username"]
        finally:
            conn.close()

    def logout(self, token: str) -> None:
        conn = self.connect()
        try:
            conn.execute("DELETE FROM sessions WHERE token = ?", (token,))
            conn.commit()
        finally:
            conn.close()

    def user_for_token(self, token: str):
        if not token:
            return None
        conn = self.connect()
        try:
            row = conn.execute(
                """
                SELECT u.id AS id, u.username AS username
                FROM sessions s JOIN users u ON u.id = s.user_id
                WHERE s.token = ?
                """,
                (token,),
            ).fetchone()
            if row is None:
                return None
            return {"id": row["id"], "username": row["username"]}
        finally:
            conn.close()

    # --- синхронизация ---

    def changes(self, user_id: int, since_ms: int):
        conn = self.connect()
        try:
            rows = conn.execute(
                """
                SELECT collection, item_id, updated_at, deleted, data
                FROM sync_items
                WHERE user_id = ? AND updated_at > ?
                ORDER BY updated_at ASC, collection ASC, item_id ASC
                """,
                (user_id, since_ms),
            ).fetchall()
            items = []
            max_ts = now_ms()
            for r in rows:
                try:
                    data = json.loads(r["data"])
                except (TypeError, ValueError):
                    data = {}
                items.append(
                    {
                        "collection": r["collection"],
                        "id": r["item_id"],
                        "updated_at": int(r["updated_at"]),
                        "deleted": bool(r["deleted"]),
                        "data": data,
                    }
                )
                if int(r["updated_at"]) > max_ts:
                    max_ts = int(r["updated_at"])
            return items, max_ts
        finally:
            conn.close()

    def push(self, user_id: int, items):
        if not isinstance(items, list):
            raise ValueError("Поле items должно быть списком")
        applied = []
        rejected = []
        conn = self.connect()
        try:
            with conn:
                for raw in items:
                    if not isinstance(raw, dict):
                        continue
                    collection = raw.get("collection")
                    item_id = raw.get("id")
                    if collection not in VALID_COLLECTIONS:
                        continue
                    if not isinstance(item_id, str) or not item_id:
                        continue
                    try:
                        updated_at = int(raw.get("updated_at") or 0)
                    except (TypeError, ValueError):
                        continue
                    deleted = 1 if raw.get("deleted") else 0
                    data = raw.get("data")
                    if data is None:
                        data = {}
                    data_json = json.dumps(
                        data, ensure_ascii=False, separators=(",", ":")
                    )

                    existing = conn.execute(
                        """
                        SELECT updated_at FROM sync_items
                        WHERE user_id = ? AND collection = ? AND item_id = ?
                        """,
                        (user_id, collection, item_id),
                    ).fetchone()
                    if existing is not None and updated_at < int(
                        existing["updated_at"]
                    ):
                        rejected.append({"collection": collection, "id": item_id})
                        continue
                    conn.execute(
                        """
                        INSERT INTO sync_items (user_id, collection, item_id, updated_at, deleted, data)
                        VALUES (?, ?, ?, ?, ?, ?)
                        ON CONFLICT(user_id, collection, item_id) DO UPDATE SET
                            updated_at = excluded.updated_at,
                            deleted = excluded.deleted,
                            data = excluded.data
                        """,
                        (user_id, collection, item_id, updated_at, deleted, data_json),
                    )
                    applied.append({"collection": collection, "id": item_id})
            cursor = now_ms()
            return applied, rejected, cursor
        finally:
            conn.close()

    # --- приватные файлы пользователя ---

    def _user_files_dir(self, user_id: int) -> str:
        path = os.path.join(self.files_dir, "users", str(user_id))
        os.makedirs(path, exist_ok=True)
        return path

    def put_user_file(self, user_id: int, key: str, data: bytes):
        if not key or len(key) > 500 or "\x00" in key:
            raise ValueError("Некорректный ключ файла")
        disk_name = hashlib.sha256(f"{user_id}:{key}".encode("utf-8")).hexdigest()
        dest = os.path.join(self._user_files_dir(user_id), disk_name)
        tmp = dest + ".tmp"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, dest)
        ts = now_ms()
        conn = self.connect()
        try:
            with conn:
                conn.execute(
                    """
                    INSERT INTO user_files (user_id, file_key, disk_name, size, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(user_id, file_key) DO UPDATE SET
                        disk_name = excluded.disk_name,
                        size = excluded.size,
                        updated_at = excluded.updated_at
                    """,
                    (user_id, key, disk_name, len(data), ts),
                )
            return ts
        finally:
            conn.close()

    def get_user_file(self, user_id: int, key: str):
        conn = self.connect()
        try:
            row = conn.execute(
                "SELECT disk_name, size FROM user_files WHERE user_id = ? AND file_key = ?",
                (user_id, key),
            ).fetchone()
            if row is None:
                return None
            path = os.path.join(self._user_files_dir(user_id), row["disk_name"])
            if not os.path.isfile(path):
                return None
            with open(path, "rb") as f:
                return f.read()
        finally:
            conn.close()

    def delete_user_file(self, user_id: int, key: str) -> bool:
        conn = self.connect()
        try:
            with conn:
                row = conn.execute(
                    "SELECT disk_name FROM user_files WHERE user_id = ? AND file_key = ?",
                    (user_id, key),
                ).fetchone()
                if row is None:
                    return False
                conn.execute(
                    "DELETE FROM user_files WHERE user_id = ? AND file_key = ?",
                    (user_id, key),
                )
            path = os.path.join(self._user_files_dir(user_id), row["disk_name"])
            try:
                if os.path.isfile(path):
                    os.remove(path)
            except OSError:
                pass
            return True
        finally:
            conn.close()

    def list_user_files(self, user_id: int):
        conn = self.connect()
        try:
            rows = conn.execute(
                "SELECT file_key, size, updated_at FROM user_files WHERE user_id = ? ORDER BY file_key ASC",
                (user_id,),
            ).fetchall()
            return [
                {
                    "key": r["file_key"],
                    "size": int(r["size"]),
                    "updated_at": int(r["updated_at"]),
                }
                for r in rows
            ]
        finally:
            conn.close()

    # --- общая библиотека ---

    def _shared_dir(self, book_id: int) -> str:
        return os.path.join(self.files_dir, "shared", str(book_id))

    def publish_shared(self, user_id: int, payload: dict) -> int:
        title = str(payload.get("title") or "").strip()
        if not title:
            raise ValueError("Не указано название книги")
        if len(title) > 300:
            title = title[:300]
        fmt = str(payload.get("format") or "").strip().upper()
        if fmt not in VALID_FORMATS:
            raise ValueError("Неподдерживаемый формат")
        author = str(payload.get("author") or "").strip()[:300]
        series = str(payload.get("series") or "").strip()[:300]
        try:
            series_index = int(payload.get("series_index") or 0)
        except (TypeError, ValueError):
            series_index = 0
        data = payload.get("data")
        if not isinstance(data, dict):
            raise ValueError("Поле data должно быть объектом")
        files = payload.get("files") or []
        if not isinstance(files, list) or len(files) > MAX_SHARED_FILES:
            raise ValueError("Некорректный список файлов")
        clean_files = []
        for f in files:
            if not safe_rel_path(f):
                raise ValueError(f"Некорректный путь файла: {f!r}")
            if f not in clean_files:
                clean_files.append(f)
        conn = self.connect()
        try:
            with conn:
                cur = conn.execute(
                    """
                    INSERT INTO shared_books
                        (owner_id, title, author, series, series_index, format, data_json, files_json, ready, downloads, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?)
                    """,
                    (
                        user_id,
                        title,
                        author,
                        series,
                        max(0, series_index),
                        fmt,
                        json.dumps(data, ensure_ascii=False, separators=(",", ":")),
                        json.dumps(clean_files, ensure_ascii=False),
                        now_ms(),
                    ),
                )
            return int(cur.lastrowid)
        finally:
            conn.close()

    def _owned_shared_book(self, conn, book_id: int, user_id: int):
        return conn.execute(
            "SELECT id, owner_id, files_json, ready FROM shared_books WHERE id = ? AND owner_id = ?",
            (book_id, user_id),
        ).fetchone()

    def put_shared_file(self, user_id: int, book_id: int, rel_path: str, data: bytes):
        if not safe_rel_path(rel_path):
            raise ValueError("Некорректный путь файла")
        conn = self.connect()
        try:
            row = self._owned_shared_book(conn, book_id, user_id)
            if row is None:
                raise PermissionError("Публикация не найдена")
            declared = json.loads(row["files_json"] or "[]")
            if rel_path not in declared:
                raise ValueError("Файл не заявлен в публикации")
            disk_name = hashlib.sha256(
                f"shared:{book_id}:{rel_path}".encode("utf-8")
            ).hexdigest()
            dest_dir = self._shared_dir(book_id)
            os.makedirs(dest_dir, exist_ok=True)
            dest = os.path.join(dest_dir, disk_name)
            tmp = dest + ".tmp"
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, dest)
            with conn:
                conn.execute(
                    """
                    INSERT INTO shared_files (book_id, path, disk_name, size)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(book_id, path) DO UPDATE SET
                        disk_name = excluded.disk_name,
                        size = excluded.size
                    """,
                    (book_id, rel_path, disk_name, len(data)),
                )
            return len(data)
        finally:
            conn.close()

    def finalize_shared(self, user_id: int, book_id: int) -> None:
        conn = self.connect()
        try:
            row = self._owned_shared_book(conn, book_id, user_id)
            if row is None:
                raise PermissionError("Публикация не найдена")
            declared = json.loads(row["files_json"] or "[]")
            present = {
                r["path"]
                for r in conn.execute(
                    "SELECT path FROM shared_files WHERE book_id = ?", (book_id,)
                ).fetchall()
            }
            missing = [f for f in declared if f not in present]
            if missing:
                raise ValueError(
                    f"Не загружены файлы: {', '.join(missing[:3])}"
                )
            with conn:
                conn.execute(
                    "UPDATE shared_books SET ready = 1 WHERE id = ?", (book_id,)
                )
        finally:
            conn.close()

    def list_shared(self, query: str, viewer_id: int):
        conn = self.connect()
        try:
            q = f"%{query.strip()}%" if query.strip() else ""
            if q:
                rows = conn.execute(
                    """
                    SELECT b.id, b.title, b.author, b.series, b.series_index, b.format,
                           b.downloads, b.created_at, b.owner_id, b.files_json,
                           u.username AS owner
                    FROM shared_books b JOIN users u ON u.id = b.owner_id
                    WHERE b.ready = 1 AND (b.title LIKE ? OR b.author LIKE ? OR b.series LIKE ?)
                    ORDER BY b.created_at DESC
                    LIMIT 200
                    """,
                    (q, q, q),
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT b.id, b.title, b.author, b.series, b.series_index, b.format,
                           b.downloads, b.created_at, b.owner_id, b.files_json,
                           u.username AS owner
                    FROM shared_books b JOIN users u ON u.id = b.owner_id
                    WHERE b.ready = 1
                    ORDER BY b.created_at DESC
                    LIMIT 200
                    """
                ).fetchall()
            result = []
            for r in rows:
                files = json.loads(r["files_json"] or "[]")
                sizes = conn.execute(
                    "SELECT COALESCE(SUM(size), 0) AS s FROM shared_files WHERE book_id = ?",
                    (r["id"],),
                ).fetchone()
                result.append(
                    {
                        "id": int(r["id"]),
                        "title": r["title"],
                        "author": r["author"],
                        "series": r["series"],
                        "series_index": int(r["series_index"]),
                        "format": r["format"],
                        "owner": r["owner"],
                        "mine": int(r["owner_id"]) == viewer_id,
                        "size_bytes": int(sizes["s"]) if sizes else 0,
                        "downloads": int(r["downloads"]),
                        "created_at": int(r["created_at"]),
                        "has_cover": "cover.jpg" in files,
                    }
                )
            return result
        finally:
            conn.close()

    def get_shared(self, book_id: int):
        conn = self.connect()
        try:
            row = conn.execute(
                """
                SELECT b.*, u.username AS owner
                FROM shared_books b JOIN users u ON u.id = b.owner_id
                WHERE b.id = ? AND b.ready = 1
                """,
                (book_id,),
            ).fetchone()
            if row is None:
                return None
            with conn:
                conn.execute(
                    "UPDATE shared_books SET downloads = downloads + 1 WHERE id = ?",
                    (book_id,),
                )
            files_rows = conn.execute(
                "SELECT path, size FROM shared_files WHERE book_id = ? ORDER BY path ASC",
                (book_id,),
            ).fetchall()
            return {
                "id": int(row["id"]),
                "title": row["title"],
                "author": row["author"],
                "series": row["series"],
                "series_index": int(row["series_index"]),
                "format": row["format"],
                "owner": row["owner"],
                "created_at": int(row["created_at"]),
                "downloads": int(row["downloads"]) + 1,
                "data": json.loads(row["data_json"] or "{}"),
                "files": [
                    {"path": r["path"], "size": int(r["size"])}
                    for r in files_rows
                ],
            }
        finally:
            conn.close()

    def get_shared_file(self, book_id: int, rel_path: str):
        if not safe_rel_path(rel_path):
            return None
        conn = self.connect()
        try:
            row = conn.execute(
                """
                SELECT f.disk_name FROM shared_files f
                JOIN shared_books b ON b.id = f.book_id
                WHERE f.book_id = ? AND f.path = ? AND b.ready = 1
                """,
                (book_id, rel_path),
            ).fetchone()
            if row is None:
                return None
            path = os.path.join(self._shared_dir(book_id), row["disk_name"])
            if not os.path.isfile(path):
                return None
            with open(path, "rb") as f:
                return f.read()
        finally:
            conn.close()

    def remove_shared(self, user_id: int, book_id: int) -> bool:
        conn = self.connect()
        try:
            row = conn.execute(
                "SELECT id FROM shared_books WHERE id = ? AND owner_id = ?",
                (book_id, user_id),
            ).fetchone()
            if row is None:
                return False
            with conn:
                conn.execute("DELETE FROM shared_files WHERE book_id = ?", (book_id,))
                conn.execute("DELETE FROM shared_books WHERE id = ?", (book_id,))
            shutil.rmtree(self._shared_dir(book_id), ignore_errors=True)
            return True
        finally:
            conn.close()


class TransReaderServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address, store: Store):
        self.store = store
        super().__init__(server_address, TransReaderHandler)


class TransReaderHandler(BaseHTTPRequestHandler):
    server_version = "TransReaderSync/1.1"

    # ---------- helpers ----------

    def _store(self) -> Store:
        return self.server.store  # type: ignore[attr-defined]

    def _send_bytes(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self._send_bytes(status, body, "application/json; charset=utf-8")

    def _bearer_token(self) -> str:
        auth = self.headers.get("Authorization", "")
        if auth.lower().startswith("bearer "):
            return auth[7:].strip()
        return ""

    def _current_user(self):
        token = self._bearer_token()
        if not token:
            return None
        return self._store().user_for_token(token)

    def _require_auth(self):
        user = self._current_user()
        if user is None:
            self._send_json(401, {"error": "Требуется вход"})
            return None
        return user

    def _read_raw_body(self):
        length_raw = self.headers.get("Content-Length", "0")
        try:
            length = int(length_raw)
        except ValueError:
            self._send_json(400, {"error": "Некорректный Content-Length"})
            return None
        if length < 0 or length > MAX_BODY_BYTES:
            self._send_json(413, {"error": "Слишком большой запрос"})
            return None
        return self.rfile.read(length) if length > 0 else b""

    def _read_json_body(self):
        raw = self._read_raw_body()
        if raw is None:
            return None
        if len(raw) == 0:
            return {}
        try:
            data = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            self._send_json(400, {"error": "Ожидается JSON"})
            return None
        if not isinstance(data, dict):
            self._send_json(400, {"error": "Ожидается JSON-объект"})
            return None
        return data

    def _q(self, query, name, default=""):
        return (query.get(name) or [default])[0]

    def log_message(self, fmt, *args):  # noqa: A003
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    # ---------- GET ----------

    def do_GET(self):  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)

        if path == "/api/health":
            self._send_json(
                200, {"ok": True, "service": "transreader-sync", "time": now_ms()}
            )
            return

        if path == "/api/me":
            user = self._require_auth()
            if user is not None:
                self._send_json(200, {"id": user["id"], "username": user["username"]})
            return

        if path == "/api/sync/changes":
            user = self._require_auth()
            if user is None:
                return
            try:
                since = int(self._q(query, "since", "0"))
            except ValueError:
                self._send_json(400, {"error": "since должен быть числом"})
                return
            if since < 0:
                since = 0
            items, cursor = self._store().changes(user["id"], since)
            self._send_json(200, {"server_time": cursor, "items": items})
            return

        if path == "/api/files/list":
            user = self._require_auth()
            if user is None:
                return
            self._send_json(200, {"files": self._store().list_user_files(user["id"])})
            return

        if path == "/api/files/download":
            user = self._require_auth()
            if user is None:
                return
            key = self._q(query, "key")
            if not key:
                self._send_json(400, {"error": "Не указан key"})
                return
            data = self._store().get_user_file(user["id"], key)
            if data is None:
                self._send_json(404, {"error": "Файл не найден"})
                return
            self._send_bytes(200, data, "application/octet-stream")
            return

        if path == "/api/shared/list":
            user = self._require_auth()
            if user is None:
                return
            items = self._store().list_shared(self._q(query, "q"), user["id"])
            self._send_json(200, {"items": items})
            return

        if path == "/api/shared/get":
            user = self._require_auth()
            if user is None:
                return
            try:
                book_id = int(self._q(query, "id", "0"))
            except ValueError:
                book_id = 0
            item = self._store().get_shared(book_id)
            if item is None:
                self._send_json(404, {"error": "Публикация не найдена"})
                return
            self._send_json(200, {"book": item})
            return

        if path == "/api/shared/file":
            user = self._require_auth()
            if user is None:
                return
            try:
                book_id = int(self._q(query, "book", "0"))
            except ValueError:
                book_id = 0
            rel_path = self._q(query, "path")
            data = self._store().get_shared_file(book_id, rel_path)
            if data is None:
                self._send_json(404, {"error": "Файл не найден"})
                return
            self._send_bytes(200, data, "application/octet-stream")
            return

        self._send_json(404, {"error": "Не найдено"})

    # ---------- POST ----------

    def do_POST(self):  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)

        if path == "/api/files/upload":
            user = self._require_auth()
            if user is None:
                return
            key = self._q(query, "key")
            if not key:
                self._send_json(400, {"error": "Не указан key"})
                return
            data = self._read_raw_body()
            if data is None:
                return
            try:
                ts = self._store().put_user_file(user["id"], key, data)
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(
                200, {"ok": True, "key": key, "size": len(data), "updated_at": ts}
            )
            return

        if path == "/api/shared/file":
            user = self._require_auth()
            if user is None:
                return
            try:
                book_id = int(self._q(query, "book", "0"))
            except ValueError:
                book_id = 0
            rel_path = self._q(query, "path")
            data = self._read_raw_body()
            if data is None:
                return
            try:
                size = self._store().put_shared_file(
                    user["id"], book_id, rel_path, data
                )
            except PermissionError as e:
                self._send_json(403, {"error": str(e)})
                return
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(200, {"ok": True, "path": rel_path, "size": size})
            return

        data = self._read_json_body()
        if data is None:
            return

        if path == "/api/auth/register":
            username = str(data.get("username") or "")
            password = str(data.get("password") or "")
            try:
                token, name = self._store().register(username, password)
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(201, {"token": token, "username": name})
            return

        if path == "/api/auth/login":
            username = str(data.get("username") or "")
            password = str(data.get("password") or "")
            try:
                token, name = self._store().login(username, password)
            except ValueError as e:
                self._send_json(401, {"error": str(e)})
                return
            self._send_json(200, {"token": token, "username": name})
            return

        if path == "/api/auth/logout":
            token = self._bearer_token()
            if token:
                self._store().logout(token)
            self._send_json(200, {"ok": True})
            return

        if path == "/api/sync/push":
            user = self._require_auth()
            if user is None:
                return
            try:
                applied, rejected, cursor = self._store().push(
                    user["id"], data.get("items")
                )
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(
                200,
                {
                    "server_time": cursor,
                    "applied": applied,
                    "rejected": rejected,
                },
            )
            return

        if path == "/api/files/delete":
            user = self._require_auth()
            if user is None:
                return
            key = str(data.get("key") or "")
            if not key:
                self._send_json(400, {"error": "Не указан key"})
                return
            removed = self._store().delete_user_file(user["id"], key)
            self._send_json(200, {"ok": True, "removed": removed})
            return

        if path == "/api/shared/publish":
            user = self._require_auth()
            if user is None:
                return
            try:
                book_id = self._store().publish_shared(user["id"], data)
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(201, {"id": book_id})
            return

        if path == "/api/shared/finalize":
            user = self._require_auth()
            if user is None:
                return
            try:
                book_id = int(data.get("id") or 0)
            except (TypeError, ValueError):
                book_id = 0
            try:
                self._store().finalize_shared(user["id"], book_id)
            except PermissionError as e:
                self._send_json(403, {"error": str(e)})
                return
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(200, {"ok": True, "id": book_id})
            return

        if path == "/api/shared/remove":
            user = self._require_auth()
            if user is None:
                return
            try:
                book_id = int(data.get("id") or 0)
            except (TypeError, ValueError):
                book_id = 0
            removed = self._store().remove_shared(user["id"], book_id)
            if not removed:
                self._send_json(404, {"error": "Публикация не найдена"})
                return
            self._send_json(200, {"ok": True})
            return

        self._send_json(404, {"error": "Не найдено"})


def build_server(
    db_path: str, host: str, port: int, files_dir: str = ""
) -> TransReaderServer:
    if not files_dir:
        files_dir = os.path.join(os.path.dirname(os.path.abspath(db_path)), "files")
    store = Store(db_path, files_dir)
    return TransReaderServer((host, port), store)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="TransReader sync server")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8081)
    parser.add_argument("--db", default="transreader.db")
    parser.add_argument("--files-dir", default="")
    args = parser.parse_args(argv)
    server = build_server(args.db, args.host, args.port, args.files_dir)
    print(
        f"TransReader sync server on http://{args.host}:{args.port} "
        f"db={args.db} files={server.store.files_dir}",
        flush=True,
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
