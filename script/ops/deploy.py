#!/usr/bin/env python3
"""Pinned Burt rollout. Run on clawd only after exact-head review, CI and merge.

Usage: deploy.py <merged-sha> [--pr N] [--check-only] [--no-prove] [--no-auto-rollback]

Stages releases/<sha12> from ~/dev/treb via git archive, verifies it, backs up the
six broker modules, the sandbox drop-in, the ledger and both SQLite databases,
installs the modules, repoints the drop-in, restarts workbench then sandbox, and
health-checks the result. Policy, burt.env, verification drop-in and runtime limits
are never modified; the ledger keeps every existing field and only records the new
commit/release/backup/health (plus pr<N>_rollout when --pr is given).
"""
import argparse, datetime, hashlib, json, os, re, shutil, sqlite3, subprocess, sys, time
from pathlib import Path

os.umask(0o077)
HOME = Path.home()
STATE = HOME / '.local/share/burt-irc'
BROKER = HOME / '.local/share/burt-workbench'
SOURCE = HOME / 'dev/treb'
BOTDROP = HOME / '.config/systemd/user/burt-sandbox.service.d/80-workbench.conf'
LEDGER = STATE / 'deployment.json'
DATABASES = [STATE / 'data/burt.sqlite', BROKER / 'jobs.sqlite']
MODULES = ['broker.py', 'runner.py', 'repository.py', 'launch.py', 'verification.py', 'references.py']
SERVICES = ['burt-workbench.service', 'burt-sandbox.service']  # start order
RELEASE_RE = r'/home/hunter/\.local/share/burt-irc/releases/[a-f0-9]+'


def log(msg):
    print(f'[deploy] {msg}', flush=True)


def run(*args, **kw):
    return subprocess.run(list(args), check=True, text=True, **kw)


def ctl(*args):
    run('systemctl', '--user', *args)


def perl_env():
    shell = run('bash', '-c', f'eval "$(perl -I{HOME}/perl5/lib/perl5 -Mlocal::lib)"; env -0',
                capture_output=True).stdout
    return dict(item.split('=', 1) for item in shell.split('\0') if '=' in item)


def stage(sha, prove):
    run('git', '-C', str(SOURCE), 'fetch', '-q', 'origin')
    if subprocess.run(['git', '-C', str(SOURCE), 'merge-base', '--is-ancestor', sha, 'origin/main']).returncode:
        sys.exit(f'{sha} is not on origin/main; deploy only merged commits')
    release = STATE / 'releases' / sha[:12]
    if release.exists():
        log(f'release exists: {release}')
    else:
        tmp = release.with_name(release.name + '.staging')
        shutil.rmtree(tmp, ignore_errors=True)
        tmp.mkdir(mode=0o700, parents=True)
        archive = subprocess.Popen(['git', '-C', str(SOURCE), 'archive', sha], stdout=subprocess.PIPE)
        run('tar', '-x', '-C', str(tmp), stdin=archive.stdout)
        if archive.wait() != 0:
            sys.exit('git archive failed')
        tmp.rename(release)
        log(f'staged {release}')
    for name in MODULES:
        assert (release / 'script/workbench' / name).is_file(), f'release lacks {name}'
        run('python3', '-m', 'py_compile', str(release / 'script/workbench' / name))
    env = perl_env()
    run('perl', '-Ilib', '-c', 'burt.pl', cwd=release, env=env, capture_output=True)
    log('burt.pl syntax OK; six broker modules compile')
    if prove:
        result = subprocess.run(['prove', '-lr', 't'], cwd=release, env=env, text=True, capture_output=True)
        print(result.stdout.strip().splitlines()[-1] if result.stdout.strip() else '')
        if result.returncode != 0:
            print(result.stdout[-4000:], result.stderr[-2000:])
            sys.exit('prove failed; not deploying')
        log('prove -lr t PASS')
    return release


def quick_check(path):
    with sqlite3.connect(path) as db:
        return db.execute('pragma quick_check').fetchall() == [('ok',)]


def backup(tag):
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    dest = STATE / f'backup-{tag}-{stamp}'
    dest.mkdir(mode=0o700)
    for source in [BOTDROP, LEDGER]:
        shutil.copy2(source, dest / source.name)
    for name in MODULES:
        if (BROKER / name).exists():
            shutil.copy2(BROKER / name, dest / name)
    for source in DATABASES:
        with sqlite3.connect(source) as original, sqlite3.connect(dest / source.name) as copy:
            original.backup(copy)
        assert quick_check(dest / source.name), f'backup quick_check failed: {source.name}'
    lines = ['#!/bin/bash', 'set -euo pipefail',
             'systemctl --user stop burt-sandbox.service', 'systemctl --user stop burt-workbench.service']
    for name in MODULES:
        lines.append(f'cp {dest / name} {BROKER / name}' if (dest / name).exists() else f'rm -f {BROKER / name}')
    lines += [f'cp {dest / BOTDROP.name} {BOTDROP}', f'cp {dest / LEDGER.name} {LEDGER}',
              'systemctl --user daemon-reload', 'systemctl --user start burt-workbench.service',
              'sleep 2', 'systemctl --user start burt-sandbox.service']
    (dest / 'rollback.sh').write_text('\n'.join(lines) + '\n')
    (dest / 'rollback.sh').chmod(0o700)
    log(f'backup {dest}')
    return dest


