"""Select CI jobs for a GitHub event. Git paths are NUL-delimited bytes."""
import json
import os
import subprocess


def classify(env):
    event = env["EVENT_NAME"]
    components = ["backend", "frontend"]
    selected = components
    terraform = True
    e2e = True
    revision = None
    if event == "pull_request":
        revision = f"{env['BASE_SHA']}...{env['HEAD_SHA']}"
    elif event == "push":
        before = env["PUSH_BEFORE"]
        if before and before.strip("0") and subprocess.run(
            ["git", "cat-file", "-e", f"{before}^{{commit}}"], check=False
        ).returncode == 0:
            revision = f"{before}..{env['PUSH_AFTER']}"
    if revision:
        paths = subprocess.check_output(
            ["git", "diff", "--no-renames", "--name-only", "-z", revision, "--"]
        ).split(b"\0")
        shared_paths = (b".github/workflows/", b".github/scripts/", b".github/actions/")
        shared = any(path.startswith(shared_paths) for path in paths)
        terraform = shared or any(p.startswith(b"infra/") for p in paths)
        e2e = shared or any(p.startswith(b"e2e/") for p in paths)
        selected = [
            component for component in components
            if shared or any(path.startswith(component.encode() + b"/") for path in paths)
        ]
        if event == "push" and selected:
            selected = components
    return {
        "backend": "backend" in selected,
        "frontend": "frontend" in selected,
        "images": selected,
        "terraform": terraform,
        "e2e": e2e,
    }


if __name__ == "__main__":
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        for key, value in classify(os.environ).items():
            print(f"{key}={json.dumps(value, separators=(',', ':'))}", file=output)
