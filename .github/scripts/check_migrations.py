"""Refuse Flyway migrations that would break the backend version still running during a deployment.

During a blue/green deployment the new backend applies its migrations at startup while the previous
backend keeps serving traffic (bake time) and stays ready to take it back (rollback). Both versions
use the same database, so every migration must keep the previous version working ("expand"). Removing
what the previous version still uses ("contract") belongs in a later release, after the previous
version can no longer come back.

Checks the migrations a change adds under backend/src/main/resources/db/migration/:
  - an added migration must not drop, rename or retype tables or columns, make a column NOT NULL, or
    add a NOT NULL column without a DEFAULT, and must not TRUNCATE;
  - existing migrations must not be modified or deleted (Flyway refuses changed checksums).

A deliberate contract migration declares itself with a comment line naming the reason, which reviewers
see in the pull request:
    -- migration-safety: contract <why the previous version no longer needs this>

Revision range: EVENT_NAME, BASE_SHA/HEAD_SHA (pull_request) or PUSH_BEFORE/PUSH_AFTER (push), as for
classify_changes.py. With no usable range (first push, manual run) nothing is checked.
"""
import os
import re
import subprocess
import sys

MIGRATIONS = "backend/src/main/resources/db/migration/"
CONTRACT = re.compile(r"^[ \t]*--[ \t]*migration-safety:[ \t]*contract[ \t]+(\S[^\n]*)$", re.IGNORECASE | re.MULTILINE)

# (pattern, why it breaks the previous version). Applied per statement, comments removed.
RULES = [
    (re.compile(r"\bDROP\s+(TABLE|VIEW|MATERIALIZED\s+VIEW|TYPE|SCHEMA|SEQUENCE)\b"),
     "drops an object the previous version may still use"),
    (re.compile(r"\bDROP\s+COLUMN\b"), "drops a column the previous version may still read or write"),
    (re.compile(r"\bRENAME\b"), "renames something the previous version refers to by its old name"),
    (re.compile(r"\bALTER\s+COLUMN\s+\S+\s+(SET\s+DATA\s+)?TYPE\b"),
     "changes a column type the previous version reads and writes"),
    (re.compile(r"\bSET\s+NOT\s+NULL\b"), "makes a column NOT NULL; the previous version may still insert NULL"),
    (re.compile(r"^TRUNCATE\b"), "deletes all rows of a table"),
]
ADD_COLUMN = re.compile(r"\bADD\s+(?!CONSTRAINT\b|PRIMARY\b|UNIQUE\b|FOREIGN\b|CHECK\b|EXCLUDE\b)(COLUMN\s+)?(IF\s+NOT\s+EXISTS\s+)?\w+\b")


def statements(sql):
    """SQL statements with comments, string literals and dollar-quoted bodies removed, upper-cased, whitespace collapsed."""
    sql = re.sub(r"/\*.*?\*/", " ", sql, flags=re.DOTALL)
    sql = re.sub(r"--[^\n]*", " ", sql)
    sql = re.sub(r"\$(\w*)\$.*?\$\1\$", "$$", sql, flags=re.DOTALL)  # function bodies
    sql = re.sub(r"'(?:[^']|'')*'", "''", sql)
    for statement in sql.split(";"):
        statement = " ".join(statement.split()).upper()
        if statement:
            yield statement


def problems(sql):
    """Why this migration would break the previous backend version (empty: safe)."""
    found = []
    for statement in statements(sql):
        for pattern, reason in RULES:
            if pattern.search(statement):
                found.append(f"{reason}: {statement[:120]}")
        if statement.startswith("ALTER TABLE") and ADD_COLUMN.search(statement):
            # One ALTER TABLE may add several columns: judge each ADD clause on its own.
            for clause in re.split(r",\s*(?=ADD\b)", statement):
                if ADD_COLUMN.search(clause) and re.search(r"\bNOT\s+NULL\b", clause) \
                        and not re.search(r"\bDEFAULT\b", clause):
                    found.append("adds a NOT NULL column without a DEFAULT; the previous version's inserts "
                                 f"would fail: {clause[:120]}")
    return found


def changed(revision):
    """(status, path) of every migration file the revision range touches."""
    out = subprocess.check_output(
        ["git", "diff", "--no-renames", "--name-status", "-z", revision, "--", MIGRATIONS])
    fields = out.split(b"\0")
    return [(fields[i].decode(), fields[i + 1].decode()) for i in range(0, len(fields) - 1, 2)]


def read_at(rev, path):
    return subprocess.check_output(["git", "show", f"{rev}:{path}"]).decode("utf-8")


def revision_range(env):
    event = env.get("EVENT_NAME", "")
    if event == "pull_request":
        return f"{env['BASE_SHA']}...{env['HEAD_SHA']}", env["HEAD_SHA"]
    if event == "push":
        before = env.get("PUSH_BEFORE", "")
        if before.strip("0") and subprocess.run(
                ["git", "cat-file", "-e", f"{before}^{{commit}}"], check=False).returncode == 0:
            return f"{before}..{env['PUSH_AFTER']}", env["PUSH_AFTER"]
    return None, None


def check(env):
    """Returns the number of errors after printing GitHub annotations."""
    revision, head = revision_range(env)
    if revision is None:
        print("No revision range to compare: migration safety not checked.")
        return 0
    errors = 0
    files = changed(revision)
    for status, path in files:
        if status != "A":
            print(f"::error file={path},title=Migration changed::{path} is an existing migration ({status}). "
                  "Flyway refuses edited or removed migrations: add a new one instead.")
            errors += 1
            continue
        sql = read_at(head, path)
        found = problems(sql)
        contract = CONTRACT.search(sql)
        for problem in found:
            if contract:
                print(f"::warning file={path},title=Contract migration::{problem} "
                      f"(declared contract: {contract.group(1).strip()})")
            else:
                print(f"::error file={path},title=Unsafe migration::{problem}. The previous backend version "
                      "still runs on this database during the bake and after a rollback. Split it into "
                      "expand now and contract in a later release, or declare it with "
                      "'-- migration-safety: contract <reason>'.")
                errors += 1
    if not files:
        print("No migration changes.")
    elif errors == 0:
        print(f"Checked {len(files)} migration change(s): safe for the previous backend version.")
    return errors


if __name__ == "__main__":
    sys.exit(1 if check(os.environ) else 0)
