#!/usr/bin/env python3
"""N8 Code workspace browser-history helper.

Runs inside the workspace container on the persistent home volume. Reads one
JSON request on stdin and writes one JSON response on stdout. The SQLite file
lives at /home/dev/.n8code/browser-history/<projectId>.db, outside the project
git tree, and is scoped per signed-in user id by the visits.user_id column.

This is a workspace-local feature store. It is not the control-plane database.
"""

import json
import os
import re
import sqlite3
import sys
import time

DB_DIR = "/home/dev/.n8code/browser-history"
MAX_VISITS_PER_USER = 2000
PROJECT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
TOKEN_RE = re.compile(r"[A-Za-z0-9_]+")


def fail(message, code=2):
    print(json.dumps({"ok": False, "error": message}))
    sys.exit(code)


def db_path(project_id):
    if not isinstance(project_id, str) or not PROJECT_ID_RE.match(project_id):
        fail("invalid_project")
    os.makedirs(DB_DIR, mode=0o700, exist_ok=True)
    return os.path.join(DB_DIR, project_id + ".db")


def connect(path):
    con = sqlite3.connect(path, timeout=10)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA synchronous=NORMAL")
    con.execute("PRAGMA busy_timeout=10000")
    con.execute(
        """
        CREATE TABLE IF NOT EXISTS visits (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id TEXT NOT NULL,
            url TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            favicon TEXT NOT NULL DEFAULT '',
            prefer_workspace INTEGER NOT NULL DEFAULT 0,
            visited_at INTEGER NOT NULL,
            visit_count INTEGER NOT NULL DEFAULT 1,
            UNIQUE(user_id, url)
        )
        """
    )
    con.execute(
        "CREATE INDEX IF NOT EXISTS idx_visits_user_time "
        "ON visits(user_id, visited_at DESC)"
    )
    con.execute(
        "CREATE INDEX IF NOT EXISTS idx_visits_user_count "
        "ON visits(user_id, visit_count DESC, visited_at DESC)"
    )
    try:
        con.execute(
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS visits_fts USING fts5(
                url, title, content='visits', content_rowid='id',
                tokenize='unicode61 remove_diacritics 2'
            )
            """
        )
        con.execute(
            """
            CREATE TRIGGER IF NOT EXISTS visits_ai AFTER INSERT ON visits BEGIN
                INSERT INTO visits_fts(rowid, url, title)
                VALUES (new.id, new.url, new.title);
            END
            """
        )
        con.execute(
            """
            CREATE TRIGGER IF NOT EXISTS visits_ad AFTER DELETE ON visits BEGIN
                INSERT INTO visits_fts(visits_fts, rowid, url, title)
                VALUES ('delete', old.id, old.url, old.title);
            END
            """
        )
        con.execute(
            """
            CREATE TRIGGER IF NOT EXISTS visits_au AFTER UPDATE ON visits BEGIN
                INSERT INTO visits_fts(visits_fts, rowid, url, title)
                VALUES ('delete', old.id, old.url, old.title);
                INSERT INTO visits_fts(rowid, url, title)
                VALUES (new.id, new.url, new.title);
            END
            """
        )
    except sqlite3.Error:
        # FTS5 is optional; the LIKE fallback still provides search.
        pass
    con.commit()
    return con


def has_fts(con):
    row = con.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'visits_fts'"
    ).fetchone()
    return row is not None


def clean_text(value, limit):
    if not isinstance(value, str):
        return ""
    value = value.strip()
    if len(value) > limit:
        value = value[:limit]
    return value


def normalize_url(value):
    if not isinstance(value, str):
        return ""
    value = value.strip()
    if len(value) > 4096:
        return ""
    if not (value.startswith("http://") or value.startswith("https://")):
        return ""
    return value


def row_entry(row):
    return {
        "id": row["id"],
        "url": row["url"],
        "title": row["title"] or "",
        "favicon": row["favicon"] or "",
        "preferWorkspace": bool(row["prefer_workspace"]),
        "visitedAt": int(row["visited_at"]),
        "visitCount": int(row["visit_count"]),
    }


def prune(con, user_id):
    rows = con.execute(
        "SELECT id FROM visits WHERE user_id = ? "
        "ORDER BY visited_at DESC, id DESC LIMIT -1 OFFSET ?",
        (user_id, MAX_VISITS_PER_USER),
    ).fetchall()
    if not rows:
        return
    con.executemany(
        "DELETE FROM visits WHERE id = ?", [(row["id"],) for row in rows]
    )


def command_record(con, payload):
    user_id = clean_text(payload.get("user_id"), 200)
    if not user_id:
        fail("missing_user")
    url = normalize_url(payload.get("url"))
    if not url:
        fail("invalid_url")
    title = clean_text(payload.get("title"), 512)
    favicon = clean_text(payload.get("favicon"), 2048)
    prefer = 1 if payload.get("prefer_workspace") else 0
    now = int(time.time() * 1000)
    existing = con.execute(
        "SELECT id, title, favicon, prefer_workspace FROM visits "
        "WHERE user_id = ? AND url = ?",
        (user_id, url),
    ).fetchone()
    if existing:
        next_title = title or existing["title"] or ""
        next_favicon = favicon or existing["favicon"] or ""
        next_prefer = prefer or int(existing["prefer_workspace"] or 0)
        con.execute(
            "UPDATE visits SET title = ?, favicon = ?, prefer_workspace = ?, "
            "visited_at = ?, visit_count = visit_count + 1 WHERE id = ?",
            (next_title, next_favicon, next_prefer, now, existing["id"]),
        )
        entry_id = existing["id"]
    else:
        cur = con.execute(
            "INSERT INTO visits (user_id, url, title, favicon, prefer_workspace, "
            "visited_at, visit_count) VALUES (?, ?, ?, ?, ?, ?, 1)",
            (user_id, url, title, favicon, prefer, now),
        )
        entry_id = cur.lastrowid
    prune(con, user_id)
    con.commit()
    row = con.execute("SELECT * FROM visits WHERE id = ?", (entry_id,)).fetchone()
    return {"ok": True, "entry": row_entry(row) if row else None}


def command_meta(con, payload):
    user_id = clean_text(payload.get("user_id"), 200)
    url = normalize_url(payload.get("url"))
    if not user_id or not url:
        return {"ok": True}
    title = clean_text(payload.get("title"), 512)
    favicon = clean_text(payload.get("favicon"), 2048)
    prefer = payload.get("prefer_workspace")
    updates = []
    values = []
    if title:
        updates.append("title = ?")
        values.append(title)
    if favicon:
        updates.append("favicon = ?")
        values.append(favicon)
    if isinstance(prefer, bool):
        updates.append("prefer_workspace = ?")
        values.append(1 if prefer else 0)
    if updates:
        values.extend([user_id, url])
        con.execute(
            "UPDATE visits SET " + ", ".join(updates) + " WHERE user_id = ? AND url = ?",
            values,
        )
        con.commit()
    return {"ok": True}


def escape_like(value):
    return value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def fts_query_tokens(query):
    tokens = [token for token in TOKEN_RE.findall(query.lower()) if token]
    if not tokens:
        return []
    return ['"' + token.replace('"', '""') + '"*' for token in tokens[:8]]


def search_fts(con, user_id, query, limit):
    tokens = fts_query_tokens(query)
    if not tokens:
        return None
    attempts = [" AND ".join(tokens)]
    if len(tokens) > 1:
        attempts.append(" OR ".join(tokens))
    for match in attempts:
        try:
            rows = con.execute(
                """
                SELECT visits.* FROM visits
                JOIN visits_fts ON visits_fts.rowid = visits.id
                WHERE visits.user_id = ? AND visits_fts MATCH ?
                ORDER BY visits.visit_count DESC,
                         bm25(visits_fts) ASC,
                         visits.visited_at DESC
                LIMIT ?
                """,
                (user_id, match, limit),
            ).fetchall()
        except sqlite3.Error:
            return None
        if rows:
            return rows
    return []


def search_like(con, user_id, query, limit):
    tokens = [token for token in TOKEN_RE.findall(query.lower()) if token]
    if not tokens:
        return []
    clauses = []
    params = [user_id]
    for token in tokens[:8]:
        pattern = "%" + escape_like(token) + "%"
        clauses.append(
            "(LOWER(url) LIKE ? ESCAPE '\\' OR LOWER(title) LIKE ? ESCAPE '\\')"
        )
        params.extend([pattern, pattern])
    params.append(limit)
    return con.execute(
        "SELECT * FROM visits WHERE user_id = ? AND "
        + " AND ".join(clauses)
        + " ORDER BY visit_count DESC, visited_at DESC LIMIT ?",
        params,
    ).fetchall()


def command_list(con, payload):
    user_id = clean_text(payload.get("user_id"), 200)
    if not user_id:
        fail("missing_user")
    limit = payload.get("limit", 200)
    try:
        limit = max(1, min(500, int(limit)))
    except (TypeError, ValueError):
        limit = 200
    offset = payload.get("offset", 0)
    try:
        offset = max(0, int(offset))
    except (TypeError, ValueError):
        offset = 0
    query = clean_text(payload.get("query"), 256)
    if query:
        rows = None
        if has_fts(con):
            rows = search_fts(con, user_id, query, limit)
        if rows is None:
            rows = search_like(con, user_id, query, limit)
        ordered = "search"
    else:
        rows = con.execute(
            "SELECT * FROM visits WHERE user_id = ? "
            "ORDER BY visited_at DESC, id DESC LIMIT ? OFFSET ?",
            (user_id, limit, offset),
        ).fetchall()
        ordered = "recent"
    return {
        "ok": True,
        "ordered": ordered,
        "entries": [row_entry(row) for row in rows],
    }


def command_delete(con, payload):
    user_id = clean_text(payload.get("user_id"), 200)
    entry_id = payload.get("id")
    try:
        entry_id = int(entry_id)
    except (TypeError, ValueError):
        fail("invalid_id")
    cur = con.execute(
        "DELETE FROM visits WHERE id = ? AND user_id = ?", (entry_id, user_id)
    )
    con.commit()
    return {"ok": True, "removed": cur.rowcount}


def command_clear(con, payload):
    user_id = clean_text(payload.get("user_id"), 200)
    if not user_id:
        fail("missing_user")
    cur = con.execute("DELETE FROM visits WHERE user_id = ?", (user_id,))
    con.commit()
    return {"ok": True, "removed": cur.rowcount}


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except ValueError:
        fail("invalid_json")
    if not isinstance(payload, dict):
        fail("invalid_request")
    project_id = payload.get("project_id")
    path = db_path(project_id)
    command = payload.get("command")
    con = connect(path)
    try:
        if command == "record":
            result = command_record(con, payload)
        elif command == "meta":
            result = command_meta(con, payload)
        elif command == "list":
            result = command_list(con, payload)
        elif command == "delete":
            result = command_delete(con, payload)
        elif command == "clear":
            result = command_clear(con, payload)
        else:
            fail("unknown_command")
    finally:
        con.close()
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
