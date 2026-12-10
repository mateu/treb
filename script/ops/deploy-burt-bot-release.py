#!/usr/bin/env python3
# tool: Deploy a merged mateu/treb commit as Burt's IRC bot release (git-archive release copy, sandbox compile check, backups + rollback script, drop-in switch, restart burt-sandbox only, health check, ledger entry); use for bot-only changes that leave the workbench broker alone. [mutates]
"""Usage: deploy-burt-bot-release.py --sha <full sha on origin/main> [--dry-run] [--allow-active-jobs]

Refuses when the change since the live release touches script/workbench/ (use the full
broker procedure for those), when the SHA is not on origin/main, or when the workbench has
running jobs (unless --allow-active-jobs). Restarts only burt-sandbox.service; Burt leaves and
rejoins IRC. Writes a rollback script into the backup directory before switching.
"""
import argparse, datetime, json, re, shutil, sqlite3, subprocess, sys, time
from pathlib import Path

ROOT = Path("/home/hunter/dev/treb")
HOME = Path("/home/hunter")
STATE = HOME / ".local/share/burt-irc"
BROKER_DB = HOME / ".local/share/burt-workbench/jobs.sqlite"
DROPIN = HOME / ".config/systemd/user/burt-sandbox.service.d/80-workbench.conf"
UNIT = "burt-sandbox.service"
REL_RE = re.compile(r"/home/hunter/\.local/share/burt-irc/releases/([a-f0-9]+)")


def run(*a, **kw):
    return subprocess.run(a, check=True, text=True, **kw)


def out(*a):
    return subprocess.check_output(a, text=True).strip()


def show(prop):
    return out("systemctl", "--user", "show", UNIT, "-p", prop, "--value")


def backupdb(src, dst):
    with sqlite3.connect(src) as o, sqlite3.connect(dst) as c:
        o.backup(c)
        if c.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise RuntimeError(f"backup quick_check failed: {dst}")


def workbench_changes(root, old, new):
    """Every path under script/workbench changed between two commits.

    NUL-separated and unstripped, so git neither quotes nor trims a name, and
    without rename detection, so a rename reports its source path too.
    """
    raw = subprocess.run(["git", "-C", str(root), "diff", "--name-only", "-z", "--no-renames", old, new,
                          "--", "script/workbench"], check=True, capture_output=True).stdout
    return [p for p in raw.decode("utf-8", "surrogateescape").split("\0") if p]


