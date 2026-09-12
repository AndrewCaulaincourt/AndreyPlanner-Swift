#!/usr/bin/env python3
"""Development-only comparison with the original uploaded Python core. Never uses the user's DB."""
from __future__ import annotations
import json
from pathlib import Path
import random
import sqlite3
import subprocess
import tempfile
import reference_core as legacy

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(subprocess.check_output(["swift", "build", "--show-bin-path"], cwd=ROOT, text=True).strip()) / "PlannerTool"
if not BIN.exists():
    raise SystemExit("Run: swift build --product PlannerTool")


def execute(*args):
    return subprocess.check_output([str(BIN), *map(str, args)], text=True, timeout=10)


def normalize(plan):
    result = dict(plan)
    result.pop("saved_at", None)
    for block in result["blocks"]:
        block.setdefault("task_id", None)
        if block["kind"] != "work":
            block.pop("project", None)
    return result


def compare() -> None:
    rng = random.Random(20260912)
    with tempfile.TemporaryDirectory(prefix="planner-compatibility-") as tmp:
        root = Path(tmp)
        spec = root / "input.json"
        for case in range(250):
            tasks = []
            for n in range(rng.randint(0, 24)):
                tasks.append({"id": n + 1, "title": f"Проверить задачу {n + 1}",
                              "project": rng.choice(["MindFlow", "Учёба", "Личное", "Сайт йоги"]),
                              "result": "Критерий готовности", "minutes": rng.randint(5, 480),
                              "priority": rng.randint(1, 3), "due_date": rng.choice(["", "2026-09-11", "2026-09-12", "2026-09-13"]),
                              "status": rng.choice(["todo", "todo", "done", "archived"]),
                              "created_at": "2026-09-12T10:00:00+00:00", "updated_at": "2026-09-12T10:00:00+00:00", "completed_at": None})
            settings = {"day": "2026-09-12", "start": "09:00", "end": "18:00",
                        "focus": rng.randint(15, 120), "pause": rng.randint(0, 60),
                        "busy": rng.choice(["", "10:00-11:00\n12:00—13:00", "08:00-19:00", "09:00-09:05\n09:03-09:10\n17:55-18:30"]),
                        "project": rng.choice(["", "Учёба", "MindFlow"])}
            spec.write_text(json.dumps({"tasks": tasks, "settings": settings}, ensure_ascii=False))
            swift = normalize(json.loads(execute("plan-json", spec)))
            python = normalize(legacy.make_plan(tasks, settings))
            assert swift == python, f"Schedule mismatch at case {case}"
        print("PASS: 250 Python → Swift differential schedule cases")

        database = root / "planner.sqlite3"
        store = legacy.Store(database)
        task = {"title": "Исходная задача", "project": "Сайт йоги", "result": "Стекло без артефактов",
                "minutes": 60, "priority": 1, "due_date": "2026-09-12"}
        original_id = store.add_task(task)
        store.add_message("user", "Привет из старой версии")
        store.add_message("assistant", "Черновик", [task])
        day = {"day": "2026-09-12", "start": "10:00", "end": "12:00", "focus": 50, "pause": 10, "busy": "", "project": ""}
        store.save_plan(day)
        python_export = store.export()
        swift_export = json.loads(execute("export", database))
        for table in ("tasks", "messages", "drafts", "plans", "events"):
            assert python_export[table] == swift_export[table], f"Export mismatch: {table}"
        print("PASS: old SQLite tasks/messages/drafts/plans/events read by Swift without conversion")

        task["title"] = "Новая задача на Swift"; task["minutes"] = 45
        spec.write_text(json.dumps(task, ensure_ascii=False))
        native_id = int(execute("add", database, spec))
        assert native_id != original_id
        native_task = next(t for t in store.tasks() if t["id"] == native_id)
        for key, value in task.items():
            assert native_task[key] == value
        store.status(native_id, "done")
        swift_export = json.loads(execute("export", database))
        assert next(t for t in swift_export["tasks"] if t["id"] == native_id)["status"] == "done"
        assert len(swift_export["messages"]) == 2
        print("PASS: Swift-created task read and completed in Python; status read back in Swift")

        # Once Swift has migrated the shared file to schema v2, the legacy
        # reference must fail closed instead of silently resetting user_version.
        with sqlite3.connect(database) as db:
            assert db.execute("PRAGMA user_version").fetchone()[0] == 2
        try:
            legacy.Store(database)
        except ValueError as error:
            assert "newer" in str(error)
        else:
            raise AssertionError("Python reference unexpectedly reopened native schema v2")
        with sqlite3.connect(database) as db:
            assert db.execute("PRAGMA user_version").fetchone()[0] == 2
        print("PASS: Python reference rejects native schema v2 without downgrading it")

        future_database = root / "future.sqlite3"
        with sqlite3.connect(future_database) as db:
            db.execute("PRAGMA user_version=3")
        try:
            legacy.Store(future_database)
        except ValueError:
            pass
        else:
            raise AssertionError("Python reference unexpectedly opened future schema v3")
        with sqlite3.connect(future_database) as db:
            assert db.execute("PRAGMA user_version").fetchone()[0] == 3
            assert not db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        print("PASS: future schema remains untouched after rejected Python open")
        print("PASS: no user database opened; all data created inside a temporary directory")


if __name__ == "__main__":
    compare()
