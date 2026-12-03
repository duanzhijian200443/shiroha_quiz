"""Compare the two repository aggregates with a Git baseline on synthetic SQLite.

Run from the repository root with Python 3.
    python test/support/study_counts_benchmark.py --base <baseline-commit> --plans

Only the aggregate SQL is timed. The home catalog and selection are outside the
measurement. Timings use a warm in-memory database, with no pass/fail threshold.
"""

import argparse
import re
import sqlite3
import subprocess
from pathlib import Path
from statistics import median
from time import perf_counter_ns


START = 1_000_000
END = START + 86_400
NOW = START + 3_600
REPOSITORIES = Path("lib/data/repositories")
DATABASE = Path("lib/core/database")


def source(path, ref):
    if ref is None:
        return path.read_text(encoding="utf-8")
    return subprocess.check_output(
        ["git", "show", f"{ref}:{path.as_posix()}"], encoding="utf-8"
    )


def aggregates(ref):
    # Expand the same two interpolations as the repository. Take the SELECTs
    # verbatim so plans and timings correspond to the code in each revision.
    review = source(REPOSITORIES / "review_repository.dart", ref)
    review = review.split(" getStudyOverviewCounts(", 1)[1]
    home = source(REPOSITORIES / "training_configuration_repository.dart", ref)
    home = home.split(" readTodayTraining(", 1)[1]
    home = home.split("final row = (await txn.rawQuery('''", 1)[1].split("'''", 1)[0]
    cases = {}
    for wrong_only in (False, True):
        sql, substitutions = re.subn(
            r"\$\{wrongBookOnly \? '''(.*?)''' : ''\}",
            lambda match: match[1] if wrong_only else "",
            review,
            count=1,
            flags=re.DOTALL,
        )
        if substitutions != 1:
            raise ValueError("Could not expand the overview wrong-book filter")
        sql = sql.split("'''", 2)[1]
        for bank in (None, "B1"):
            scope = "all" if bank is None else "bank"
            name = f"overview/{scope}" + ("/wrong" if wrong_only else "")
            cases[name] = (sql, (NOW, START, bank, bank))
    for banks in (("B1",), ("B1", "B2")):
        placeholders = ",".join("?" for _ in banks)
        sql = home.replace("${List.filled(banks.length, '?').join(',')}", placeholders)
        cases[f"home/{len(banks)}-member"] = (sql, (START, END, *banks))
    return cases


def seed(db, questions, history):
    # Fresh installations have no review_logs time/question index. Use the
    # production DDL for these four tables and their fresh-schema indexes.
    helper = source(DATABASE / "database_helper.dart", None)
    attempts = source(DATABASE / "answer_attempt_v23_schema.dart", None)
    for table in ("questions", "review_states", "review_logs"):
        db.execute(re.search(rf"CREATE TABLE {table} \(.*?\);", helper, re.DOTALL)[0])
    db.execute(re.search(r"CREATE INDEX idx_review_states_question_id .*?;", helper)[0])
    attempt_ddl = re.search(
        r"CREATE TABLE answer_attempts \(.*?\);", attempts, re.DOTALL
    )[0]
    db.execute(attempt_ddl.replace("'text'", "'text', 'image'"))  # v26
    for index in re.findall(r"CREATE INDEX idx_answer_attempts_[^;]+;", attempts):
        db.execute(index)
    db.executemany(
        """INSERT INTO questions(id, type, content, standard_answer, created_at, bank_name)
           VALUES (?, 1, 'synthetic', 'A', 1, ?)""",
        ((f"q{i}", f"B{i % 5}") for i in range(questions)),
    )
    db.executemany(
        """INSERT INTO review_states(question_id, state, next_review_time, lapses)
           VALUES (?,?,?,?)""",
        (
            (f"q{i}", i % 4, NOW + (i % 3) - 1, int(i % 11 == 0))
            for i in range(questions)
            if i % 7 != 0
        ),
    )
    db.executemany(
        """INSERT INTO answer_attempts(attempt_id, question_id, session_kind, modality,
                                      answer_payload_json, correctness, answered_at)
           VALUES (?, ?, 'normal', 'choice', '{}', ?, ?)""",
        ((f"a{i}", f"q{i}", int(i % 2 == 0), NOW) for i in range(0, questions, 41)),
    )
    log = """INSERT INTO review_logs(id, question_id, grade, review_time, duration_ms)
             VALUES (?,?,1,?,1)"""
    db.executemany(log, (
        (f"h{i}-{j}", f"q{i}", START - j - 1)
        for i in range(questions) if i % 13 != 0
        for j in range(history)
    ))
    times = (START, START + 1, END - 1, END, END + 1)
    db.executemany(log, (
        (f"r{i}-{j}", f"q{i}", time)
        for i in range(questions)
        for j, time in enumerate(times)
        if i % 17 == j or (i % 17 == 0 and j == 1)
    ))
    db.commit()


def compare(db, name, before, after, plans):
    statements = [before, after]
    results = [db.execute(sql, args).fetchall() for sql, args in statements]
    if len(results[0]) != 1 or results[0] != results[1]:
        raise ValueError(f"Aggregate mismatch for {name}: {results}")
    samples = [[], []]
    for iteration in range(9):  # Two warmups, seven alternating-order samples.
        for side in ((0, 1) if iteration % 2 == 0 else (1, 0)):
            start = perf_counter_ns()
            db.execute(*statements[side]).fetchall()
            elapsed = perf_counter_ns() - start
            if iteration >= 2:
                samples[side].append(elapsed / 1_000_000)
    old, new = map(median, samples)
    print(f"{name:24} {old:9.3f} {new:9.3f}  {results[0][0]}", flush=True)
    if plans:
        for label, (sql, args) in zip(("before", "after"), statements):
            details = [row[3] for row in db.execute("EXPLAIN QUERY PLAN " + sql, args)]
            print(f"  {label}: {' | '.join(details)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True, help="Git revision with the original aggregates")
    parser.add_argument("--plans", action="store_true", help="print plans for the large fixture")
    args = parser.parse_args()
    before, after = aggregates(args.base), aggregates(None)
    print(f"SQLite {sqlite3.sqlite_version}, two warmups, seven samples, median ms")
    for questions, history in ((40, 2), (1800, 45)):
        db = sqlite3.connect(":memory:")
        try:
            seed(db, questions, history)
            logs = db.execute("SELECT COUNT(*) FROM review_logs").fetchone()[0]
            print(f"questions={questions} logs={logs}")
            print("case                        before     after  equal result")
            for name in before:
                compare(db, name, before[name], after[name], args.plans and questions == 1800)
        finally:
            db.close()


if __name__ == "__main__":
    main()
