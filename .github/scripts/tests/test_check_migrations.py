import contextlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_migrations  # noqa: E402

MIGRATIONS = Path("backend/src/main/resources/db/migration")


class RulesTest(unittest.TestCase):
    def test_expand_changes_are_safe(self):
        for sql in [
            "CREATE TABLE team_tag (id UUID PRIMARY KEY, name VARCHAR(80) NOT NULL);",
            "ALTER TABLE app_user ADD COLUMN nickname VARCHAR(80);",
            "ALTER TABLE app_user ADD COLUMN active BOOLEAN NOT NULL DEFAULT TRUE;",
            "ALTER TABLE app_user ADD CONSTRAINT ck_name CHECK (name IS NOT NULL) NOT VALID;",
            "CREATE INDEX ix_user_nick ON app_user (nickname);",
            "-- DROP TABLE app_user; only a comment\nSELECT 1;",
            "INSERT INTO setting (k, v) VALUES ('note', 'please rename later; drop column x');",
            "CREATE FUNCTION f() RETURNS trigger AS $$ BEGIN TRUNCATE other; RETURN NULL; END $$ LANGUAGE plpgsql;",
            "CREATE TRIGGER t BEFORE TRUNCATE ON audit_event FOR EACH STATEMENT EXECUTE FUNCTION f();",
        ]:
            with self.subTest(sql=sql):
                self.assertEqual(check_migrations.problems(sql), [])

    def test_contract_changes_are_found(self):
        for sql in [
            "DROP TABLE legacy;",
            "ALTER TABLE app_user DROP COLUMN nickname;",
            "ALTER TABLE app_user RENAME COLUMN nickname TO display_name;",
            "ALTER TABLE app_user RENAME TO person;",
            "ALTER TABLE app_user ALTER COLUMN age TYPE BIGINT;",
            "ALTER TABLE app_user ALTER COLUMN age SET DATA TYPE BIGINT;",
            "ALTER TABLE app_user ALTER COLUMN nickname SET NOT NULL;",
            "ALTER TABLE app_user ADD COLUMN tenant UUID NOT NULL;",
            "alter table app_user add tenant uuid not null;",
            "ALTER TABLE app_user ADD COLUMN a INT NOT NULL DEFAULT 0, ADD COLUMN b INT NOT NULL;",
            "TRUNCATE notification;",
        ]:
            with self.subTest(sql=sql):
                self.assertNotEqual(check_migrations.problems(sql), [])


class LockRulesTest(unittest.TestCase):
    def errors(self, sql):
        return check_migrations.lock_problems(sql)[0]

    def test_safe_lock_handling_passes(self):
        for sql in [
            "CREATE TABLE b (id INT); CREATE INDEX ix_b ON b (id); ALTER TABLE b ADD COLUMN n INT NOT NULL DEFAULT 0;",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE app_user ADD COLUMN nickname VARCHAR(80);",
            "SET LOCAL lock_timeout TO '5s'; ALTER TABLE app_user ADD COLUMN seen TIMESTAMPTZ NOT NULL DEFAULT now();",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a ADD CONSTRAINT fk_a FOREIGN KEY (b) REFERENCES b (id) NOT VALID;",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a VALIDATE CONSTRAINT fk_a;",
            "CREATE INDEX CONCURRENTLY ix_a ON a (b);",
            "INSERT INTO setting (k, v) VALUES ('alter table x', 'y');",
            'CREATE TABLE "public"."c" (id INT); ALTER TABLE public.c ADD COLUMN d UUID DEFAULT gen_random_uuid();',
        ]:
            with self.subTest(sql=sql):
                self.assertEqual(self.errors(sql), [])

    def test_blocking_changes_are_found(self):
        for sql in [
            "ALTER TABLE app_user ADD COLUMN nickname VARCHAR(80);",
            "ALTER TABLE app_user ADD COLUMN x INT; SET LOCAL lock_timeout = '5s';",
            "SET lock_timeout = '5s'; ALTER TABLE app_user ADD COLUMN nickname VARCHAR(80);",
            "CREATE INDEX ix_a ON a (b);",
            "CREATE TRIGGER t AFTER INSERT ON audit_event FOR EACH ROW EXECUTE FUNCTION f();",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a ADD CONSTRAINT fk_a FOREIGN KEY (b) REFERENCES b (id);",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a ADD CONSTRAINT ck_a CHECK (b > 0);",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a ADD COLUMN id2 UUID DEFAULT gen_random_uuid();",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a ADD COLUMN n BIGSERIAL;",
            "SET LOCAL lock_timeout = '5s'; ALTER TABLE a ADD COLUMN t NUMERIC GENERATED ALWAYS AS (b * 2) STORED;",
            "VACUUM FULL a;",
            "CLUSTER a USING ix_a;",
            "REINDEX TABLE a;",
        ]:
            with self.subTest(sql=sql):
                self.assertNotEqual(self.errors(sql), [])

    def test_lock_timeout_values(self):
        for value, ok in [("'5s'", True), ("'5000ms'", True), ("5000", True), ("'10s'", True), ("TO '2s'", True),
                          ("'0'", False), ("0", False), ("'11s'", False), ("'1min'", False), ("'2h'", False),
                          ("'soon'", False), ("'0.5us'", True)]:
            sep = " " if value.startswith("TO") else " = "
            sql = f"SET LOCAL lock_timeout{sep}{value}; ALTER TABLE a ADD COLUMN n INT;"
            with self.subTest(value=value):
                self.assertEqual(self.errors(sql) == [], ok, self.errors(sql))

    def test_other_locking_statements(self):
        for sql, want in [
            ("DROP INDEX ix_a;", "error"),
            ("ALTER INDEX ix_a SET TABLESPACE t;", "error"),
            ("LOCK TABLE a IN ACCESS EXCLUSIVE MODE;", "error"),
            ("SET LOCAL lock_timeout = '5s'; DROP INDEX ix_a;", "ok"),
            ("DROP INDEX CONCURRENTLY ix_a;", "ok"),
            ("CREATE TABLE b (id INT); CREATE INDEX ix_b ON b (id); DROP INDEX ix_b;", "ok"),
            ("SET LOCAL lock_timeout = '5s'; REFRESH MATERIALIZED VIEW mv;", "warning"),
            ("REFRESH MATERIALIZED VIEW CONCURRENTLY mv;", "ok"),
            ("DO $$ BEGIN EXECUTE 'ALTER TABLE a ADD COLUMN x INT'; END $$;", "warning"),
            ("UPDATE a SET n = 0;", "warning"),
            ("DELETE FROM a;", "warning"),
            ("UPDATE a SET n = 0 WHERE id < 100;", "ok"),
        ]:
            errors, warnings = check_migrations.lock_problems(sql)
            got = "error" if errors else "warning" if warnings else "ok"
            with self.subTest(sql=sql):
                self.assertEqual(got, want, (errors, warnings))

    def test_index_on_an_existing_table_warns(self):
        errors, warnings = check_migrations.lock_problems("SET LOCAL lock_timeout = '5s'; CREATE INDEX ix_a ON a (b);")
        self.assertEqual(errors, [])
        self.assertEqual(len(warnings), 1)


