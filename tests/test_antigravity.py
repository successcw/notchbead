"""antigravity source: protobuf mapping, timestamps, projects, dedupe, -wal files."""

from __future__ import annotations

import json
import sqlite3
import unittest

from tests.support import TempEnvTestCase
from tokenboard import ingest as ingest_mod
from tokenboard.sources import antigravity

T0 = 1_790_000_000  # 2026-09-21T14:13:20Z


def varint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        out.append(byte | (0x80 if value else 0))
        if not value:
            return bytes(out)


def num(field: int, value: int) -> bytes:
    return varint(field << 3) + varint(value)


def blob(field: int, payload: bytes | str) -> bytes:
    if isinstance(payload, str):
        payload = payload.encode()
    return varint(field << 3 | 2) + varint(len(payload)) + payload


def label(key: str, value: str) -> bytes:
    return blob(20, blob(1, key) + blob(2, value))


def call(*, input=0, output=0, cache_read=0, cache_write=0, thinking=0, model="gemini-test",
         request="req-1", last_step=0) -> bytes:
    usage = num(1, 42) + num(2, input) + num(3, output) + num(6, 24)
    if cache_write:
        usage += num(4, cache_write)
    if cache_read:
        usage += num(5, cache_read)
    usage += num(9, thinking) + num(10, output - thinking)
    inner = num(3, 42) + blob(4, usage) + blob(19, model)
    inner += label("model_enum", "MODEL_PLACEHOLDER_X") + label("last_step_index", str(last_step))
    if request is not None:
        inner += label("request_id", request)
    # A sibling field that is not the call, to make sure only field 1 is read.
    return blob(1, inner) + blob(2, "x") + blob(4, "conversation-id")


def step(created: int) -> bytes:
    return blob(1, num(1, created) + num(2, 5))


