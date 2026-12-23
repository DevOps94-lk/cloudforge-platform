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

Lock rules: a correct migration can still stop the previous version, which serves all traffic while the
new backend migrates at startup. An added migration that touches a table it did not create itself must:
  - first set SET LOCAL lock_timeout, above 0 and at most 10s (0 turns it off; the previous version's
    queries can wait as long as the timeout). Flyway runs each PostgreSQL migration in one
    transaction, so LOCAL ends with it; a plain SET would stay on the pooled connection the application
    reuses. Without it, a DDL statement waiting behind a long query makes every later query on that
    table wait behind it;
  - add FOREIGN KEY and CHECK constraints NOT VALID (VALIDATE CONSTRAINT in a later migration), instead
    of checking every row under the lock;
  - not add a column whose default is volatile (gen_random_uuid(), random(), clock_timestamp(), nextval,
    SERIAL) or GENERATED ... STORED, which rewrites the whole table; a constant or now() is instant;
  - not run VACUUM FULL, CLUSTER or REINDEX without CONCURRENTLY.
DROP INDEX / ALTER INDEX (not CONCURRENTLY), LOCK TABLE and REFRESH MATERIALIZED VIEW also need the
lock_timeout. Warnings only: CREATE INDEX without CONCURRENTLY on such a table (blocks writes while the
index builds, harmless on small tables), a refresh without CONCURRENTLY, a DO block (its statements are
not checked), and UPDATE/DELETE without WHERE (one long transaction locking every row). A deliberate exception: -- migration-safety: lock <why it is acceptable>