class ChangeTest(unittest.TestCase):
    """Runs check() against a throwaway git repository."""

    def run_check(self, before, after):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=CI", "-c", "user.email=ci@example.org", "-c", "commit.gpgsign=false",
                     *args], cwd=root, text=True).strip()

            def write(files):
                for name, sql in files.items():
                    path = root / MIGRATIONS / name
                    if sql is None:
                        path.unlink()
                    else:
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_text(sql)
                (root / "README").write_text(str(files))  # every commit changes something
                git("add", "-A")
                git("commit", "-qm", "change")
                return git("rev-parse", "HEAD")

            git("init", "-q")
            base = write(before)
            head = write(after)
            out = io.StringIO()
            cwd = Path.cwd()
            try:
                os.chdir(root)
                with contextlib.redirect_stdout(out):
                    errors = check_migrations.check({"EVENT_NAME": "pull_request", "BASE_SHA": base, "HEAD_SHA": head})
            finally:
                os.chdir(cwd)
            return errors, out.getvalue()

    def test_new_safe_migration_passes(self):
        errors, out = self.run_check({"V1__a.sql": "CREATE TABLE a (id INT);"},
                                     {"V2__b.sql": "SET LOCAL lock_timeout = '5s';\nALTER TABLE a ADD COLUMN note TEXT;"})
        self.assertEqual(errors, 0, out)

    def test_missing_lock_timeout_fails(self):
        errors, out = self.run_check({"V1__a.sql": "CREATE TABLE a (id INT);"},
                                     {"V2__b.sql": "ALTER TABLE a ADD COLUMN note TEXT;"})
        self.assertEqual(errors, 1)
        self.assertIn("Migration blocks the running version", out)

    def test_declared_lock_exception_only_warns(self):
        errors, out = self.run_check(
            {"V1__a.sql": "CREATE TABLE a (id INT);"},
            {"V2__b.sql": "-- migration-safety: lock table a has under 100 rows\nREINDEX TABLE a;"})
        self.assertEqual(errors, 0, out)
        self.assertIn("table a has under 100 rows", out)

    def test_new_unsafe_migration_fails(self):
        errors, out = self.run_check({"V1__a.sql": "CREATE TABLE a (id INT, note TEXT);"},
                                     {"V2__b.sql": "SET LOCAL lock_timeout = '5s';\nALTER TABLE a DROP COLUMN note;"})
        self.assertEqual(errors, 1)
        self.assertIn("Unsafe migration", out)

    def test_declared_contract_only_warns(self):
        errors, out = self.run_check(
            {"V1__a.sql": "CREATE TABLE a (id INT, note TEXT);"},
            {"V2__b.sql": "-- migration-safety: contract note unused since release 41\nSET LOCAL lock_timeout = '5s';\nALTER TABLE a DROP COLUMN note;"})
        self.assertEqual(errors, 0, out)
        self.assertIn("Contract migration", out)

    def test_contract_marker_needs_a_reason(self):
        errors, _ = self.run_check({"V1__a.sql": "CREATE TABLE a (id INT, note TEXT);"},
                                   {"V2__b.sql": "-- migration-safety: contract\nSET LOCAL lock_timeout = '5s';\nALTER TABLE a DROP COLUMN note;"})
        self.assertEqual(errors, 1)

    def test_editing_an_existing_migration_fails(self):
        errors, out = self.run_check({"V1__a.sql": "CREATE TABLE a (id INT);"},
                                     {"V1__a.sql": "CREATE TABLE a (id BIGINT);"})
        self.assertEqual(errors, 1)
        self.assertIn("Migration changed", out)

    def test_deleting_an_existing_migration_fails(self):
        errors, _ = self.run_check({"V1__a.sql": "CREATE TABLE a (id INT);"}, {"V1__a.sql": None})
        self.assertEqual(errors, 1)

    def test_no_range_checks_nothing(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(check_migrations.check({"EVENT_NAME": "workflow_dispatch"}), 0)


if __name__ == "__main__":
    unittest.main()
