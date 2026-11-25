"""Google Antigravity CLI (``agy``): ``~/.gemini/antigravity-cli/conversations/*.db``.

Each conversation is a SQLite database. Its ``gen_metadata`` table holds one
row per model call; ``data`` is a protobuf message (no schema ships with the
CLI, so the fields below were mapped by hand and checked against each other):

    data.1                 the call
      .4                   usage
        .1  model enum     .2  input (uncached)   .3  output (includes .9)
        .4  cache write    .5  cache read          .9  thinking   .10 reply
      .19                  model id, e.g. "gemini-4-neon"
      .20                  repeated {1: key, 2: value}; "request_id" names the
                           call, "last_step_index" the step it answered

The call's time is the creation time (``metadata.1.1``, epoch seconds) of the
step after ``last_step_index`` in the ``steps`` table. The project comes from
``conversation_summaries.db`` (``workspace_uris``).

The databases are never opened in place: each is copied (with its ``-wal``,
when there is one) into a temporary folder and read there. A ``-wal`` file is
also listed as a file of its own, so a write that has not reached the main
file yet still counts as a change.

Dedupe key: ``request_id`` (else conversation id + row index).
"""

from __future__ import annotations

import datetime as _dt
import json
import shutil
import sqlite3
import tempfile
from pathlib import Path
from urllib.parse import unquote, urlparse

from .. import config
from ..db import normalize_model

NAME = "antigravity"
PROVIDER = "google"
WAL = "-wal"
# SQLite's INTEGER is signed 64-bit; a negative int32/int64 comes out of a varint as a huge number.
MAX_COUNT = 2**63 - 1
# Unix seconds datetime can take (year 9999); anything past it is corrupt.
MAX_SECONDS = 253_402_300_799


def roots() -> list[Path]:
    return [config.antigravity_dir()]


def iter_files(root) -> list[Path]:
    """Every conversation database, plus its ``-wal`` when present."""
    folder = Path(root) / "conversations"
    if not folder.is_dir():
        return []
    found: list[Path] = []
    for path in sorted(folder.glob("*.db")):
        found.append(path)
        wal = path.with_name(path.name + WAL)
        if wal.exists():
            found.append(wal)
    return found


# --- protobuf ---------------------------------------------------------------


