"""The shared log of what the user did, and which part of it each conversation has already been told."""

import time
from contextlib import closing

KEEP_SECONDS = 30 * 86_400
KEEP_ROWS = 1_000
FRESH_SECONDS = 7 * 86_400
RECENT_SECONDS = 3 * 86_400
MAX_ENTRIES = 12
REQUEST_CHARS = 600
REPLY_CHARS = 1_200
CONTEXT_CHARS = 8_000

WORKING, DONE, STOPPED = "working", "done", "stopped"

_COLUMNS = "id, conversation, session, surface, at, state, request, reply"
_SCHEMA = """
CREATE TABLE IF NOT EXISTS entry (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ref TEXT NOT NULL UNIQUE,
    conversation TEXT NOT NULL,
    session TEXT NOT NULL,
    surface TEXT NOT NULL,
    at REAL NOT NULL,
    state TEXT NOT NULL,
    request TEXT NOT NULL,
    reply TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS seen (
    session TEXT PRIMARY KEY,
    conversation TEXT NOT NULL,
    upto INTEGER NOT NULL
);
"""


def clip(text, limit):
    """The start and the end of a long text. The end usually holds the conclusion or the open question."""
    text = " ".join(str(text or "").split())
    if len(text) <= limit:
        return text
    tail = limit // 3
    return f"{text[:limit - tail - 7]} [...] {text[-tail:]}"


def _pick(rows, limit):
    """The newest entries that fit, returned oldest first. A task that runs every hour, or a busy hour on the
    Mac, must not crowd out everything else."""
    picked, scheduled, from_mac, size = [], set(), 0, 0
    for entry in rows:
        conversation, surface = entry[1], entry[3]
        if surface == "cron" and conversation in scheduled:
            continue
        if surface == "mac" and from_mac == limit // 2:
            continue
        size += len(entry[6]) + len(entry[7]) + 120
        if len(picked) == limit or size > CONTEXT_CHARS:
            break
        scheduled.add(conversation)
        from_mac += surface == "mac"
        picked.append(entry)
    return sorted(picked, key=lambda entry: entry[4])


class Store:
    def __init__(self, connect):
        self._connect = connect

    def _open(self):
        db = self._connect()
        db.executescript(_SCHEMA)
        return closing(db)

    def put(self, ref, conversation, session, surface, state, request, reply="", at=None):
        """Adds an entry, or moves the one with this ``ref`` to the end, so an answer is news to a
        conversation that was only told about the question."""
        with self._open() as db, db:
            old = db.execute("SELECT at FROM entry WHERE ref = ?", (ref,)).fetchone()
            db.execute("DELETE FROM entry WHERE ref = ?", (ref,))
            db.execute(
                "INSERT INTO entry (ref, conversation, session, surface, at, state, request, reply)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                (ref, conversation, session, surface, at or (old and old[0]) or time.time(), state,
                 clip(request, REQUEST_CHARS), clip(reply, REPLY_CHARS)))
            db.execute("DELETE FROM entry WHERE at < ? OR id <= (SELECT MAX(id) FROM entry) - ?",
                       (time.time() - KEEP_SECONDS, KEEP_ROWS))

    def stop(self, ref):
        """Marks a turn that ended without an answer."""
        with self._open() as db:
            row = db.execute("SELECT conversation, session, surface, request FROM entry"
                             " WHERE ref = ? AND state = ?", (ref, WORKING)).fetchone()
        if row:
            self.put(ref, *row[:3], STOPPED, row[3])

    def conversation_of(self, session):
        with self._open() as db:
            row = db.execute("SELECT conversation FROM seen WHERE session = ?", (session,)).fetchone()
        return row[0] if row else session

    def continue_as(self, old_session, new_session):
        """Compaction moved a conversation to a new session id."""
        with self._open() as db, db:
            row = db.execute("SELECT conversation, upto FROM seen WHERE session = ?", (old_session,)).fetchone()
            if row:
                db.execute("INSERT OR REPLACE INTO seen VALUES (?, ?, ?)", (new_session, *row))

    def forget(self, sessions):
        with self._open() as db, db:
            for session in sessions:
                db.execute("DELETE FROM entry WHERE session = ?", (session,))
                db.execute("DELETE FROM seen WHERE session = ?", (session,))

    def news_for(self, session):
        """What happened elsewhere since this conversation was last told, oldest first, and how many older
        entries were left out. The caller tells the conversation, so everything returned counts as seen."""
        conversation = self.conversation_of(session)
        with self._open() as db, db:
            row = db.execute("SELECT upto FROM seen WHERE session = ?", (session,)).fetchone()
            rows = db.execute(f"SELECT {_COLUMNS} FROM entry WHERE id > ? AND conversation != ? AND at > ?"
                              " ORDER BY id DESC",
                              (row[0] if row else 0, conversation, time.time() - FRESH_SECONDS)).fetchall()
            newest = db.execute("SELECT COALESCE(MAX(id), 0) FROM entry").fetchone()[0]
            db.execute("INSERT OR REPLACE INTO seen VALUES (?, ?, ?)", (session, conversation, newest))
        picked = _pick(rows, MAX_ENTRIES)
        return picked, len(rows) - len(picked)

    def recent(self, leave_out, limit=5):
        """The latest entries of every conversation but ``leave_out``, short enough for Benson's own prompt."""
        with self._open() as db:
            rows = db.execute(f"SELECT {_COLUMNS} FROM entry WHERE conversation != ? AND at > ? ORDER BY id DESC",
                              (leave_out, time.time() - RECENT_SECONDS)).fetchall()
        return [(*entry[:6], clip(entry[6], 300), clip(entry[7], 600)) for entry in _pick(rows, limit)]
