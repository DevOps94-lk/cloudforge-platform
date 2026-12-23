import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

classifier = Path(__file__).resolve().parents[1] / "classify_changes.py"


class ChangedPathsTest(unittest.TestCase):
    def test_cross_folder_moves(self):
        for source, destination, event, images, terraform, e2e in [
            ("backend", "docs", "pull_request", '["backend"]', False, False),
            ("frontend", "backend", "pull_request", '["backend","frontend"]', False, False),
            ("infra", "docs", "pull_request", "[]", True, False),
            ("e2e", "docs", "pull_request", "[]", False, True),
            (".github/scripts", "docs", "pull_request", '["backend","frontend"]', True, True),
            ("backend", "docs", "push", '["backend","frontend"]', False, False),
        ]:
            with self.subTest(source=source, destination=destination, event=event), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                def git(*args):
                    return subprocess.check_output(["git", "-c", "user.name=CI", "-c", "user.email=ci@example.org",
                                                    "-c", "commit.gpgsign=false", *args], cwd=root, text=True).strip()
                git("init", "-q")
                (root / source).mkdir(parents=True)
                (root / destination).mkdir()
                (root / source / "sample").write_text("same content")
                git("add", ".")
                git("commit", "-qm", "initial")
                base = git("rev-parse", "HEAD")
                git("mv", f"{source}/sample", f"{destination}/sample")
                git("commit", "-qm", "move")
                head = git("rev-parse", "HEAD")
                output = root / "result"
                subprocess.run([sys.executable, classifier], cwd=root, check=True, env=dict(
                    os.environ, EVENT_NAME=event, BASE_SHA=base, HEAD_SHA=head, PUSH_BEFORE=base,
                    PUSH_AFTER=head, GITHUB_OUTPUT=str(output)))
                self.assertEqual(dict(line.split("=", 1) for line in output.read_text().splitlines()), {
                    "images": images, "backend": str("backend" in images).lower(),
                    "frontend": str("frontend" in images).lower(), "terraform": str(terraform).lower(),
                    "e2e": str(e2e).lower()})


if __name__ == "__main__":
    unittest.main()