def install(release):
    for name in MODULES:
        shutil.copy2(release / 'script/workbench' / name, BROKER / name)
    old = BOTDROP.read_text()
    new = re.sub(RELEASE_RE, str(release), old)
    assert str(release) in new, 'drop-in has no release path to repoint'
    BOTDROP.write_text(new)
    ctl('daemon-reload')
    ctl('start', SERVICES[0])
    for _ in range(50):
        if (BROKER / 'ipc/broker.sock').exists():
            break
        time.sleep(0.1)
    ctl('start', SERVICES[1])


def health(release, since):
    time.sleep(20)
    problems = []
    for unit in SERVICES:
        props = dict(line.split('=', 1) for line in run(
            'systemctl', '--user', 'show', unit, '-p', 'ActiveState', '-p', 'NRestarts',
            capture_output=True).stdout.split())
        if props.get('ActiveState') != 'active' or props.get('NRestarts') != '0':
            problems.append(f'{unit}: {props}')
    for name in MODULES:
        if (BROKER / name).read_bytes() != (release / 'script/workbench' / name).read_bytes():
            problems.append(f'module mismatch: {name}')
    exec_start = run('systemctl', '--user', 'show', 'burt-sandbox.service', '-p', 'ExecStart',
                     capture_output=True).stdout
    if str(release) not in exec_start:
        problems.append('sandbox ExecStart does not reference release')
    for db in DATABASES:
        if not quick_check(db):
            problems.append(f'quick_check failed: {db}')
    journal = run('journalctl', '--user', '-u', 'burt-sandbox.service', '--since', since, '--no-pager',
                  capture_output=True).stdout
    irc = 'irc.perl.org:6667 connected' if 'connected to irc.perl.org' in journal else None
    if not irc:
        problems.append('no IRC connection line in sandbox journal')
    return problems, irc


def record(sha, release, dest, irc, pr):
    ledger = json.loads(LEDGER.read_text())
    active = ledger.setdefault('active_runtime', {})
    policy = Path(active.get('policy', HOME / '.local/share/burt-policies/dictionary.json'))
    if active.get('policy_sha256') and policy.is_file():
        assert hashlib.sha256(policy.read_bytes()).hexdigest() == active['policy_sha256'], \
            'policy changed outside rollout; refusing to record'
    now = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    health_record = dict(bot_db_quick_check='ok', broker_db_quick_check='ok',
                         broker_modules=f'six modules match {sha[:12]}',
                         services='active; zero automatic restarts', irc_connection=irc, verified_at=now)
    if pr:
        health_record['merged_pr'] = pr
    active.update(commit=sha, release=str(release), backup=str(dest), live_health=health_record)
    if pr:
        ledger[f'pr{pr}_rollout'] = dict(commit=sha, release=str(release), backup=str(dest), verified_at=now)
    LEDGER.write_text(json.dumps(ledger, indent=2) + '\n')
    log('ledger updated')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('sha')
    ap.add_argument('--pr', type=int)
    ap.add_argument('--check-only', action='store_true', help='stage and verify; do not touch services')
    ap.add_argument('--no-prove', action='store_true')
    ap.add_argument('--no-auto-rollback', action='store_true')
    args = ap.parse_args()
    if not re.fullmatch('[a-f0-9]{40}', args.sha):
        sys.exit('sha must be a full 40-hex commit')
    release = stage(args.sha, not args.no_prove)
    if args.check_only:
        log('check-only: services untouched')
        return
    since = datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')
    ctl('stop', SERVICES[1])
    ctl('stop', SERVICES[0])
    dest = None
    try:
        dest = backup(f'pr{args.pr}' if args.pr else 'rollout')
    except Exception as err:
        # Nothing was installed yet: restore service on the untouched runtime.
        log(f'backup failed ({err}); restarting unchanged services')
        ctl('start', SERVICES[0]); time.sleep(2); ctl('start', SERVICES[1])
        sys.exit(1)
    try:
        install(release)
        problems, irc = health(release, since)
    except Exception as err:
        problems, irc = [f'deploy error: {err}'], None
    if problems:
        log('HEALTH FAILED: ' + '; '.join(problems))
        if not args.no_auto_rollback:
            log('auto-rollback via ' + str(dest / 'rollback.sh'))
            run(str(dest / 'rollback.sh'))
        else:
            log('rollback available: ' + str(dest / 'rollback.sh'))
        sys.exit(1)
    record(args.sha, release, dest, irc, args.pr)
    log(f'deployed {args.sha[:12]}; rollback: {dest / "rollback.sh"}')


if __name__ == '__main__':
    main()