Revision range: EVENT_NAME, BASE_SHA/HEAD_SHA (pull_request) or PUSH_BEFORE/PUSH_AFTER (push), as for
classify_changes.py. With no usable range (first push, manual run) nothing is checked.
"""
import os
import re
import subprocess
import sys

MIGRATIONS = "backend/src/main/resources/db/migration/"
CONTRACT = re.compile(r"^[ \t]*--[ \t]*migration-safety:[ \t]*contract[ \t]+(\S[^\n]*)$", re.IGNORECASE | re.MULTILINE)
LOCK_EXCEPTION = re.compile(r"^[ \t]*--[ \t]*migration-safety:[ \t]*lock[ \t]+(\S[^\n]*)$", re.IGNORECASE | re.MULTILINE)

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


NAME = r'"?([\w$]+)"?(?:\s*\.\s*"?([\w$]+)"?)?'  # [schema.]table, names upper-cased by statements()
CREATED_TABLE = re.compile(r"^CREATE\s+(?:(?:GLOBAL\s+|LOCAL\s+)?(?:TEMP|TEMPORARY|UNLOGGED)\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?" + NAME)
ALTERED_TABLE = re.compile(r"^ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?(?:ONLY\s+)?" + NAME)
INDEXED_TABLE = re.compile(r"^CREATE\s+(?:UNIQUE\s+)?INDEX\s+(CONCURRENTLY\s+)?(?:IF\s+NOT\s+EXISTS\s+)?(?:\S+\s+)?ON\s+(?:ONLY\s+)?" + NAME)
TRIGGER_TABLE = re.compile(r"^CREATE\s+(?:OR\s+REPLACE\s+)?(?:CONSTRAINT\s+)?TRIGGER\b.*?\bON\s+" + NAME)
LOCK_TIMEOUT = re.compile(r"^SET\s+LOCAL\s+LOCK_TIMEOUT\b")
PLAIN_LOCK_TIMEOUT = re.compile(r"^SET\s+(SESSION\s+)?LOCK_TIMEOUT\b")
VALIDATING_CONSTRAINT = re.compile(r"\bADD\s+(?:CONSTRAINT\s+\S+\s+)?(FOREIGN\s+KEY|CHECK)\b")
REWRITING_DEFAULT = re.compile(
    r"\bDEFAULT\s+(GEN_RANDOM_UUID|UUID_GENERATE_V\d|RANDOM|CLOCK_TIMESTAMP|TIMEOFDAY|NEXTVAL)\s*\("
    r"|\b(SMALLSERIAL|SERIAL|BIGSERIAL|SERIAL2|SERIAL4|SERIAL8)\b"
    r"|\bGENERATED\s+ALWAYS\s+AS\s*\(.*\)\s*STORED\b")
# Statements that lock something without naming a table this check can tie to the migration.
INDEX_DDL = re.compile(r"^(DROP|ALTER)\s+INDEX\s+(CONCURRENTLY\s+)?(?:IF\s+EXISTS\s+)?" + NAME)
CREATED_INDEX = re.compile(r"^CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:CONCURRENTLY\s+)?(?:IF\s+NOT\s+EXISTS\s+)?" + NAME + r"\s+ON\b")
OTHER_LOCK = re.compile(r"^(LOCK\s+(TABLE\s+)?\S|REFRESH\s+MATERIALIZED\s+VIEW\s+(?!CONCURRENTLY\b))")
UNBOUNDED_DML = re.compile(r"^(UPDATE\s+\S+(\s+(AS\s+)?\w+)?\s+SET\b|DELETE\s+FROM\s+\S+)(?!.*\bWHERE\b)")
TABLE_REWRITE = re.compile(r"^(VACUUM\s+(\(.*\bFULL\b.*\)|FULL\b)|CLUSTER\b|REINDEX\s+(?!.*\bCONCURRENTLY\b))")


MAX_LOCK_TIMEOUT_MS = 10_000
# The raw statement (before statements() blanks string literals): SET LOCAL lock_timeout = '5s' / TO 5000
LOCK_TIMEOUT_VALUE = re.compile(
    r"\bSET\s+LOCAL\s+lock_timeout\s*(?:=|\bTO\b)\s*(?:'([^']*)'|([^\s;]+))", re.IGNORECASE)
UNIT_MS = {"us": 0.001, "ms": 1, "s": 1000, "min": 60_000, "h": 3_600_000, "d": 86_400_000}


def lock_timeout_errors(sql):
    """Every SET LOCAL lock_timeout must be a real limit: > 0 (0 disables it) and at most 10 s."""
    sql = re.sub(r"/\*.*?\*/", " ", sql, flags=re.DOTALL)
    sql = re.sub(r"--[^\n]*", " ", sql)
    errors = []
    for match in LOCK_TIMEOUT_VALUE.finditer(sql):
        raw = (match.group(1) if match.group(1) is not None else match.group(2)).strip()
        parsed = re.fullmatch(r"(\d+(?:\.\d+)?)\s*(us|ms|s|min|h|d)?", raw, re.IGNORECASE)
        if not parsed:
            errors.append(f"lock_timeout '{raw}' is not a PostgreSQL duration like '5s' or 5000")
            continue
        ms = float(parsed.group(1)) * UNIT_MS[(parsed.group(2) or "ms").lower()]
        if ms <= 0:
            errors.append(f"lock_timeout '{raw}' turns the timeout off: use a few seconds, e.g. '5s'")
        elif ms > MAX_LOCK_TIMEOUT_MS:
            errors.append(f"lock_timeout '{raw}' is longer than 10s: the previous version's queries on the "
                          "table can wait that long")
    return errors


def table_of(match):
    """The table name of a NAME match, without its schema."""
    return match.group(match.lastindex)  # the last group that matched: the table, after any schema


def lock_problems(sql):
    """(errors, warnings): how this migration could block the previous version's queries."""
    errors, warnings = lock_timeout_errors(sql), []
    created, created_indexes, timeout = set(), set(), False
    for statement in statements(sql):
        if LOCK_TIMEOUT.search(statement):
            timeout = True
            continue
        if PLAIN_LOCK_TIMEOUT.search(statement):
            errors.append("sets lock_timeout for the whole session: use SET LOCAL lock_timeout, a plain SET stays "
                          f"on the pooled connection the application reuses: {statement[:120]}")
            continue
        if match := CREATED_TABLE.search(statement):
            created.add(table_of(match))
            continue
        if re.match(r"^DO\b", statement):
            warnings.append("runs a DO block: the statements inside it are not checked, review its locks by hand")
            continue
        if UNBOUNDED_DML.search(statement):
            warnings.append("changes every row of a table in one transaction, locking them all until it ends: "
                            f"update in batches if the table is large: {statement[:120]}")
            continue
        if match := CREATED_INDEX.search(statement):
            created_indexes.add(table_of(match))  # no continue: its table is checked below
        index_ddl = INDEX_DDL.search(statement)
        if (index_ddl and not index_ddl.group(2) and table_of(index_ddl) not in created_indexes) \
                or OTHER_LOCK.search(statement):
            if not timeout:
                errors.append("takes a lock the previous version's queries wait for, without SET LOCAL "
                              f"lock_timeout before it: {statement[:120]}")
            if statement.startswith("REFRESH"):
                warnings.append(f"refreshes without CONCURRENTLY, blocking reads of the view: {statement[:120]}")
            continue
        if TABLE_REWRITE.search(statement):
            errors.append(f"rewrites or locks a whole table while the previous version serves it: {statement[:120]}")
            continue
        table, index = None, None
        for pattern in (ALTERED_TABLE, INDEXED_TABLE, TRIGGER_TABLE):
            if match := pattern.search(statement):
                table, index = table_of(match), match if pattern is INDEXED_TABLE else None
                break
        if table is None or table in created:
            continue  # not a table lock, or a table this migration created (nothing uses it yet)
        if index is not None and index.group(1):
            continue  # CREATE INDEX CONCURRENTLY: no write lock
        if not timeout:
            errors.append("locks an existing table without SET LOCAL lock_timeout before it: a long query in front "
                          f"would make every later query on the table wait: {statement[:120]}")
        if index is not None:
            warnings.append(f"builds an index without CONCURRENTLY, blocking writes until it is done: {statement[:120]}")
        if statement.startswith("ALTER TABLE"):
            for clause in re.split(r",\s*(?=ADD\b|ALTER\b|DROP\b)", statement):
                if VALIDATING_CONSTRAINT.search(clause) and not re.search(r"\bNOT\s+VALID\b", clause):
                    errors.append("adds a constraint that checks every row under the lock: add it NOT VALID, then "
                                  f"VALIDATE CONSTRAINT in a later migration: {clause[:120]}")
                if ADD_COLUMN.search(clause) and REWRITING_DEFAULT.search(clause):
                    errors.append("adds a column whose value is computed for every row, rewriting the table under "
                                  f"an exclusive lock: add it without a default (or with a constant), then backfill: {clause[:120]}")
    return errors, warnings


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
        lock_errors, lock_warnings = lock_problems(sql)
        exception = LOCK_EXCEPTION.search(sql)
        for warning in lock_warnings:
            print(f"::warning file={path},title=Migration lock::{warning}")
        for problem in lock_errors:
            if exception:
                print(f"::warning file={path},title=Migration lock::{problem} (declared: {exception.group(1).strip()})")
            else:
                print(f"::error file={path},title=Migration blocks the running version::{problem}. The previous "
                      "backend serves all traffic while this migration runs. Fix it, or declare it with "
                      "'-- migration-safety: lock <reason>'.")
                errors += 1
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
