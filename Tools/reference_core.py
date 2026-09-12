"""Local planner: validation, SQLite storage and deterministic scheduling.

No third-party packages. Model output is always an editable draft, never an action.
"""
from __future__ import annotations

import contextlib
import datetime as dt
import json
import re
import sqlite3
from pathlib import Path
from typing import Any


class ValidationError(ValueError):
    pass


def text(value: Any, name: str, limit: int, required: bool = False) -> str:
    if not isinstance(value, str):
        raise ValidationError(f"Поле «{name}» должно быть текстом.")
    value = value.strip()
    if (required and not value) or len(value) > limit:
        raise ValidationError(f"Поле «{name}»: от {1 if required else 0} до {limit} символов.")
    return value


def integer(value: Any, name: str, low: int, high: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise ValidationError(f"Поле «{name}»: целое число от {low} до {high}.")
    return value


def iso_day(value: Any, optional: bool = False) -> str:
    if optional and (value is None or value == ""):
        return ""
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        raise ValidationError("Дата должна иметь формат ГГГГ-ММ-ДД.")
    try:
        dt.date.fromisoformat(value)
    except ValueError as exc:
        raise ValidationError("Такой даты нет в календаре.") from exc
    return value


def clean_task(data: Any) -> dict:
    if not isinstance(data, dict):
        raise ValidationError("Задача должна быть объектом.")
    return {
        "title": text(data.get("title", ""), "Задача", 180, True),
        "project": text(data.get("project", "Личное"), "Проект", 60) or "Личное",
        "result": text(data.get("result", ""), "Результат", 1600),
        "minutes": integer(data.get("minutes", 30), "Длительность", 5, 480),
        "priority": integer(data.get("priority", 2), "Приоритет", 1, 3),
        "due_date": iso_day(data.get("due_date", ""), optional=True),
    }


def clock(value: Any) -> int:
    if not isinstance(value, str) or not re.fullmatch(r"\d{2}:\d{2}", value):
        raise ValidationError("Время должно иметь формат ЧЧ:ММ.")
    h, m = map(int, value.split(":"))
    if h > 23 or m > 59:
        raise ValidationError("Укажи время от 00:00 до 23:59.")
    return h * 60 + m


def hhmm(value: int) -> str:
    return f"{value // 60:02d}:{value % 60:02d}"


def parse_busy(raw: str, start: int, end: int) -> list[tuple[int, int]]:
    raw = text(raw, "Занятые интервалы", 2000)
    ranges = []
    for line in raw.splitlines():
        if not line.strip():
            continue
        pieces = re.split(r"\s*[-–—]\s*", line.strip())
        if len(pieces) != 2:
            raise ValidationError("Занятые интервалы: один на строку, например 14:00-15:30.")
        a, b = map(clock, pieces)
        if a >= b:
            raise ValidationError("Конец занятого интервала должен быть позже начала.")
        a, b = max(a, start), min(b, end)
        if a < b:
            ranges.append((a, b))
    merged: list[tuple[int, int]] = []
    for a, b in sorted(ranges):
        if merged and a <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged


def make_plan(tasks: list[dict], data: dict) -> dict:
    """Greedy day plan. Never overlaps blocked time or exceeds the chosen window.

    Estimates are remaining work. Each day is an independent proposal, not an
    automatic multi-day allocation or a record of time actually worked.
    """
    day = iso_day(data.get("day"))
    start, end = clock(data.get("start")), clock(data.get("end"))
    if end <= start:
        raise ValidationError("Конец рабочего окна должен быть позже начала, в тот же день.")
    focus = integer(data.get("focus", 50), "Рабочий блок", 15, 120)
    pause = integer(data.get("pause", 10), "Перерыв", 0, 60)
    project = text(data.get("project", ""), "Проект", 60)
    busy_text = text(data.get("busy", ""), "Занятые интервалы", 2000)
    busy = parse_busy(busy_text, start, end)
    candidates = [t for t in tasks if t["status"] == "todo" and (not project or t["project"] == project)]
    candidates.sort(key=lambda t: (0 if t["due_date"] and t["due_date"] <= day else 1,
                                   t["priority"], t["due_date"] or "9999-12-31", t["id"]))
    remaining = {t["id"]: t["minutes"] for t in candidates}
    slots = []
    cursor = start
    for a, b in busy:
        if cursor < a:
            slots.append((cursor, a))
        cursor = b
    if cursor < end:
        slots.append((cursor, end))
    blocks = [{"kind": "busy", "start": hhmm(a), "end": hhmm(b),
               "minutes": b-a, "title": "Занято", "task_id": None} for a, b in busy]
    idx = 0
    for a, b in slots:
        cursor = a
        while cursor < b and idx < len(candidates):
            task = candidates[idx]
            length = min(focus, remaining[task["id"]], b-cursor)
            if length <= 0:
                break
            blocks.append({"kind": "work", "start": hhmm(cursor), "end": hhmm(cursor+length),
                           "minutes": length, "task_id": task["id"], "title": task["title"],
                           "project": task["project"]})
            remaining[task["id"]] -= length
            cursor += length
            if remaining[task["id"]] == 0:
                idx += 1
            # A break is a real reserved interval, not extra time outside the window.
            if pause and idx < len(candidates) and cursor < b:
                stop = min(cursor+pause, b)
                blocks.append({"kind": "break", "start": hhmm(cursor), "end": hhmm(stop),
                               "minutes": stop-cursor, "title": "Перерыв", "task_id": None})
                cursor = stop
    blocks.sort(key=lambda b: (b["start"], b["end"]))
    leftovers = [{"task_id": t["id"], "title": t["title"], "minutes": remaining[t["id"]]}
                 for t in candidates if remaining[t["id"]] > 0]
    return {"day": day, "start": data["start"], "end": data["end"], "focus": focus,
            "pause": pause, "project": project, "busy": busy_text, "blocks": blocks,
            "remaining": leftovers, "work_minutes": sum(b["minutes"] for b in blocks if b["kind"] == "work"),
            "remaining_minutes": sum(t["minutes"] for t in leftovers), "saved_at": now()}


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


class Store:
    def __init__(self, path: Path):
        self.path = path
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with self.connection() as db:
            version = int(db.execute("PRAGMA user_version").fetchone()[0])
            if version not in (0, 1):
                raise ValueError(
                    f"Database schema version {version} is newer than the Python reference supports; "
                    "the database was not modified."
                )
            db.executescript("""
                CREATE TABLE IF NOT EXISTS tasks (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  title TEXT NOT NULL, project TEXT NOT NULL, result TEXT NOT NULL,
                  minutes INTEGER NOT NULL CHECK(minutes BETWEEN 5 AND 480),
                  priority INTEGER NOT NULL CHECK(priority BETWEEN 1 AND 3),
                  due_date TEXT NOT NULL DEFAULT '',
                  status TEXT NOT NULL DEFAULT 'todo' CHECK(status IN ('todo','done','archived')),
                  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT
                );
                CREATE TABLE IF NOT EXISTS messages (
                  id INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT NOT NULL,
                  content TEXT NOT NULL, created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS drafts (
                  id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL,
                  task_json TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', task_id INTEGER,
                  FOREIGN KEY(message_id) REFERENCES messages(id)
                );
                CREATE TABLE IF NOT EXISTS plans (
                  day TEXT PRIMARY KEY, plan_json TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS events (
                  id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER,
                  kind TEXT NOT NULL, details TEXT NOT NULL, created_at TEXT NOT NULL
                );
            """)
            if version == 0:
                db.execute("PRAGMA user_version=1")
        try:
            path.chmod(0o600)
        except OSError:
            pass

    @contextlib.contextmanager
    def connection(self):
        db = sqlite3.connect(self.path, timeout=10)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        try:
            with db:
                yield db
        finally:
            db.close()

    def tasks(self, include_archived: bool = False) -> list[dict]:
        with self.connection() as db:
            rows = db.execute("SELECT * FROM tasks " + ("" if include_archived else "WHERE status != 'archived' ") +
                              "ORDER BY CASE status WHEN 'todo' THEN 0 ELSE 1 END, priority, id DESC").fetchall()
        return [dict(r) for r in rows]

    def messages(self, limit: int = 80) -> list[dict]:
        with self.connection() as db:
            rows = db.execute("SELECT * FROM messages ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
            result = []
            for row in reversed(rows):
                item = dict(row)
                item["drafts"] = []
                for d in db.execute("SELECT * FROM drafts WHERE message_id=? ORDER BY id", (item["id"],)):
                    item["drafts"].append({"id": d["id"], "status": d["status"], "task_id": d["task_id"],
                                           "task": json.loads(d["task_json"])})
                result.append(item)
        return result

    def add_message(self, role: str, content: str, drafts: list[dict] | None = None) -> int:
        with self.connection() as db:
            cur = db.execute("INSERT INTO messages(role,content,created_at) VALUES(?,?,?)", (role, content, now()))
            mid = cur.lastrowid
            for draft in drafts or []:
                db.execute("INSERT INTO drafts(message_id,task_json) VALUES(?,?)",
                           (mid, json.dumps(clean_task(draft), ensure_ascii=False)))
            return int(mid)

    @staticmethod
    def _insert_task(db, task: dict) -> int:
        cur = db.execute("""INSERT INTO tasks(title,project,result,minutes,priority,due_date,created_at,updated_at)
                            VALUES(:title,:project,:result,:minutes,:priority,:due_date,:created,:created)""",
                         {**task, "created": now()})
        tid = int(cur.lastrowid)
        db.execute("INSERT INTO events(task_id,kind,details,created_at) VALUES(?,?,?,?)",
                   (tid, "created", json.dumps(task, ensure_ascii=False), now()))
        return tid

    def add_task(self, data: dict, draft_id: int | None = None) -> int:
        task = clean_task(data)
        with self.connection() as db:
            db.execute("BEGIN IMMEDIATE")
            if draft_id is not None:
                draft_id = integer(draft_id, "Черновик", 1, 2**31-1)
                draft = db.execute("SELECT * FROM drafts WHERE id=?", (draft_id,)).fetchone()
                if not draft:
                    raise ValidationError("Черновик не найден.")
                if draft["status"] == "saved":
                    return int(draft["task_id"])
                if draft["status"] != "pending":
                    raise ValidationError("Этот черновик уже отклонён.")
            tid = self._insert_task(db, task)
            if draft_id is not None:
                db.execute("UPDATE drafts SET status='saved', task_id=?, task_json=? WHERE id=?",
                           (tid, json.dumps(task, ensure_ascii=False), draft_id))
            return tid

    def discard_draft(self, draft_id: int) -> None:
        draft_id = integer(draft_id, "Черновик", 1, 2**31-1)
        with self.connection() as db:
            db.execute("UPDATE drafts SET status='discarded' WHERE id=? AND status='pending'", (draft_id,))

    @staticmethod
    def _invalidate_plans(db, task_id: int) -> None:
        # Timing/title changes cannot silently leave an obsolete saved schedule.
        for row in db.execute("SELECT day,plan_json FROM plans").fetchall():
            plan = json.loads(row["plan_json"])
            referenced = any(b.get("task_id") == task_id for b in plan["blocks"])
            referenced |= any(t["task_id"] == task_id for t in plan["remaining"])
            if referenced:
                db.execute("DELETE FROM plans WHERE day=?", (row["day"],))

    def update_task(self, task_id: int, data: dict) -> None:
        task_id = integer(task_id, "Задача", 1, 2**31-1)
        task = clean_task(data)
        with self.connection() as db:
            before = db.execute("SELECT * FROM tasks WHERE id=? AND status!='archived'", (task_id,)).fetchone()
            if not before:
                raise ValidationError("Задача не найдена.")
            db.execute("""UPDATE tasks SET title=:title,project=:project,result=:result,minutes=:minutes,
                          priority=:priority,due_date=:due_date,updated_at=:updated WHERE id=:id""",
                       {**task, "updated": now(), "id": task_id})
            self._invalidate_plans(db, task_id)
            db.execute("INSERT INTO events(task_id,kind,details,created_at) VALUES(?,?,?,?)",
                       (task_id, "edited", json.dumps({"before": dict(before), "after": task}, ensure_ascii=False), now()))

    def status(self, task_id: int, status: str) -> None:
        task_id = integer(task_id, "Задача", 1, 2**31-1)
        if status not in ("todo", "done", "archived"):
            raise ValidationError("Неизвестный статус задачи.")
        with self.connection() as db:
            row = db.execute("SELECT status FROM tasks WHERE id=?", (task_id,)).fetchone()
            if not row:
                raise ValidationError("Задача не найдена.")
            if row["status"] == status:
                return
            db.execute("UPDATE tasks SET status=?,updated_at=?,completed_at=? WHERE id=?",
                       (status, now(), now() if status == "done" else None, task_id))
            if status == "archived":
                self._invalidate_plans(db, task_id)
            db.execute("INSERT INTO events(task_id,kind,details,created_at) VALUES(?,?,?,?)",
                       (task_id, "status", json.dumps({"from": row["status"], "to": status}), now()))

    def save_plan(self, data: dict) -> dict:
        with self.connection() as db:
            db.execute("BEGIN IMMEDIATE")
            tasks = [dict(t) for t in db.execute("SELECT * FROM tasks WHERE status='todo'")]
            plan = make_plan(tasks, data)
            db.execute("INSERT INTO plans(day,plan_json) VALUES(?,?) ON CONFLICT(day) DO UPDATE SET plan_json=excluded.plan_json",
                       (plan["day"], json.dumps(plan, ensure_ascii=False)))
        return plan

    def plan(self, day: str) -> dict | None:
        iso_day(day)
        with self.connection() as db:
            row = db.execute("SELECT plan_json FROM plans WHERE day=?", (day,)).fetchone()
        return json.loads(row["plan_json"]) if row else None

    def delete_plan(self, day: str) -> None:
        iso_day(day)
        with self.connection() as db:
            db.execute("DELETE FROM plans WHERE day=?", (day,))

    def export(self) -> dict:
        # A consistent snapshot. It is an export, not a restore/import API.
        with self.connection() as db:
            db.execute("BEGIN")
            result = {name: [dict(r) for r in db.execute(f"SELECT * FROM {name}")]
                      for name in ("tasks", "messages", "drafts", "plans", "events")}
        return {"schema_version": 1, "exported_at": now(), **result}