def _varint(data: bytes, i: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        byte = data[i]
        i += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return value, i
        if shift >= 70:
            raise ValueError("varint too long")


def _fields(data: bytes) -> list[tuple[int, int | bytes]]:
    """Top-level fields of one message: varints as int, length-delimited as bytes."""
    out: list[tuple[int, int | bytes]] = []
    i = 0
    while i < len(data):
        key, i = _varint(data, i)
        number, wire = key >> 3, key & 7
        if wire == 0:
            value, i = _varint(data, i)
            out.append((number, value))
        elif wire == 2:
            size, i = _varint(data, i)
            if i + size > len(data):
                raise ValueError("truncated field")
            out.append((number, data[i : i + size]))
            i += size
        elif wire in (1, 5):
            i += 8 if wire == 1 else 4
            if i > len(data):
                raise ValueError("truncated field")
        else:
            raise ValueError(f"unsupported wire type {wire}")
    return out


def _first(fields, number: int, kind: type):
    for n, value in fields:
        if n == number and isinstance(value, kind):
            return value
    return None


def _text(value) -> str | None:
    if not isinstance(value, bytes):
        return None
    try:
        text = value.decode("utf-8").strip()
    except UnicodeDecodeError:
        return None
    return text or None


def parse_call(data: bytes) -> dict | None:
    """One ``gen_metadata.data`` blob -> usage, model and links (None if no usage)."""
    try:
        call = _first(_fields(data), 1, bytes)
        if call is None:
            return None
        fields = _fields(call)
        usage_blob = _first(fields, 4, bytes)
        if usage_blob is None:
            return None
        usage = {n: v for n, v in _fields(usage_blob) if isinstance(v, int) and v <= MAX_COUNT}
        labels: dict[str, str] = {}
        for n, value in fields:
            if n == 20 and isinstance(value, bytes):
                pair = _fields(value)
                key, val = _text(_first(pair, 1, bytes)), _text(_first(pair, 2, bytes))
                if key and val is not None:
                    labels[key] = val
    except (ValueError, IndexError):
        return None
    try:
        last_step = int(labels.get("last_step_index", ""))
    except ValueError:
        last_step = None
    return {
        "input": usage.get(2, 0),
        "output": usage.get(3, 0),
        "cache_write": usage.get(4, 0),
        "cache_read": usage.get(5, 0),
        "reasoning": usage.get(9, 0),
        "model_raw": _text(_first(fields, 19, bytes)) or labels.get("model_enum"),
        "request_id": labels.get("request_id"),
        "last_step": last_step,
    }


def step_created(metadata: bytes | None) -> int | None:
    """``steps.metadata.1.1``: when the step was created, in epoch seconds."""
    if not metadata:
        return None
    try:
        created = _first(_fields(metadata), 1, bytes)
        seconds = _first(_fields(created), 1, int) if created is not None else None
    except (ValueError, IndexError):
        return None
    return seconds if seconds and 0 < seconds <= MAX_SECONDS else None


# --- files -------------------------------------------------------------------


def _iso(seconds: int) -> str:
    moment = _dt.datetime.fromtimestamp(seconds, tz=_dt.UTC)
    return moment.strftime("%Y-%m-%dT%H:%M:%S.000Z")


def _copy_and_open(database: Path, folder: Path) -> sqlite3.Connection:
    # copyfile, not copy2: the copy must be writable, or SQLite can't replay its -wal.
    copy = folder / database.name
    shutil.copyfile(database, copy)
    wal = database.with_name(database.name + WAL)
    try:
        shutil.copyfile(wal, copy.with_name(copy.name + WAL))
    except FileNotFoundError:
        pass  # no -wal, or the CLI just checkpointed it away
    return sqlite3.connect(copy)


def _projects(root: Path) -> dict[str, str]:
    """conversation id -> workspace folder, from ``conversation_summaries.db``."""
    summaries = root / "conversation_summaries.db"
    if not summaries.exists():
        return {}
    found: dict[str, str] = {}
    with tempfile.TemporaryDirectory(prefix="tokenboard-agy-") as tmp:
        try:
            conn = _copy_and_open(summaries, Path(tmp))
            try:
                rows = conn.execute(
                    "SELECT conversation_id, workspace_uris FROM conversation_summaries"
                ).fetchall()
            finally:
                conn.close()
        except (OSError, sqlite3.Error):
            return {}
    for conversation, uris in rows:
        try:
            parsed = json.loads(uris)
        except (TypeError, ValueError):
            continue
        if not isinstance(parsed, list):
            continue
        local = next((u for u in parsed if isinstance(u, str) and u.startswith("file://")), None)
        path = unquote(urlparse(local).path) if local else ""
        if path:
            found[conversation] = path
    return found


def parse_file(path, device: str):
    """Yield usage rows for one conversation (``path`` may be its ``-wal``)."""
    path = Path(path)
    if path.name.endswith(WAL):
        path = path.with_name(path.name[: -len(WAL)])
    if not path.exists():
        return
    conversation = path.stem
    root = path.parent.parent
    project = _projects(root).get(conversation)

    with tempfile.TemporaryDirectory(prefix="tokenboard-agy-") as tmp:
        conn = _copy_and_open(path, Path(tmp))
        try:
            calls = conn.execute("SELECT idx, data FROM gen_metadata ORDER BY idx").fetchall()
            steps = {
                idx: step_created(metadata)
                for idx, metadata in conn.execute("SELECT idx, metadata FROM steps")
            }
        finally:
            conn.close()

    fallback = max((s for s in steps.values() if s), default=None)
    if fallback is None:
        fallback = int(path.stat().st_mtime)
    for idx, data in calls:
        call = parse_call(data or b"")
        if call is None:
            continue
        seconds = None
        if call["last_step"] is not None:
            seconds = steps.get(call["last_step"] + 1) or steps.get(call["last_step"])
        model_raw = call["model_raw"]
        yield {
            "id": f"{NAME}:{call['request_id'] or f'{conversation}:{idx}'}",
            "source": NAME,
            "ts": _iso(seconds or fallback),
            "provider": PROVIDER,
            "model_raw": model_raw,
            "model": normalize_model(model_raw),
            "project": project,
            "session_id": conversation,
            "device": device,
            "cost_log": None,
            "input": call["input"],
            "output": call["output"],
            "cache_read": call["cache_read"],
            "cache_write": call["cache_write"],
            "reasoning": call["reasoning"],
        }