class AntigravityTests(TempEnvTestCase):
    def make_conversation(self, conversation: str, calls: list[bytes], steps: dict[int, int],
                          workspace: str | None = "/Users/me/Dev/api-server") -> None:
        folder = self.antigravity_root / "conversations"
        folder.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(folder / f"{conversation}.db")
        conn.execute("CREATE TABLE steps (idx integer primary key, step_type integer, metadata blob)")
        conn.execute("CREATE TABLE gen_metadata (idx integer primary key, data blob, size integer)")
        for idx, created in steps.items():
            conn.execute("INSERT INTO steps VALUES (?, 15, ?)", (idx, step(created)))
        for idx, data in enumerate(calls):
            conn.execute("INSERT INTO gen_metadata VALUES (?, ?, 0)", (idx, data))
        conn.commit()
        conn.close()
        summaries = sqlite3.connect(self.antigravity_root / "conversation_summaries.db")
        summaries.execute(
            "CREATE TABLE IF NOT EXISTS conversation_summaries (conversation_id text primary key, workspace_uris text)"
        )
        uris = json.dumps([f"file://{workspace}"] if workspace else [])
        summaries.execute("INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?)", (conversation, uris))
        summaries.commit()
        summaries.close()

    def test_maps_usage_fields(self):
        self.make_conversation("conv-a", [
            call(input=1000, output=300, thinking=200, request="r-0", last_step=0),
            call(input=400, output=250, cache_read=1200, cache_write=7, thinking=100, request="r-1", last_step=3),
        ], {0: T0, 1: T0 + 5, 4: T0 + 60})
        ingest_mod.ingest()
        rows = {row["id"]: row for row in self.rows()}
        self.assertEqual(set(rows), {"antigravity:r-0", "antigravity:r-1"})
        first, second = rows["antigravity:r-0"], rows["antigravity:r-1"]
        self.assertEqual((first["input"], first["output"], first["cache_read"], first["reasoning"]), (1000, 300, 0, 200))
        self.assertEqual((second["input"], second["output"], second["cache_read"], second["cache_write"], second["reasoning"]),
                         (400, 250, 1200, 7, 100))
        # Time of the step after last_step_index.
        self.assertEqual(first["ts"], "2026-09-21T14:13:25.000Z")
        self.assertEqual(second["ts"], "2026-09-21T14:14:20.000Z")
        self.assertEqual(first["model"], "gemini-test")
        self.assertEqual(first["provider"], "google")
        self.assertEqual(first["source"], "antigravity")
        self.assertEqual(first["session_id"], "conv-a")
        self.assertEqual(first["project"], "/Users/me/Dev/api-server")

    def test_reparsing_a_changed_file_adds_only_new_calls(self):
        self.make_conversation("conv-b", [call(input=10, output=2, request=None, last_step=0),
                                          call(input=5, output=1, request="r-b")], {1: T0})
        ingest_mod.ingest()
        # A new call lands: the file changes, so all of it is parsed again.
        conn = sqlite3.connect(self.antigravity_root / "conversations" / "conv-b.db")
        conn.execute("INSERT INTO gen_metadata VALUES (2, ?, 0)", (call(input=7, output=3, request="r-c"),))
        conn.commit()
        conn.close()
        ingest_mod.ingest()
        self.assertEqual(sorted(row["id"] for row in self.rows()),
                         ["antigravity:conv-b:0", "antigravity:r-b", "antigravity:r-c"])

    def test_step_missing_uses_latest_step_time(self):
        self.make_conversation("conv-c", [call(input=10, output=2, last_step=7)], {0: T0, 2: T0 + 100})
        ingest_mod.ingest()
        self.assertEqual(self.rows()[0]["ts"], "2026-09-21T14:15:00.000Z")

    def test_broken_blob_is_skipped(self):
        self.make_conversation("conv-d", [b"\xff\xff\xff", call(input=5, output=1, request="ok")], {1: T0})
        ingest_mod.ingest()
        self.assertEqual([row["id"] for row in self.rows()], ["antigravity:ok"])

    def test_calls_still_in_the_wal_are_read(self):
        self.make_conversation("conv-e", [call(input=5, output=1, request="main")], {1: T0})
        folder = self.antigravity_root / "conversations"
        # The CLI still has the database open: the newest call sits only in the -wal.
        writer = sqlite3.connect(folder / "conv-e.db")
        writer.execute("PRAGMA journal_mode=WAL")
        writer.execute("PRAGMA wal_autocheckpoint=0")
        writer.execute("INSERT INTO gen_metadata VALUES (1, ?, 0)", (call(input=6, output=2, request="in-wal"),))
        writer.commit()
        try:
            files = antigravity.iter_files(self.antigravity_root)
            self.assertIn("conv-e.db-wal", [p.name for p in files])
            rows = list(antigravity.parse_file(folder / "conv-e.db-wal", "testhost"))
            self.assertEqual(sorted(row["id"] for row in rows), ["antigravity:in-wal", "antigravity:main"])
        finally:
            writer.close()

    def test_corrupt_numbers_do_not_sink_the_conversation(self):
        # A huge step time and a negative counter (a 10-byte varint) in one call.
        self.make_conversation("conv-f", [call(input=2**64 - 5, output=4, request="odd"),
                                          call(input=3, output=1, request="fine", last_step=5)],
                               {0: 10**15, 1: T0})
        ingest_mod.ingest()
        rows = {row["id"]: row for row in self.rows()}
        self.assertEqual(set(rows), {"antigravity:odd", "antigravity:fine"})
        self.assertEqual(rows["antigravity:odd"]["input"], 0)
        self.assertEqual(rows["antigravity:fine"]["ts"], "2026-09-21T14:13:20.000Z")

    def test_project_is_the_first_local_folder(self):
        self.make_conversation("conv-g", [call(input=1, output=1, request="g")], {1: T0}, workspace=None)
        summaries = sqlite3.connect(self.antigravity_root / "conversation_summaries.db")
        summaries.execute("INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?)",
                          ("conv-g", json.dumps(["ssh://host/x", "file:///Users/me/Dev/web"])))
        summaries.execute("INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?)", ("other", '{"path": "/x"}'))
        summaries.commit()
        summaries.close()
        ingest_mod.ingest()
        self.assertEqual(self.rows()[0]["project"], "/Users/me/Dev/web")

    def test_truncated_fixed_field_is_an_error(self):
        with self.assertRaises(ValueError):
            antigravity._fields(bytes([1 << 3 | 1, 0, 0]))

    def test_no_folder_means_no_files(self):
        self.assertEqual(antigravity.iter_files(self.antigravity_root / "missing"), [])


if __name__ == "__main__":
    unittest.main()