def blocking_workbench_paths(paths):
    """The changed workbench paths (from workbench_changes) that need the full
    broker rollout: all but top-level test_*.py files (CI's unittest discovery
    pattern), because the broker runs from its installed copy and nothing at
    runtime imports them.
    """
    return [p for p in paths if not re.fullmatch(r"script/workbench/test_[^/]*\.py", p)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sha", required=True)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--allow-active-jobs", action="store_true")
    a = ap.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", a.sha):
        sys.exit("need a full 40-character SHA")

    run("git", "-C", str(ROOT), "fetch", "-q", "origin")
    if subprocess.run(["git", "-C", str(ROOT), "merge-base", "--is-ancestor", a.sha, "origin/main"]).returncode != 0:
        sys.exit(f"{a.sha[:12]} is not on origin/main (merge first)")
    old_dropin = DROPIN.read_text()
    m = REL_RE.search(old_dropin)
    if not m:
        sys.exit("cannot find the current release path in the drop-in")
    cur_dir = STATE / "releases" / m.group(1)
    cur_commit = (cur_dir / ".git-commit").read_text().strip() if (cur_dir / ".git-commit").exists() else out("git", "-C", str(ROOT), "rev-parse", m.group(1))
    if cur_commit == a.sha:
        sys.exit(f"{a.sha[:12]} is already live")
    blocking = blocking_workbench_paths(workbench_changes(ROOT, cur_commit, a.sha))
    if blocking:
        sys.exit("change touches script/workbench (use the full broker rollout):\n" + "\n".join(blocking))
    changed = out("git", "-C", str(ROOT), "diff", "--name-only", cur_commit, a.sha)
    if BROKER_DB.exists():
        with sqlite3.connect(BROKER_DB) as db:
            active = db.execute("SELECT id,state FROM jobs WHERE state IN ('running','publishing','uncertain')").fetchall()
        if active and not a.allow_active_jobs:
            sys.exit(f"active workbench jobs block the restart: {active}")
    release = STATE / "releases" / a.sha[:12]
    print(f"live {cur_commit[:12]} -> {a.sha[:12]}; files changed:\n  " + changed.replace("\n", "\n  "))
    if a.dry_run:
        print(f"dry run: would create {release}, compile-check it, back up, switch {DROPIN.name}, restart {UNIT}")
        return 0
    if release.exists():
        sys.exit(f"release exists: {release}")

    release.mkdir(mode=0o700, parents=True)
    (release / ".git-commit").write_text(a.sha + "\n")
    archive = subprocess.Popen(["git", "-C", str(ROOT), "archive", "--format=tar", a.sha], stdout=subprocess.PIPE)
    run("tar", "-x", "-C", str(release), stdin=archive.stdout)
    archive.stdout.close()
    if archive.wait():
        raise RuntimeError("git archive failed")
    launcher = release / "script/run-burt-isolated.sh"
    if not launcher.is_file():
        raise RuntimeError("missing launcher")
    check = subprocess.run([str(launcher), "check"], capture_output=True, text=True, cwd=str(release))
    if check.returncode != 0 or "syntax OK" not in (check.stdout + check.stderr):
        raise RuntimeError("sandbox compile check failed:\n" + (check.stdout + check.stderr)[-800:])
    print("sandbox compile check: syntax OK")

    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    backup = STATE / f"backup-bot-{a.sha[:12]}-{stamp}"
    backup.mkdir(mode=0o700)
    shutil.copy2(DROPIN, backup / DROPIN.name)
    shutil.copy2(STATE / "deployment.json", backup / "deployment.json")
    backupdb(STATE / "data/burt.sqlite", backup / "burt.sqlite")
    rollback = backup / "rollback.sh"
    rollback.write_text(f"""#!/bin/bash
# Restores the previous Burt release ({cur_commit[:12]}) and ledger.
set -euo pipefail
cp "{backup}/{DROPIN.name}" "{DROPIN}"
cp "{backup}/deployment.json" "{STATE}/deployment.json"
systemctl --user daemon-reload
systemctl --user restart {UNIT}
""")
    rollback.chmod(0o700)

    new_dropin = REL_RE.sub(str(release), old_dropin)
    if new_dropin == old_dropin or str(release) not in new_dropin:
        raise RuntimeError("unsafe drop-in path substitution")
    restarts_before = int(show("NRestarts") or 0)
    DROPIN.write_text(new_dropin)
    run("systemctl", "--user", "daemon-reload")
    since = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    run("systemctl", "--user", "restart", UNIT)

    connected = False
    for _ in range(45):
        time.sleep(2)
        log = subprocess.run(["journalctl", "--user", "-u", UNIT, "--since", since, "--no-pager", "-o", "cat"],
                             capture_output=True, text=True).stdout
        if re.search(r"\] \[info\] connected to ", log):
            connected = True
            break
    time.sleep(5)
    state, restarts = show("ActiveState"), int(show("NRestarts") or 0)
    log = subprocess.run(["journalctl", "--user", "-u", UNIT, "--since", since, "--no-pager", "-o", "cat"],
                         capture_output=True, text=True).stdout
    errors = [l for l in log.splitlines() if re.search(r"\[error\]|Died at|Can't locate|compilation failed", l)]
    healthy = state == "active" and restarts == restarts_before and connected and not errors
    exec_path = show("ExecStart")
    with sqlite3.connect(STATE / "data/burt.sqlite") as db:
        db_ok = db.execute("PRAGMA quick_check").fetchall() == [("ok",)]

    ledger = json.loads((STATE / "deployment.json").read_text())
    entry = {"commit": a.sha, "release": str(release), "previous_commit": cur_commit, "backup": str(backup),
             "deployed_at": stamp, "files_changed": changed.splitlines(), "healthy": healthy,
             "checks": {"service": state, "restarts_added": restarts - restarts_before, "irc_connected": connected,
                        "error_lines": len(errors), "db_quick_check": db_ok, "exec_uses_release": str(release) in exec_path}}
    if healthy:
        ledger["active_runtime"] = {**ledger.get("active_runtime", {}), "commit": a.sha, "release": str(release), "backup": str(backup)}
    ledger.setdefault("bot_releases", []).append(entry)
    (STATE / "deployment.json").write_text(json.dumps(ledger, indent=2) + "\n")
    (STATE / "deployment.json").chmod(0o600)
    print(json.dumps(entry, indent=2))
    if not healthy:
        print(f"UNHEALTHY: roll back with {rollback}", file=sys.stderr)
        if errors:
            print("\n".join(errors[-10:]), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
