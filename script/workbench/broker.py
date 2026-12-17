#!/usr/bin/python3
"""Narrow local IPC: run immutable text inputs; publish only successful bundles."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import socketserver
import sqlite3
import sys
import time
import urllib.error
import urllib.request
import uuid

from runner import (run, validate, MAX_JSON_BYTES, MAX_INPUT_BYTES, MAX_GIST_INPUT_BYTES,
                    MAX_OUTPUT_BYTES, InputSizeError, BrokerRejection, TIME_LIMIT_SECONDS, MEMORY_LIMIT_BYTES)
from repository import GitHubHTTPRejected, Repository, validate_destination, validate_source, validate_files
from github import GitHub, GitHubError, GitHubHTTPError, GitHubPolicyError, GitHubTransportError, classify
from verification import Verification
from references import References, CATALOG

BASE = Path.home() / '.local/share/burt-workbench'
TOKEN = Path.home() / '.config/burt-publisher/gist.token'
MAX_REQUEST = MAX_JSON_BYTES
MAX_ATTEMPTS = 13
MAX_MODEL_ITERATIONS = 26
MAX_PROGRESS_NOTICES = 8
MAX_PUBLIC_WRITES = 1
TERMINAL_REPORT_RESERVE = 1
GITHUB_AUDIT_LIMIT = 4096
GITHUB_WRITE_CAP = 60
GITHUB_ACTIONS = ('github_whoami', 'github_api', 'github_read', 'github_commit_files')

# Operator-only audit: fixed strings, never arbitrary exception/source text.
AUDIT_LIMIT = 512
AUDIT_TTL = 7 * 86400
SNAPSHOT_TTL = 300
REJECTION_SCHEMA_VERSION = 1
REPEAT_REJECTION_LIMIT = 3
ACTIONS = frozenset(('run', 'publish', 'repo_read', 'repo_run',
                     'repo_inspect', 'job_inspect', 'repo_repair', 'repo_diagnose', 'reference', 'task_status',
                     'task_progress', 'task_checkpoint', 'checkpoint_status', 'task_resume') + GITHUB_ACTIONS)
# `irc_fold` on the Perl side emits the rfc1459 canonical alphabet. Do not
# require an alphanumeric first character: IRC permits a leading special.
REQUESTER_IDENTITY = re.compile(r'[a-z0-9_{}|~][a-z0-9_{}|~\-]{0,63}')
SAFE_REASONS = frozenset({
    'Burt gist credential is not installed; ask the operator',
    'branch changed; read project and retest against the new base',
    'branch changed; read project and retest before publishing',
    'delete only existing files, without also replacing them',
    'diagnostic jobs cannot be published; rerun the complete project suite',
    'direct repository publication needs one unambiguous saved project candidate',
    'encoded project response exceeds transport bound',
    'expected public writable burt-agent/workspace',
    'file/directory collision',
    'files must contain 1..32 text files',
    'gist credential is not owned by burt-agent',
    'gist credential must have mode 600',
    'gist submission failed or response was lost; operator reconciliation required; do not retry',
    'GitHub writes require an allowlisted trusted requester',
    'limit: GitHub write cap reached for this task',
    'global limit: 10 gist submissions per day',
    'global limit: 10 submissions per day',
    'global limit: 30 sandbox runs per hour',
    'input files exceed 64 KiB',
    'invalid action or fields',
    'invalid base commit',
    'invalid branch head',
    'invalid command; use absolute python3, perl, or sh',
    'invalid commit tree',
    'invalid created commit',
    'invalid created tree',
    'invalid job id',
    'invalid project slug',
    'invalid task status',
    'invalid text file',
    'invalid title',
    'invalid turn scope',
    'invalid verification policy',
    'job JSON exceeds 2 MiB',
    'job not found in this request',
    'job publication destination does not match tool',
    'job requires exactly files and argv',
    'last execution reserved for trusted project verification',
    'limit: 5 sandbox attempts per IRC request',
    'limit: one gist submission per IRC request',
    'limit: one submission per IRC request',
    'object required',
    'sandbox projects currently support only burt-agent/workspace',
    'only a successful, recent, unsubmitted job can be published',
    'only an unsubmitted completed job can be repaired',
    'operator verification policy required for this project',
    'oversized or unterminated request',
    'project contains unsupported or oversized files',
    'project directory is not a tree',
    'project exceeds 64 KiB',
    'project requires 1..32 text files',
    'reference URL changed',
    'reference deadline exceeded',
    'repair requires file replacements and an explicit deletion list',
    'repository credential must belong to burt-agent',
    'repository credential requires private directory and mode 600',
    'repository job not found in this request',
    'repository operation deadline exceeded',
    'repository response exceeds bound',
    'repository submission failed or response lost; operator reconciliation required; do not retry',
    'repository tree exceeds bound',
    'task channel mismatch',
    'task deadline reached; terminal report reserved',
    'task is terminal; operator inspection required',
    'trusted verification receipt missing or stale; retest',
    'unexpected gist owner or URL',
    'unexpected updated ref',
    'unsupported blob encoding',
    'use a burt/<lowercase-slug> branch; main is never writable',
    'use flat ASCII filenames and text without NUL',
    'use safe relative text paths; no hidden files, traversal or NUL',
    'use the original repository test job, not a diagnostic',
    'verification baseline changed; operator review required',
    'verification policy must not be symlink/group/world writable',
    'verification runtime changed; restart/review required',
    'workbench is restricted to irc.perl.org #ai or #mateu-test',
})


# Fixed operator-controlled policy failures cannot change by retrying a payload.
NON_RETRYABLE_POLICY = {
    'operator verification policy required for this project':
        'The branch is not approved for test runs; the operator needs to add it to the verification policy.',
    'verification baseline changed; operator review required':
        'The verification baseline changed; the operator must review and approve it.',
    'verification runtime changed; restart/review required':
        'The verification runtime changed; the operator must review it and restart the broker.',
    'verification policy must not be symlink/group/world writable':
        'The operator must correct the verification policy file permissions.',
}

def log_limit(kind, action, job, scope, channel, value, limit, unit):
    """D6: one metadata-only WORKBENCH_LIMIT line per sandbox/size limit event."""
    sys.stderr.write('WORKBENCH_LIMIT ' + json.dumps(
        {'action': action, 'channel': channel, 'job': job, 'kind': kind, 'limit': limit,
         'scope': scope[:12] if isinstance(scope, str) else None, 'unit': unit, 'value': value},
        sort_keys=True, separators=(',', ':')) + '\n')
    sys.stderr.flush()


def log_runner_error(action, job, scope, channel, exc):
    """D4: one metadata-only WORKBENCH_ERROR line when the sandbox runner raises.

    Never file contents, argv or output; only the exception type and a
    whitespace-collapsed, 200-character excerpt of its message.
    """
    error = re.sub(r'\s+', ' ', str(exc)).strip()[:200]
    sys.stderr.write('WORKBENCH_ERROR ' + json.dumps(
        {'action': action, 'channel': channel, 'job': job, 'kind': 'runner_error',
         'scope': scope[:12] if isinstance(scope, str) else None,
         'error_type': type(exc).__name__, 'error': error},
        sort_keys=True, separators=(',', ':')) + '\n')
    sys.stderr.flush()


def reconcile_pending_pull_request(db, repository, task_id):
    """Reconcile one persisted PR-create operation without issuing a GitHub write."""
    if not isinstance(task_id, str) or not re.fullmatch(r'[a-f0-9]{64}', task_id):
        raise BrokerRejection('invalid pull request reconciliation task id')

    receipt = db.execute('SELECT * FROM reconciled_pull_request_operations WHERE task_id=?',
                         (task_id,)).fetchone()
    if receipt:
        return dict(receipt) | {'reconciled': True, 'replayed': True}

    pending = db.execute('SELECT * FROM pending_pull_request_operations WHERE task_id=?',
                         (task_id,)).fetchone()
    if not pending:
        raise BrokerRejection('pending pull request operation not found')
    if pending['operation'] != 'repo_pr_create':
        raise BrokerRejection('only pending pull request creation can be reconciled')

    # The lookup validates the fixed repository, main base, burt/* branch and
    # exact stored SHA. It performs only GET requests; absence is not evidence
    # that the original POST did not succeed and therefore remains blocked.
    pull = repository.find_pull_request(pending['branch'], pending['head_sha'])
    if pull is None:
        raise BrokerRejection('no identity-matching pull request found; record remains pending; do not retry')

    db.execute('BEGIN IMMEDIATE')
    try:
        receipt = db.execute('SELECT * FROM reconciled_pull_request_operations WHERE task_id=?',
                             (task_id,)).fetchone()
        if receipt:
            db.commit()
            return dict(receipt) | {'reconciled': True, 'replayed': True}

        current = db.execute('SELECT * FROM pending_pull_request_operations WHERE task_id=?',
                             (task_id,)).fetchone()
        if (not current or current['operation'] != 'repo_pr_create'
                or (current['branch'], current['head_sha']) != (pull['branch'], pull['head_sha'])):
            raise BrokerRejection('pending pull request operation changed; inspect before reconciling')

        budget = db.execute('SELECT terminal_reason FROM task_phase_budgets WHERE task_id=?',
                            (task_id,)).fetchone()
        # A process can crash after durable write admission but before the
        # uncertain-result handler sets terminal state. Every reconciliation
        # outcome must establish the absorbing uncertainty reason: a normal
        # no-report/final-report reason can otherwise permit task resume, and
        # retention may have pruned the lifecycle row while preserving pending
        # external-write evidence.
        now = time.time()
        if budget:
            db.execute('''UPDATE task_phase_budgets
                          SET phase='stopped',terminal_reason='publication_uncertain',updated=?
                          WHERE task_id=?''', (now, task_id))
        else:
            db.execute('''INSERT INTO task_phase_budgets
                          (task_id,deadline,phase,model_iterations,sandbox_attempts,public_writes,
                           progress_notices,terminal_reports,terminal_reason,updated)
                          VALUES (?,?,?,?,?,?,?,?,?,?)''',
                       (task_id, now, 'stopped', 0, 0, 0, 0, 0, 'publication_uncertain', now))

        state = 'merged' if pull['merged'] else pull['state']
        db.execute('''INSERT INTO repository_pull_requests VALUES (?,?,?,?,?,?,?,?)
                      ON CONFLICT(branch,head_sha) DO UPDATE SET number=excluded.number,url=excluded.url,
                      state=excluded.state,merge_sha=excluded.merge_sha,updated=excluded.updated''',
                   (pull['branch'], pull['head_sha'], pull['number'], pull['url'], state,
                    pull.get('merge_sha'), time.time(), time.time()))
        db.execute('''INSERT INTO reconciled_pull_request_operations
                      VALUES (?,?,?,?,?,?,?)''',
                   (task_id, pull['branch'], pull['head_sha'], pull['number'], pull['url'], state, time.time()))
        cleared = db.execute('''DELETE FROM pending_pull_request_operations
                                WHERE task_id=? AND branch=? AND head_sha=? AND operation='repo_pr_create' ''',
                             (task_id, pull['branch'], pull['head_sha']))
        if cleared.rowcount != 1:
            raise BrokerRejection('pending pull request operation changed; inspect before reconciling')
        db.commit()
    except Exception:
        db.rollback()
        raise
    return {'task_id': task_id, 'branch': pull['branch'], 'head_sha': pull['head_sha'],
            'number': pull['number'], 'url': pull['url'], 'state': state,
            'reconciled': True, 'replayed': False}


def confirm_absent_pending_pull_request(db, repository, task_id, operator, commit=False):
    """Operator-only, GET-verified retirement of one absent PR-create receipt."""
    if not isinstance(task_id, str) or not re.fullmatch(r'[a-f0-9]{64}', task_id):
        raise BrokerRejection('invalid pull request reconciliation task id')
    if not isinstance(operator, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,63}', operator):
        raise BrokerRejection('invalid reconciliation operator')

    confirmed = db.execute('SELECT * FROM absent_pull_request_confirmations WHERE task_id=?',
                           (task_id,)).fetchone()
    if confirmed:
        return dict(confirmed) | {'confirmed': True, 'replayed': True}
    pending = db.execute('SELECT * FROM pending_pull_request_operations WHERE task_id=?',
                         (task_id,)).fetchone()
    if not pending or pending['operation'] != 'repo_pr_create':
        raise BrokerRejection('pending pull request creation not found')

    # Preview always reaches the GitHub authority and never opens a write transaction.
    evidence = repository.absent_pull_request_evidence(pending['branch'], pending['head_sha'])
    result = {'task_id': task_id, 'operator': operator, 'evidence': evidence,
              'confirmed': False, 'replayed': False}
    if not commit:
        return result

    # The evidence is intentionally fetched again immediately before the atomic
    # state transition; unknown or changed remote state fails before any local clear.
    evidence = repository.absent_pull_request_evidence(pending['branch'], pending['head_sha'])
    db.execute('BEGIN IMMEDIATE')
    try:
        confirmed = db.execute('SELECT * FROM absent_pull_request_confirmations WHERE task_id=?',
                               (task_id,)).fetchone()
        if confirmed:
            db.commit()
            return dict(confirmed) | {'confirmed': True, 'replayed': True}
        current = db.execute('SELECT * FROM pending_pull_request_operations WHERE task_id=?',
                             (task_id,)).fetchone()
        if (not current or current['operation'] != 'repo_pr_create'
                or (current['branch'], current['head_sha']) != (pending['branch'], pending['head_sha'])):
            raise BrokerRejection('pending pull request operation changed; record remains pending')
        now = time.time()
        budget = db.execute('SELECT 1 FROM task_phase_budgets WHERE task_id=?', (task_id,)).fetchone()
        if budget:
            db.execute("UPDATE task_phase_budgets SET phase='stopped',terminal_reason='publication_uncertain',updated=? WHERE task_id=?",
                       (now, task_id))
        else:
            db.execute('''INSERT INTO task_phase_budgets
                          (task_id,deadline,phase,model_iterations,sandbox_attempts,public_writes,
                           progress_notices,terminal_reports,terminal_reason,updated)
                          VALUES (?,?,?,?,?,?,?,?,?,?)''',
                       (task_id, now, 'stopped', 0, 0, 0, 0, 0, 'publication_uncertain', now))
        evidence_json = json.dumps(evidence, sort_keys=True, separators=(',', ':'))
        db.execute('''INSERT INTO absent_pull_request_confirmations
                      (task_id,branch,head_sha,operator,confirmed_at,evidence)
                      VALUES (?,?,?,?,?,?)''',
                   (task_id, pending['branch'], pending['head_sha'], operator, now, evidence_json))
        cleared = db.execute("DELETE FROM pending_pull_request_operations WHERE task_id=? AND branch=? AND head_sha=? AND operation='repo_pr_create'",
                             (task_id, pending['branch'], pending['head_sha']))
        if cleared.rowcount != 1:
            raise BrokerRejection('pending pull request operation changed; record remains pending')
        remaining = db.execute("SELECT 1 FROM pending_pull_request_operations WHERE branch=? AND head_sha=? AND operation='repo_pr_create' LIMIT 1",
                               (pending['branch'], pending['head_sha'])).fetchone()
        if not remaining:
            db.execute("UPDATE repository_pull_requests SET state='absent_confirmed',number=NULL,url=NULL,merge_sha=NULL,updated=? WHERE branch=? AND head_sha=? AND state='create_uncertain'",
                       (now, pending['branch'], pending['head_sha']))
        db.commit()
    except Exception:
        db.rollback()
        raise
    return result | {'evidence': evidence, 'confirmed': True}


class Broker:
    def max_attempts(self):
        return MAX_ATTEMPTS

    def __init__(self, base=BASE, token=TOKEN, execute=run, verification=None, verify_execute=None):
        self.base, self.token, self.execute = Path(base), Path(token), execute
        self.base.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.db = sqlite3.connect(self.base / 'jobs.sqlite')
        self.db.row_factory = sqlite3.Row
        self.db.execute('''CREATE TABLE IF NOT EXISTS jobs
            (id TEXT PRIMARY KEY, scope TEXT, digest TEXT, created REAL,
             files TEXT, title TEXT, result TEXT, state TEXT, url TEXT,
             UNIQUE(scope,digest))''')
        self.db.execute('CREATE TABLE IF NOT EXISTS repo_jobs (id TEXT PRIMARY KEY, destination TEXT NOT NULL)')
        self.db.execute('''CREATE TABLE IF NOT EXISTS rejections
            (seq INTEGER PRIMARY KEY, created REAL, scope TEXT, channel TEXT,
             network TEXT, action TEXT, request_sha256 TEXT, reason TEXT, error_kind TEXT,
             code TEXT, schema_version INTEGER)''')
        # Bounded operator-only dispatch ledger: provenance and action only.
        # It intentionally never stores source, tool args, output, or secrets.
        self.db.execute('''CREATE TABLE IF NOT EXISTS dispatches
            (seq INTEGER PRIMARY KEY, created REAL, scope TEXT, requester TEXT,
             channel TEXT, network TEXT, action TEXT)''')
        for column, definition in (('code', 'TEXT'), ('schema_version', 'INTEGER')):
            try: self.db.execute(f'ALTER TABLE rejections ADD COLUMN {column} {definition}')
            except sqlite3.OperationalError: pass
        self.db.execute('''CREATE TABLE IF NOT EXISTS rejection_fingerprints
            (scope TEXT NOT NULL, action TEXT NOT NULL, digest TEXT NOT NULL,
             count INTEGER NOT NULL, updated REAL NOT NULL,
             PRIMARY KEY(scope, action, digest))''')
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_status
            (scope TEXT PRIMARY KEY, channel TEXT, network TEXT, created REAL,
             updated REAL, phase TEXT, reason TEXT)''')
        # Checkpoints are append-only recovery receipts. A resumed task gets a
        # fresh authorization scope but retains its original task identity.
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_scopes
            (scope TEXT PRIMARY KEY, task_id TEXT NOT NULL, requester TEXT NOT NULL,
             channel TEXT NOT NULL, network TEXT NOT NULL, created REAL NOT NULL)''')
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_checkpoints
            (id TEXT PRIMARY KEY, task_id TEXT NOT NULL, parent TEXT, scope TEXT NOT NULL,
             requester TEXT NOT NULL, channel TEXT NOT NULL, network TEXT NOT NULL,
             created REAL NOT NULL, phase TEXT NOT NULL, reason TEXT NOT NULL)''')
        # A cached replay returns an old job as the task's newest execution.
        # Preserve that selection independently of immutable creation times and
        # prunable audit events so checkpoints resume the actual last result.
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_execution_selections
            (task_id TEXT PRIMARY KEY, job_id TEXT NOT NULL, execution_state TEXT NOT NULL, selected REAL NOT NULL)''')
        try: self.db.execute('ALTER TABLE task_execution_selections ADD COLUMN execution_state TEXT')
        except sqlite3.OperationalError: pass
        # Attempt budget is durable task state, not a count over the prunable
        # job journal. It must survive restart and job-retention pruning.
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_budgets
            (task_id TEXT PRIMARY KEY, attempts INTEGER NOT NULL, updated REAL NOT NULL)''')
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_publications
            (task_id TEXT PRIMARY KEY, consumed INTEGER NOT NULL, updated REAL NOT NULL)''')
        # Global public-write limits are based on attempted write time, never
        # on the age of the immutable tested job selected for publication.
        self.db.execute('''CREATE TABLE IF NOT EXISTS publication_attempts
            (job_id TEXT PRIMARY KEY, attempted REAL NOT NULL)''')
        # Authoritative lifecycle state. Legacy attempt/publication tables stay
        # migration-safe indexes, but new transitions are admitted here first.
        self.db.execute('''CREATE TABLE IF NOT EXISTS task_phase_budgets
            (task_id TEXT PRIMARY KEY, deadline REAL NOT NULL, phase TEXT NOT NULL,
             model_iterations INTEGER NOT NULL, sandbox_attempts INTEGER NOT NULL, public_writes INTEGER NOT NULL,
             progress_notices INTEGER NOT NULL, terminal_reports INTEGER NOT NULL,
             terminal_reason TEXT, updated REAL NOT NULL)''')
        self.db.execute('''CREATE TABLE IF NOT EXISTS repo_snapshots
            (id TEXT PRIMARY KEY, scope TEXT NOT NULL, channel TEXT NOT NULL,
             network TEXT NOT NULL, snapshot TEXT NOT NULL, created REAL NOT NULL,
             expires REAL NOT NULL, state TEXT NOT NULL)''')
        # A direct ordinary publication request chooses once. Persisting the
        # selection makes retries idempotent and prevents later work from being
        # substituted into the original human authorization.
        self.db.execute('''CREATE TABLE IF NOT EXISTS direct_repo_publications
            (scope TEXT PRIMARY KEY, job_id TEXT NOT NULL, requester TEXT NOT NULL,
             channel TEXT NOT NULL, network TEXT NOT NULL, created REAL NOT NULL)''')
        # A successful material repository change is the durable candidate for
        # its human/channel/destination workspace. Read-only and base-only
        # verification runs deliberately do not replace it.
        self.db.execute('''CREATE TABLE IF NOT EXISTS repository_candidates
            (requester TEXT NOT NULL, channel TEXT NOT NULL, network TEXT NOT NULL,
             branch TEXT NOT NULL, project TEXT NOT NULL, job_id TEXT NOT NULL,
             created REAL NOT NULL,
             PRIMARY KEY(requester,channel,network,branch,project))''')
        # Retain legacy PR-operation tables for live-database compatibility and
        # the operator-only reconciler. Runtime dispatch no longer writes them.
        self.db.execute('''CREATE TABLE IF NOT EXISTS repository_pull_requests
            (branch TEXT NOT NULL, head_sha TEXT NOT NULL, number INTEGER,
             url TEXT, state TEXT NOT NULL, merge_sha TEXT, created REAL NOT NULL,
             updated REAL NOT NULL, PRIMARY KEY(branch,head_sha))''')
        # This table is operational state, unlike the bounded audit journal
        # below: an in-flight external write must survive audit pruning.
        self.db.execute('''CREATE TABLE IF NOT EXISTS pending_pull_request_operations
            (task_id TEXT PRIMARY KEY, branch TEXT NOT NULL, head_sha TEXT NOT NULL,
             number INTEGER, url TEXT, operation TEXT NOT NULL, created REAL NOT NULL)''')
        # A local operator reconciliation is a distinct durable receipt. It
        # preserves the original task identity after the pending row is gone,
        # so repeats can converge without re-querying or retrying GitHub.
        self.db.execute('''CREATE TABLE IF NOT EXISTS reconciled_pull_request_operations
            (task_id TEXT PRIMARY KEY, branch TEXT NOT NULL, head_sha TEXT NOT NULL,
             number INTEGER NOT NULL, url TEXT NOT NULL, state TEXT NOT NULL,
             reconciled REAL NOT NULL)''')
        # Append-only operator receipts for an explicit, independently verified
        # absence; this is not a runtime/model dispatch path.
        self.db.execute('''CREATE TABLE IF NOT EXISTS absent_pull_request_confirmations
            (task_id TEXT PRIMARY KEY, branch TEXT NOT NULL, head_sha TEXT NOT NULL,
             operator TEXT NOT NULL, confirmed_at REAL NOT NULL, evidence TEXT NOT NULL)''')
        # State tables above are mutable operational indexes. Keep an append-only
        # receipt for every resource transition for recovery and audit.
        self.db.execute('''CREATE TABLE IF NOT EXISTS resource_checkpoints
            (id TEXT PRIMARY KEY, resource_kind TEXT NOT NULL, resource_id TEXT NOT NULL,
             task_id TEXT NOT NULL, scope TEXT NOT NULL, requester TEXT,
             channel TEXT NOT NULL, network TEXT NOT NULL, created REAL NOT NULL,
             state TEXT NOT NULL)''')
        # Operator-only account audit: request metadata and body digest only,
        # never tool bodies, responses, or credentials.
        self.db.execute('''CREATE TABLE IF NOT EXISTS github_requests
            (seq INTEGER PRIMARY KEY, created REAL NOT NULL, task_id TEXT NOT NULL, requester TEXT NOT NULL,
             channel TEXT NOT NULL, action TEXT NOT NULL, method TEXT NOT NULL, path TEXT NOT NULL,
             status INTEGER, request_id TEXT, body_sha256 TEXT)''')
        # Account writes have their own per-task cap, separate from the single
        # fixed-repository publication budget in task_phase_budgets.
        self.db.execute('''CREATE TABLE IF NOT EXISTS github_write_budgets
            (task_id TEXT PRIMARY KEY, writes INTEGER NOT NULL, updated REAL NOT NULL)''')
        (self.base / 'jobs.sqlite').chmod(0o600)
        self.prune_audit()
        self.db.commit()
        self.repository = Repository()
        self.verification = verification
        self.verify_execute = verify_execute or (lambda job, checks: run(job, checks=checks))
        self.references = References()
        self.github = GitHub()

    def prune_audit(self):
        now = time.time()
        self.db.execute('DELETE FROM rejections WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM rejections WHERE seq NOT IN '
                        '(SELECT seq FROM rejections ORDER BY seq DESC LIMIT ?)', (AUDIT_LIMIT,))
        self.db.execute('DELETE FROM dispatches WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM dispatches WHERE seq NOT IN '
                        '(SELECT seq FROM dispatches ORDER BY seq DESC LIMIT ?)', (AUDIT_LIMIT,))
        self.db.execute('DELETE FROM task_status WHERE updated<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM task_status WHERE scope NOT IN '
                        '(SELECT scope FROM task_status ORDER BY updated DESC LIMIT ?)', (AUDIT_LIMIT,))
        self.db.execute('DELETE FROM task_checkpoints WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM task_checkpoints WHERE id NOT IN '
                        '(SELECT id FROM task_checkpoints ORDER BY created DESC LIMIT ?)', (AUDIT_LIMIT,))
        self.db.execute('DELETE FROM task_scopes WHERE task_id NOT IN (SELECT DISTINCT task_id FROM task_checkpoints) '
                        'AND created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM task_budgets WHERE task_id NOT IN (SELECT DISTINCT task_id FROM task_checkpoints) '
                        'AND updated<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM task_publications WHERE task_id NOT IN (SELECT DISTINCT task_id FROM task_checkpoints) '
                        'AND updated<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM publication_attempts WHERE attempted<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM task_phase_budgets WHERE task_id NOT IN (SELECT DISTINCT task_id FROM task_checkpoints) '
                        'AND task_id NOT IN (SELECT task_id FROM pending_pull_request_operations) '
                        'AND task_id NOT IN (SELECT task_id FROM reconciled_pull_request_operations) '
                        'AND task_id NOT IN (SELECT task_id FROM absent_pull_request_confirmations) AND updated<?',
                        (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM task_execution_selections WHERE task_id NOT IN (SELECT DISTINCT task_id FROM task_checkpoints) '
                        'AND selected<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM direct_repo_publications WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM repository_candidates WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM repository_candidates WHERE job_id NOT IN (SELECT id FROM jobs)')
        self.db.execute('DELETE FROM repository_pull_requests WHERE updated<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM resource_checkpoints WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM resource_checkpoints WHERE id NOT IN '
                        '(SELECT id FROM resource_checkpoints ORDER BY created DESC,id DESC LIMIT ?)', (AUDIT_LIMIT,))
        expired_snapshots = self.db.execute(
            'SELECT id,scope,channel,network FROM repo_snapshots WHERE state="active" AND expires<=?', (now,)).fetchall()
        self.db.execute('UPDATE repo_snapshots SET state="expired" WHERE state="active" AND expires<=?', (now,))
        for row in expired_snapshots:
            self.resource_checkpoint('snapshot', row['id'], dict(row), 'expired', now)
        self.prune_snapshots(now)
        self.db.execute('DELETE FROM rejection_fingerprints WHERE updated<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM github_requests WHERE created<?', (now - AUDIT_TTL,))
        self.db.execute('DELETE FROM github_requests WHERE seq NOT IN '
                        '(SELECT seq FROM github_requests ORDER BY seq DESC LIMIT ?)', (GITHUB_AUDIT_LIMIT,))
        self.db.execute('DELETE FROM github_write_budgets WHERE task_id NOT IN (SELECT DISTINCT task_id FROM task_checkpoints) '
                        'AND updated<?', (now - AUDIT_TTL,))

    def recoverable_snapshot_ids(self):
        rows = self.db.execute('SELECT r.destination FROM repo_jobs r JOIN jobs j ON j.id=r.id '
                               'LEFT JOIN task_scopes s ON s.scope=j.scope WHERE j.state IN (\'passed\',\'failed\') AND EXISTS '
                               '(SELECT 1 FROM task_checkpoints c WHERE c.task_id=COALESCE(s.task_id,j.scope))').fetchall()
        return {snapshot_id for row in rows
                for snapshot_id in [json.loads(row['destination']).get('snapshot_id')] if snapshot_id}

    def prune_jobs(self, now):
        # A checkpoint is a recovery receipt, so keep the complete saved bundle
        # for every task it still names even after ordinary journal retention.
        self.db.execute("DELETE FROM jobs WHERE created<? AND state NOT IN ('publishing','uncertain') "
                        'AND NOT EXISTS (SELECT 1 FROM task_checkpoints c LEFT JOIN task_scopes s '
                        'ON s.scope=jobs.scope WHERE c.task_id=COALESCE(s.task_id,jobs.scope))',
                        (now - 7*86400,))

    def prune_snapshots(self, now):
        protected=sorted(self.recoverable_snapshot_ids())
        placeholders=','.join('?' for _ in protected)
        keep=(f' AND id NOT IN ({placeholders})' if protected else '')
        self.db.execute('DELETE FROM repo_snapshots WHERE created<?'+keep,
                        (now - AUDIT_TTL, *protected))
        self.db.execute('DELETE FROM repo_snapshots WHERE id NOT IN '
                        '(SELECT id FROM repo_snapshots ORDER BY created DESC LIMIT ?)'+keep,
                        (AUDIT_LIMIT, *protected))

    def create_snapshot(self, req):
        legacy = 'repo' not in req or (req['repo'] == 'burt-agent/workspace'
                  and ('branch' in req or 'project' in req) and not ({'ref', 'path'} & req.keys()))
        snapshot = (self.repository.snapshot(req.get('branch'), req.get('project')) if legacy
                    else self.repository.snapshot(req.get('branch'), req.get('project'),
                                                  repo=req['repo'], ref=req.get('ref'), path=req.get('path')))
        now = time.time()
        snapshot_id = uuid.uuid4().hex
        self.db.execute('INSERT INTO repo_snapshots VALUES (?,?,?,?,?,?,?,?)',
                        (snapshot_id, req['scope'], req['channel'], req['network'],
                         json.dumps(snapshot, sort_keys=True), now, now + SNAPSHOT_TTL, 'active'))
        self.resource_checkpoint('snapshot', snapshot_id, req, 'active', now)
        self.prune_audit()
        self.db.commit()
        return snapshot | {'snapshot_id': snapshot_id}

    def load_snapshot(self, req, snapshot_id, require_active=True):
        if not isinstance(snapshot_id, str) or not re.fullmatch(r'[a-f0-9]{32}', snapshot_id):
            raise BrokerRejection('invalid repository snapshot id')
        row = self.db.execute('SELECT * FROM repo_snapshots WHERE id=?', (snapshot_id,)).fetchone()
        if not row or not self.resource_scope_authorized(req, row['scope'], row['channel'], row['network']):
            raise BrokerRejection('repository snapshot not found in this request')
        if row['state'] == 'active' and row['expires'] <= time.time():
            self.db.execute('UPDATE repo_snapshots SET state="expired" WHERE id=?', (snapshot_id,))
            self.resource_checkpoint('snapshot', snapshot_id, req, 'expired')
            self.db.commit()
            row = self.db.execute('SELECT * FROM repo_snapshots WHERE id=?', (snapshot_id,)).fetchone()
        if require_active and row['state'] != 'active':
            raise BrokerRejection('repository snapshot expired; read project again')
        return json.loads(row['snapshot']) | {'snapshot_id': snapshot_id}

    @staticmethod
    def materialize_files(base, changes, deleted):
        if (not isinstance(changes, dict) or not isinstance(deleted, list)
                or any(not isinstance(name, str) for name in deleted)
                or len(deleted) != len(set(deleted))):
            raise BrokerRejection('repository test requires file replacements and an explicit deletion list')
        if any(name not in base or name in changes for name in deleted):
            raise BrokerRejection('delete only existing files, without also replacing them')
        files = dict(base)
        files.update(changes)
        for name in deleted:
            del files[name]
        return files

    @staticmethod
    def candidate_delta(base, files):
        return ({name: value for name, value in files.items() if base.get(name) != value},
                sorted(set(base) - set(files)))

    def record_rejection(self, req, exc, raw=None):
        # Scope/channel/action come only from the trusted runtime IPC envelope.
        # Never reflect exception/request bytes; fingerprint them only for bounded retry control.
        original = req
        req = req if isinstance(req, dict) else {}
        scope = req.get('scope')
        scope = scope if isinstance(scope, str) and re.fullmatch('[a-f0-9]{64}', scope) else None
        channel = req.get('channel') if req.get('channel') in ('#ai', '#mateu-test') else None
        network = 'irc.perl.org' if req.get('network') == 'irc.perl.org' else None
        action = req.get('action')
        action = action if isinstance(action, str) and action in ACTIONS else None
        digest = hashlib.sha256(raw if raw is not None else
            json.dumps(original, sort_keys=True, ensure_ascii=True).encode()).hexdigest()
        message = str(exc)
        uncertain = ('submission failed or response lost' in message
                     or 'submission failed or response was lost' in message
                     or 'publication outcome requires operator reconciliation' in message
                     or 'pull request submission outcome is uncertain' in message
                     or 'pull request merge outcome is uncertain' in message)
        stale = message.startswith('branch changed') or 'snapshot expired' in message
        budget = message.startswith(('limit:', 'global limit:'))
        github_http = isinstance(exc, GitHubHTTPRejected)
        github_policy = isinstance(exc, GitHubError) and action in GITHUB_ACTIONS
        code, public, disposition = (
            ('publication_uncertain', 'publication outcome requires operator reconciliation', 'terminal') if uncertain else
            ('github_http_rejected', 'GitHub rejected the pull request operation', 'retryable') if github_http else
            # GitHubError messages are fixed broker strings; credentials and
            # caller bytes never reach them.
            ('github_policy', message, 'retryable') if github_policy else
            ('stale_base', 'repository base changed; read and retest', 'retryable') if stale else
            ('budget_exhausted', 'request budget exhausted', 'terminal') if budget else
            ('transport_unavailable', 'broker unavailable; operator inspection required', 'retryable') if isinstance(exc, (TimeoutError, OSError)) else
            ('invalid_request', 'request rejected by Workbench policy', 'retryable'))
        reason = (exc.audit_reason() if github_http else message if github_policy else
                  message if message in SAFE_REASONS or isinstance(exc, (InputSizeError, BrokerRejection)) else 'unclassified broker error')
        for prefix in ('baseline files cannot be deleted: ', 'protected baseline file changed: ',
                       'new files restricted to approved regression directories: ', 'unknown reference; available: '):
            if message.startswith(prefix): reason = prefix.rstrip(': ')
        kind = ('github_http' if github_http else 'validation' if isinstance(exc, ValueError) else 'type' if isinstance(exc, TypeError) else
                'missing_field' if isinstance(exc, KeyError) else 'transport' if isinstance(exc, (TimeoutError, OSError)) else 'internal')
        repeated = 0
        if scope and action:
            self.db.execute('INSERT INTO rejection_fingerprints VALUES (?,?,?,?,?) '
                            'ON CONFLICT(scope,action,digest) DO UPDATE SET count=count+1,updated=excluded.updated',
                            (scope, action, digest, 1, time.time()))
            repeated = self.db.execute('SELECT count FROM rejection_fingerprints WHERE scope=? AND action=? AND digest=?',
                                       (scope, action, digest)).fetchone()[0]
            if repeated >= REPEAT_REJECTION_LIMIT: disposition = 'terminal'
        self.db.execute('INSERT INTO rejections (created,scope,channel,network,action,request_sha256,reason,error_kind,code,schema_version) '
                        'VALUES (?,?,?,?,?,?,?,?,?,?)',
                        (time.time(), scope, channel, network, action, digest, reason, kind, code, REJECTION_SCHEMA_VERSION))
        self.prune_audit(); self.db.commit()
        result = {'rejection_schema': REJECTION_SCHEMA_VERSION, 'code': code, 'message': public,
                  'action': action, 'disposition': disposition,
                  'reconciliation': 'required' if uncertain else None,
                  'repeat_count': min(repeated, REPEAT_REJECTION_LIMIT)}
        # The model sees the same broker-authored reason the operator audit
        # records verbatim (SAFE_REASONS or a BrokerRejection, never caller
        # bytes), so it can correct a refused request instead of retrying blind.
        # code/message/disposition stay as they were.
        if reason == message and (message in SAFE_REASONS or isinstance(exc, BrokerRejection)):
            result['reason'] = message
        # D3: burt sees why an InputSizeError or file-count refusal fired,
        # without changing code/message/disposition or the stored audit reason.
        if isinstance(exc, InputSizeError):
            result['reason'] = message
            log_limit('input_bytes', action, None, scope, channel,
                      exc.submitted_bytes, exc.allowed_bytes, 'bytes')
        elif message in ('files must contain 1..32 text files', 'project requires 1..32 text files'):
            result['reason'] = message
            log_limit('file_count', action, None, scope, channel, None, 32, 'files')
        if message in NON_RETRYABLE_POLICY:
            result.update(reason=message, message=message, disposition='terminal',
                          retryable=False, required_action=NON_RETRYABLE_POLICY[message],
                          instruction='Not retryable; do not repeat this request; tell the requester.')
        if github_http:
            result['github_http'] = {'status': exc.status, 'message': exc.message,
                                     'request_id': exc.request_id}
        return result

    def task_binding(self, scope):
        row = self.db.execute('SELECT * FROM task_scopes WHERE scope=?', (scope,)).fetchone()
        return row or {'scope': scope, 'task_id': scope}

    def resource_scope_authorized(self, req, resource_scope, resource_channel, resource_network):
        """Authorize resources by durable task identity, never by caller replay."""
        if resource_channel != req['channel'] or resource_network != req['network']:
            return False
        # Keep same-scope legacy rows usable before their first checkpoint.
        if resource_scope == req['scope']:
            return True
        current = self.db.execute('SELECT * FROM task_scopes WHERE scope=?', (req['scope'],)).fetchone()
        resource = self.db.execute('SELECT * FROM task_scopes WHERE scope=?', (resource_scope,)).fetchone()
        return bool(current and resource and current['task_id'] == resource['task_id']
                    and current['requester'] == resource['requester']
                    and current['channel'] == resource['channel']
                    and current['network'] == resource['network'])

    def resource_checkpoint(self, resource_kind, resource_id, req, state, now=None):
        binding = self.task_binding(req['scope'])
        requester = binding['requester'] if 'requester' in binding.keys() else None
        self.db.execute('INSERT INTO resource_checkpoints VALUES (?,?,?,?,?,?,?,?,?,?)',
                        (uuid.uuid4().hex, resource_kind, resource_id, binding['task_id'], req['scope'],
                         requester, req['channel'], req['network'],
                         time.time() if now is None else now, state))

    def load_job(self, req, job_id, error='job not found in this request'):
        job = self.db.execute('SELECT * FROM jobs WHERE id=?', (job_id,)).fetchone()
        if not job or not self.resource_scope_authorized(req, job['scope'], req['channel'], req['network']):
            # Every caller passes a fixed broker string, so it may reach the model.
            raise BrokerRejection(error)
        return job

    def task_job_rows(self, task_id):
        return self.db.execute('SELECT j.id,j.state,j.created,j.result,j.url,r.destination,e.execution_state FROM jobs j '
                               'LEFT JOIN task_scopes s ON s.scope=j.scope LEFT JOIN repo_jobs r ON r.id=j.id '
                               'LEFT JOIN task_execution_selections e ON e.task_id=COALESCE(s.task_id,j.scope) '
                               'AND e.job_id=j.id WHERE COALESCE(s.task_id,j.scope)=? '
                               'ORDER BY e.job_id IS NOT NULL,j.created,j.id', (task_id,)).fetchall()

    def pending_pull_request(self, task_id):
        return self.db.execute('SELECT * FROM pending_pull_request_operations WHERE task_id=?',
                               (task_id,)).fetchone()

    def reconcile_pending_pull_request(self, task_id):
        """Operator-only recovery; this is deliberately not a runtime action."""
        return reconcile_pending_pull_request(self.db, self.repository, task_id)

    def remember_task_execution_selection(self, req, job_id, state, now=None):
        """Persist the latest non-diagnostic execution verdict for recovery."""
        if state not in ('passed', 'failed'):
            raise BrokerRejection('invalid execution selection state')
        task_id = self.task_binding(req['scope'])['task_id']
        self.db.execute('''INSERT INTO task_execution_selections
                         (task_id,job_id,execution_state,selected) VALUES (?,?,?,?)
                         ON CONFLICT(task_id) DO UPDATE SET job_id=excluded.job_id,
                         execution_state=excluded.execution_state,selected=excluded.selected''',
                        (task_id, job_id, state, time.time() if now is None else now))

    @staticmethod
    def execution_verdict(job):
        """Recover an immutable execution verdict after publication changes state."""
        if job['state'] in ('passed', 'failed'):
            return job['state']
        result = json.loads(job['result'])
        if result.get('reason') == 'exited' and result.get('exit_code') == 0:
            return 'passed'
        if result.get('reason'):
            return 'failed'
        return None

    @staticmethod
    def repository_candidate_key(destination):
        # Snapshot IDs and verification metadata are immutable evidence, not the
        # publication identity. A direct request selects one branch/project.
        return (destination['branch'], destination['project'])

    def direct_repository_publication_job(self, req):
        """Return the job durably bound to this direct IRC publication request."""
        requester = req.get('requester')
        if not isinstance(requester, str) or not REQUESTER_IDENTITY.fullmatch(requester):
            raise BrokerRejection('direct repository publication requires the trusted requester')
        bound = self.db.execute('SELECT * FROM direct_repo_publications WHERE scope=?',
                                (req['scope'],)).fetchone()
        if bound:
            if (bound['requester'], bound['channel'], bound['network']) != (
                    requester, req['channel'], req['network']):
                raise BrokerRejection('direct repository publication binding does not match request')
            row = self.db.execute('SELECT * FROM jobs WHERE id=?', (bound['job_id'],)).fetchone()
            if not row:
                raise BrokerRejection('direct repository publication binding is unavailable')
            return row
        # Indexed candidates are fast-path evidence, but legacy passed work
        # predates that index. Recover both sets before deciding that a single
        # candidate is unambiguous; otherwise an indexed project can shadow an
        # eligible legacy project.
        indexed = self.db.execute(
            'SELECT c.job_id FROM repository_candidates c JOIN jobs j ON j.id=c.job_id '
            'JOIN repo_jobs r ON r.id=j.id '
            'WHERE c.requester=? AND c.channel=? AND c.network=? '
            'AND j.state IN ("passed","published","publishing","uncertain") ORDER BY c.branch,c.project',
            (requester, req['channel'], req['network'])).fetchall()
        eligible = {}
        indexed_destinations = set()
        blocked_destinations = set()
        for candidate in indexed:
            job = self.db.execute('SELECT * FROM jobs WHERE id=?', (candidate['job_id'],)).fetchone()
            destination = json.loads(self.db.execute('SELECT destination FROM repo_jobs WHERE id=?',
                                                     (job['id'],)).fetchone()['destination'])
            key = self.repository_candidate_key(destination)
            if destination.get('branch') == 'main':
                continue
            indexed_destinations.add(key)
            if job['state'] in ('publishing', 'uncertain'):
                blocked_destinations.add(key)
            if job['state'] == 'passed':
                eligible.setdefault(key, (job, destination))
        rows = self.db.execute(
            'SELECT j.* FROM jobs j JOIN repo_jobs r ON r.id=j.id '
            'JOIN task_scopes s ON s.scope=j.scope '
            'WHERE j.state="passed" AND s.requester=? '
            'AND s.channel=? AND s.network=? ORDER BY j.created,j.id',
            (requester, req['channel'], req['network'])).fetchall()
        for row in rows:
            destination = json.loads(self.db.execute('SELECT destination FROM repo_jobs WHERE id=?',
                                                     (row['id'],)).fetchone()['destination'])
            if destination.get('diagnostic_only') or destination.get('branch') == 'main':
                continue
            key = self.repository_candidate_key(destination)
            if destination.get('candidate_material') is True:
                if key not in indexed_destinations:
                    eligible[key] = (row, destination)
                continue
            # Migration-safe recovery for jobs written before candidate lineage:
            # compare the immutable tested bundle with its immutable snapshot.
            try:
                # The candidate query already verifies the originating job's
                # requester/channel/network identity. Legacy snapshots belong
                # to that job's original scope, while this fresh publication
                # request intentionally has a new scope.
                snapshot = self.load_snapshot({**req, 'scope': row['scope']},
                                              destination['snapshot_id'], require_active=False)
                changes, deleted = self.candidate_delta(snapshot['files'], json.loads(row['files']))
                if (changes or deleted) and key not in indexed_destinations:
                    # Rows are oldest-first, so retain the newest tested legacy
                    # bundle for a destination while an indexed candidate keeps
                    # precedence over any recovered legacy history.
                    eligible[key] = (row, destination)
            except (KeyError, TypeError, ValueError):
                # Missing legacy evidence is not proof that a base-only run was
                # a candidate. Leave it unavailable rather than guessing.
                continue
        if blocked_destinations:
            raise BrokerRejection('publication outcome requires operator reconciliation')
        if len(eligible) != 1:
            raise BrokerRejection('direct repository publication needs one unambiguous saved project candidate')
        job, destination = next(iter(eligible.values()))
        self.remember_repository_candidate(req, job['id'], destination)
        self.db.execute('INSERT INTO direct_repo_publications VALUES (?,?,?,?,?,?)',
                        (req['scope'], job['id'], requester, req['channel'], req['network'], time.time()))
        # Commit before a side effect so a retry cannot reselect different work
        # after a crash or an uncertain publication outcome.
        self.db.commit()
        return job

    def remember_repository_candidate(self, req, job_id, destination):
        """Persist an intentional changed-and-passed project candidate.

        The broker, not model prose or a later base-only test, owns this
        lineage. The candidate remains bound to the originating requester,
        IRC channel/network, and fixed repository destination.
        """
        if (destination.get('branch') == 'main' or destination.get('diagnostic_only')
                or not destination.get('candidate_material')):
            return
        binding = self.task_binding(req['scope'])
        # An identity-bound task receipt is required for cross-request
        # selection. Older callers remain usable through migration fallback.
        requester = binding['requester'] if 'requester' in binding.keys() else None
        if not requester:
            return
        self.db.execute('''INSERT INTO repository_candidates VALUES (?,?,?,?,?,?,?)
                         ON CONFLICT(requester,channel,network,branch,project)
                         DO UPDATE SET job_id=excluded.job_id,created=excluded.created''',
                        (requester, req['channel'], req['network'], destination['branch'],
                         destination['project'], job_id, time.time()))

    def task_attempt_count(self, task_id):
        row = self.db.execute('SELECT attempts FROM task_budgets WHERE task_id=?', (task_id,)).fetchone()
        if row:
            return row['attempts']
        # Migration-safe baseline for a task created before durable accounting.
        attempts = len(self.task_job_rows(task_id))
        self.db.execute('INSERT OR IGNORE INTO task_budgets VALUES (?,?,?)', (task_id, attempts, time.time()))
        return attempts

    def consume_task_attempt(self, task_id, now):
        self.db.execute('INSERT INTO task_budgets VALUES (?,?,?) '
                        'ON CONFLICT(task_id) DO UPDATE SET attempts=attempts+1,updated=excluded.updated',
                        (task_id, 1, now))

    def task_publication_count(self, task_id):
        row = self.db.execute('SELECT consumed FROM task_publications WHERE task_id=?', (task_id,)).fetchone()
        if row:
            return row['consumed']
        consumed = self.db.execute('SELECT COUNT(*) FROM jobs j LEFT JOIN task_scopes s ON s.scope=j.scope '
                                   "WHERE COALESCE(s.task_id,j.scope)=? AND j.state IN ('published','publishing','uncertain')",
                                   (task_id,)).fetchone()[0]
        self.db.execute('INSERT OR IGNORE INTO task_publications VALUES (?,?,?)', (task_id, consumed, time.time()))
        return consumed

    def consume_task_publication(self, task_id, now):
        self.db.execute('INSERT INTO task_publications VALUES (?,?,?) '
                        'ON CONFLICT(task_id) DO UPDATE SET consumed=1,updated=excluded.updated',
                        (task_id, 1, now))

    def publication_attempt_count(self, now=None):
        now = time.time() if now is None else now
        # Pre-upgrade journals have no attempt receipt. Conservatively retain
        # their existing created-within-day accounting until a new attempt is
        # recorded for that job.
        return self.db.execute('SELECT COUNT(*) FROM ('
                               'SELECT job_id FROM publication_attempts WHERE attempted>? AND job_id NOT IN (SELECT id FROM repo_jobs) '
                               'UNION '
                               "SELECT id FROM jobs WHERE created>? AND state IN ('published','publishing','uncertain') "
                               'AND id NOT IN (SELECT id FROM repo_jobs) AND id NOT IN (SELECT job_id FROM publication_attempts))',
                               (now - 86400, now - 86400)).fetchone()[0]

    def record_publication_attempt(self, job_id, now=None):
        self.db.execute('INSERT OR IGNORE INTO publication_attempts VALUES (?,?)',
                        (job_id, time.time() if now is None else now))

    def consume_prior_task_publication_authority(self, task_id):
        now = time.time()
        # A database predating phase budgets can retain a passed job; initialize
        # its original task before enforcing its migrated publication allowance.
        row = self.ensure_task_phase_budget(task_id, now)
        if row['public_writes'] >= MAX_PUBLIC_WRITES:
            raise BrokerRejection('limit: one submission per IRC request')
        self.db.execute('UPDATE task_phase_budgets SET public_writes=public_writes+1,updated=? WHERE task_id=?',
                        (now, task_id))

    def ensure_task_phase_budget(self, task_id, now, deadline=None):
        row = self.db.execute('SELECT * FROM task_phase_budgets WHERE task_id=?', (task_id,)).fetchone()
        if row:
            return row
        deadline = deadline if isinstance(deadline, (int, float)) and deadline > now else now + 1800
        self.db.execute('INSERT INTO task_phase_budgets VALUES (?,?,?,?,?,?,?,?,?,?)',
                        (task_id, deadline, 'started', 0, self.task_attempt_count(task_id),
                         self.task_publication_count(task_id), 0, 0, None, now))
        return self.db.execute('SELECT * FROM task_phase_budgets WHERE task_id=?', (task_id,)).fetchone()

    def task_budget_status(self, task_id, now=None):
        now = time.time() if now is None else now
        row = self.ensure_task_phase_budget(task_id, now)
        return {'phase': row['phase'], 'terminal_reason': row['terminal_reason'],
                'deadline_remaining_seconds': max(0, int(row['deadline'] - now)),
                'remaining_budget': {
                    'model_iterations': max(0, MAX_MODEL_ITERATIONS - row['model_iterations']),
                    'sandbox_executions': max(0, self.max_attempts() - row['sandbox_attempts']),
                    'public_writes': max(0, MAX_PUBLIC_WRITES - row['public_writes']),
                    'progress_notices': max(0, MAX_PROGRESS_NOTICES - row['progress_notices']),
                    'terminal_reports': max(0, TERMINAL_REPORT_RESERVE - row['terminal_reports'])}}

    def admit_transition(self, task_id, operation, now=None, deadline=None, terminal_reason=None, model_iterations=None,
                         limit_message=None, allow_after_final_report=False):
        """Atomically admit one durable task operation before its side effect."""
        now = time.time() if now is None else now
        row = self.ensure_task_phase_budget(task_id, now, deadline)
        recording_publication_uncertainty = (operation == 'terminal' and terminal_reason == 'publication_uncertain')
        if (operation not in ('status', 'checkpoint', 'terminal_report') and row['terminal_reason']
                and not (recording_publication_uncertainty
                         or (allow_after_final_report and operation == 'public_write'
                             and row['terminal_reason'] == 'final_report'))):
            raise BrokerRejection('task is terminal; operator inspection required')
        if operation not in ('status', 'checkpoint', 'terminal_report', 'terminal') and now >= row['deadline']:
            self.db.execute('UPDATE task_phase_budgets SET phase=?,terminal_reason=?,updated=? WHERE task_id=?',
                            ('stopped', 'deadline', now, task_id))
            raise BrokerRejection('task deadline reached; terminal report reserved')
        updates = {'phase': row['phase'], 'terminal_reason': row['terminal_reason']}
        if model_iterations is not None:
            if not isinstance(model_iterations, int) or not 0 <= model_iterations <= MAX_MODEL_ITERATIONS:
                raise BrokerRejection('invalid model iteration count')
            updates['model_iterations'] = max(row['model_iterations'], model_iterations)
        if operation == 'sandbox':
            if row['sandbox_attempts'] >= self.max_attempts():
                raise ValueError(f'limit: {self.max_attempts()} sandbox attempts per IRC request')
            updates['sandbox_attempts'] = row['sandbox_attempts'] + 1
        elif operation == 'pull_request_write':
            # PR creation/merge is separately bounded by GitHub's normal
            # protection and expected-head checks, but must still honor the
            # durable task deadline and terminal lifecycle before side effects.
            pass
        elif operation == 'public_write':
            if row['public_writes'] >= MAX_PUBLIC_WRITES:
                raise ValueError(limit_message or 'limit: one submission per IRC request')
            updates['public_writes'] = row['public_writes'] + 1
        elif operation == 'progress':
            if row['progress_notices'] >= MAX_PROGRESS_NOTICES:
                raise BrokerRejection('limit: progress notice budget exhausted')
            updates['progress_notices'] = row['progress_notices'] + 1
        elif operation == 'terminal':
            updates['phase'] = 'stopped'
            # An attempted public write may become unknowable only after it has
            # crossed the irreversible boundary. Preserve that reconciliation
            # requirement even if final reporting or the deadline came first.
            updates['terminal_reason'] = (terminal_reason if recording_publication_uncertainty
                                          else terminal_reason or row['terminal_reason'] or 'terminal')
        elif operation == 'terminal_report':
            if row['terminal_reports'] == 0:
                updates['terminal_reports'] = 1
            updates['phase'] = 'reported'
            updates['terminal_reason'] = row['terminal_reason'] or terminal_reason or 'final_report'
        if updates != {'phase': row['phase'], 'terminal_reason': row['terminal_reason']}:
            columns = ','.join(f'{key}=?' for key in updates)
            self.db.execute(f'UPDATE task_phase_budgets SET {columns},updated=? WHERE task_id=?',
                            (*updates.values(), now, task_id))
        return self.task_budget_status(task_id, now)

    def checkpoint_summary(self, row):
        jobs = self.task_job_rows(row['task_id'])
        latest_repository_job = None
        for job in reversed(jobs):
            if job['destination']:
                destination = json.loads(job['destination'])
                if not destination.get('diagnostic_only'):
                    latest_repository_job = {'id': job['id'], 'state': job['state']}
                    break
        budget = self.task_budget_status(row['task_id'])
        latest_execution_job = None
        for job in reversed(jobs):
            destination = json.loads(job['destination']) if job['destination'] else {}
            if not destination.get('diagnostic_only'):
                latest_execution_job = {'id': job['id'], 'state': job['execution_state'] or job['state']}
                break
        latest_publication_job = None
        if latest_execution_job:
            for job in jobs:
                if job['id'] == latest_execution_job['id'] and job['state'] == 'published':
                    latest_publication_job = {'id': job['id'], 'url': job['url']}
                    break
        return {'checkpoint_id': row['id'], 'task_id': row['task_id'], 'parent_checkpoint_id': row['parent'],
                'phase': row['phase'], 'reason': row['reason'],
                'jobs': [{'id': j['id'], 'state': j['state']} for j in jobs],
                'latest_repository_job': latest_repository_job, 'latest_execution_job': latest_execution_job,
                'latest_publication_job': latest_publication_job,
                'attempts_remaining': budget['remaining_budget']['sandbox_executions'], 'budget': budget}

    @staticmethod
    def github_writers():
        # Same folding as the runtime's rfc1459 irc_fold, so configured nicks
        # compare equal to broker-bound requester identities. An entry may be
        # `nick!user@host`: the runtime, which sees the IRC prefix, checks the
        # mask; the broker keeps the nick. A malformed entry names nobody.
        fold = str.maketrans('[]\\^', '{}|~')
        writers = set()
        for item in os.environ.get('BURT_GITHUB_WRITERS', '').split(','):
            nick, bang, mask = item.strip().partition('!')
            if (re.fullmatch(r'[A-Za-z0-9\[\]\\`_^{|}-]{1,64}', nick)
                    and (not bang or re.fullmatch(r'[^!@\s,]+@[^!@\s,]+', mask))):
                writers.add(nick.lower().translate(fold))
        return writers

    def write_authority(self, req):
        """A write needs both: the runtime vouches that every speaker in the
        turn is an allowlisted writer, and the requester's nick is on the
        broker's own copy of the list."""
        return req.get('write_authority') is True and req['requester'] in self.github_writers()

    @staticmethod
    def github_write_cap():
        raw = os.environ.get('BURT_GITHUB_WRITE_CAP', '')
        return int(raw) if re.fullmatch(r'[0-9]{1,4}', raw.strip()) else GITHUB_WRITE_CAP

    def tested_commit_candidate(self, req):
        job_id = req['from_job']
        if not isinstance(job_id, str) or not re.fullmatch(r'[a-f0-9]{32}', job_id):
            raise GitHubError('invalid job id')
        binding = self.task_binding(req['scope'])
        if 'requester' in binding.keys() and (binding['requester'], binding['channel'], binding['network']) != (req['requester'], req['channel'], req['network']):
            raise GitHubError('task identity mismatch')
        job = self.load_job(req, job_id)
        if self.task_binding(job['scope'])['task_id'] != self.task_binding(req['scope'])['task_id']:
            raise GitHubError('job belongs to another task')
        row = self.db.execute('SELECT destination FROM repo_jobs WHERE id=?', (job_id,)).fetchone()
        if not row or job['state'] != 'passed':
            raise GitHubError('from_job requires a passed repository job')
        destination = json.loads(row['destination'])
        if destination.get('branch') == 'main':
            raise GitHubError('main verification jobs are test-only')
        if destination.get('diagnostic_only'):
            raise GitHubError('diagnostic jobs cannot supply tested commits')
        snapshot = self.load_snapshot(req, destination['snapshot_id'], require_active=False)
        if req['repo'] != snapshot.get('repository', 'burt-agent/workspace'):
            raise GitHubError('target repository must match tested snapshot')
        if req.get('base_ref', snapshot['base_sha']) != snapshot['base_sha']:
            raise GitHubError('branch moved since the tested snapshot; re-read and re-test')
        files = json.loads(job['files'])
        result = json.loads(job['result'])
        if self.verification is not None:
            policy = self.verification.prepare(snapshot, files)
            receipt = result.get('verification', {})
            if (destination.get('verification_policy') != self.verification.identity(policy)
                    or receipt.get('policy_sha256') != self.verification.identity(policy)
                    or receipt.get('kind') != 'trusted_checks'):
                raise GitHubError('trusted verification receipt missing or stale; retest')
        if req['branch'] == snapshot.get('default_branch', 'main'):
            raise GitHubError('from_job cannot write the default branch; create a new branch and open a PR')
        root = snapshot.get('path', 'projects/' + snapshot['project'])
        root = root + '/' if root else ''
        mapped = {root + name: content for name, content in files.items()}
        mapped.update({root + name: None for name in set(snapshot['files']) - set(files)})
        return {'files': mapped, 'base_sha': snapshot['base_sha'], 'job_id': job_id,
                'require_new_branch': req['branch'] != snapshot['branch'],
                'expected_exists': snapshot['exists'] if req['branch'] == snapshot['branch'] else None,
                'explicit_repo': snapshot.get('explicit_repo', False),
                'test_argv': result.get('argv', []), 'test_summary': result}

    def github_action(self, req):
        """Account-scoped GitHub work: broker-held token, envelope-bound requester."""
        action, requester = req['action'], req['requester']
        task_id = self.task_binding(req['scope'])['task_id']
        tested = None
        # Validate and classify fully before authorization, budget or I/O.
        if action == 'github_api':
            route = classify(req['method'], req['path'], req.get('body'))
            write, method, path = route.write, route.method, route.wire
        elif action == 'github_commit_files':
            if ('files' in req) == ('from_job' in req):
                raise GitHubError('supply exactly one of files or from_job')
            if 'from_job' in req:
                req = dict(req)
                tested = self.tested_commit_candidate(req)
                req['files'] = tested['files']
                req['base_ref'] = tested['base_sha']
            self.github.validate_commit(req['repo'], req['branch'], req.get('base_ref'), req['files'], req['message'])
            if 'create_branch' in req and not isinstance(req['create_branch'], bool):
                raise GitHubError('create_branch must be a boolean')
            write, method, path = True, 'POST', f"/repos/{req['repo']}/git/commits"
        else:
            write, method, path = False, 'GET', '/user'
        self.admit_transition(task_id, 'github_write' if write else 'github_read')
        cap = self.github_write_cap()
        used = self.db.execute('SELECT writes FROM github_write_budgets WHERE task_id=?', (task_id,)).fetchone()
        used = used['writes'] if used else 0
        if write:
            if not self.write_authority(req):
                raise GitHubError('GitHub writes require an allowlisted trusted requester')
            if used >= cap:
                raise BrokerRejection('limit: GitHub write cap reached for this task')
            # Reserve before sending: a lost response still spends the slot.
            used += 1
            self.db.execute('INSERT INTO github_write_budgets VALUES (?,?,?) ON CONFLICT(task_id) '
                            'DO UPDATE SET writes=excluded.writes,updated=excluded.updated', (task_id, used, time.time()))
        self.db.commit()
        def audit(http_method, http_path, status, request_id, digest):
            self.db.execute('INSERT INTO github_requests (created,task_id,requester,channel,action,method,path,'
                            'status,request_id,body_sha256) VALUES (?,?,?,?,?,?,?,?,?,?)',
                            (time.time(), task_id, requester, req['channel'], action, http_method,
                             http_path[:512], status, request_id, digest))
        try:
            if action == 'github_whoami':
                result = self.github.whoami(audit=audit) | {
                    'requester': requester, 'requester_can_write': self.write_authority(req),
                    'write_cap': cap, 'writes_used': used}
            elif action == 'github_api':
                result = self.github.api(req['method'], req['path'], req.get('query'), req.get('body'), audit=audit)
            elif action == 'github_read':
                result = self.github.read(req['repo'], req['ref'], req['path'], audit=audit)
            else:
                if tested and tested['explicit_repo']:
                    metadata = self.github.api('GET', '/repos/' + req['repo'], audit=audit)
                    default_branch = metadata.get('data', {}).get('default_branch')
                    if not isinstance(default_branch, str) or req['branch'] == default_branch:
                        raise GitHubError('from_job cannot write the default branch; create a new branch and open a PR')
                result = self.github.commit_files(req['repo'], req['branch'], req.get('base_ref'), req['files'],
                                                  req['message'], req.get('create_branch', True), audit=audit,
                                                  **({'expected_parent': tested['base_sha'], 'require_new_branch': tested['require_new_branch'], 'expected_exists': tested['expected_exists']} if tested else {}))
                result['tested'] = tested is not None
                if tested:
                    result.update({k: tested[k] for k in ('job_id', 'test_argv', 'test_summary')})
        except GitHubHTTPError as exc:
            result = exc.receipt() | {'write': write}
        except GitHubTransportError as exc:
            uncertain = write and (action == 'github_api' or getattr(exc, 'ref_write', False))
            result = {'ok': False, 'write': write, 'status': exc.status, 'method': exc.method, 'path': exc.path,
                      'request_id': exc.request_id}
            if uncertain:
                # Never retried, never a pending blocker: the model verifies.
                result |= {'outcome_uncertain': True, 'retried': False,
                           'instruction': 'The write may or may not have been applied. Do not repeat it; '
                                          'verify the resulting state with GET requests first.'}
            else:
                result |= {'error': 'github_unavailable',
                           'instruction': 'No branch or resource was changed by this failure; '
                                          'a later retry is safe.' if write else 'GitHub read failed; retry later.'}
        finally:
            self.prune_audit()
            self.db.commit()
        if write:
            result['writes_remaining'] = max(cap - used, 0)
        return self.github.redact(result)

    def handle(self, req, _diagnostic=False):
        try:
            return self._handle(req, _diagnostic=_diagnostic)
        except Exception as exc:
            exc.rejection = self.record_rejection(req, exc)
            raise

    def _handle(self, req, _diagnostic=False, _saved_snapshot=False):
        if not isinstance(req, dict):
            raise BrokerRejection('object required')
        action = req.get('action')
        # write_authority is the runtime's statement about the turn, never a tool argument.
        allowed = {'action', 'scope', 'requester', 'channel', 'network', 'write_authority'}
        fields = {'run': {'files','argv','title'}, 'publish': {'id'},
                  'repo_read': set(),
                  'repo_run': {'snapshot_id','changes','delete','argv','title'},
                  'repo_inspect': {'id'}, 'job_inspect': {'id'},
                  'repo_repair': {'id','changes','delete','argv','title'},
                  'repo_diagnose': {'id','argv','title'},
                  'github_whoami': set(), 'github_api': {'method','path'},
                  'github_read': {'repo','ref','path'},
                  'github_commit_files': {'repo','branch','message'}}
        fields['reference'] = {'key'}
        fields['task_status'] = {'phase', 'reason'}
        fields['task_progress'] = set()
        fields['task_checkpoint'] = {'requester', 'phase', 'reason'}
        optional_fields = {'task_status': {'deadline', 'model_iterations'}, 'task_checkpoint': {'deadline'},
                           'repo_read': {'repo','ref','path','branch','project'}}
        fields['checkpoint_status'] = {'checkpoint_id', 'requester'}
        fields['task_resume'] = {'checkpoint_id', 'requester'}
        optional_fields['task_resume'] = {'deadline'}
        optional_fields['github_api'] = {'query','body'}
        optional_fields['github_commit_files'] = {'base_ref','create_branch','files','from_job'}
        allowed |= fields.get(action, set()) | optional_fields.get(action, set())
        if (action not in fields or not {'action', 'scope', 'requester', 'channel', 'network'} <= set(req)
              or not fields[action] <= set(req) or set(req) - allowed
              or not isinstance(req.get('write_authority', False), bool)):
            raise BrokerRejection('invalid action or fields')
        if req['channel'] not in ('#ai', '#mateu-test') or req['network'] != 'irc.perl.org':
            raise BrokerRejection('workbench is restricted to irc.perl.org #ai or #mateu-test')
        scope = req['scope']
        if not isinstance(scope, str) or not re.fullmatch(r'[a-f0-9]{64}', scope):
            raise BrokerRejection('invalid turn scope')
        requester = req['requester']
        if not isinstance(requester, str) or not REQUESTER_IDENTITY.fullmatch(requester):
            raise BrokerRejection('invalid requester identity')
        self.db.execute('INSERT INTO dispatches (created,scope,requester,channel,network,action) VALUES (?,?,?,?,?,?)',
                        (time.time(), scope, requester, req['channel'], req['network'], action))
        # Every operation in an admitted task observes the same durable
        # deadline/terminal state before dispatch. Read/status-like operations
        # spend nothing and remain available for truthful recovery inspection.
        binding = self.task_binding(scope)
        if self.db.execute('SELECT 1 FROM task_phase_budgets WHERE task_id=?', (binding['task_id'],)).fetchone():
            self.admit_transition(binding['task_id'], 'status')
        if action in ('task_checkpoint', 'checkpoint_status', 'task_resume'):
            requester = req['requester']
            if not isinstance(requester, str) or not REQUESTER_IDENTITY.fullmatch(requester):
                raise BrokerRejection('invalid requester identity')
            if action != 'task_checkpoint':
                checkpoint_id = req['checkpoint_id']
                if not isinstance(checkpoint_id, str) or not re.fullmatch(r'[a-f0-9]{32}', checkpoint_id):
                    raise BrokerRejection('invalid checkpoint id')
                checkpoint = self.db.execute('SELECT * FROM task_checkpoints WHERE id=?', (checkpoint_id,)).fetchone()
                if (not checkpoint or checkpoint['requester'] != requester or checkpoint['channel'] != req['channel']
                        or checkpoint['network'] != req['network']):
                    raise BrokerRejection('checkpoint not found for this requester')
                if action == 'checkpoint_status':
                    return self.checkpoint_summary(checkpoint)
                # A resume always derives authority from this new envelope. Old
                # old envelopes are not accepted, and an ambiguous public write is an
                # absorbing terminal state until an operator reconciles it.
                if req['scope'] == checkpoint['scope']:
                    raise BrokerRejection('resume requires a fresh task scope')
                if self.task_budget_status(checkpoint['task_id'])['terminal_reason'] == 'publication_uncertain':
                    raise BrokerRejection('publication outcome requires operator reconciliation')
                if (any(job['state'] in ('publishing', 'uncertain') for job in self.task_job_rows(checkpoint['task_id']))
                        or self.pending_pull_request(checkpoint['task_id'])):
                    raise BrokerRejection('publication outcome requires operator reconciliation')
                existing = self.db.execute('SELECT * FROM task_scopes WHERE scope=?', (req['scope'],)).fetchone()
                if existing:
                    raise BrokerRejection('fresh task scope is already bound')
                now = time.time()
                deadline = req.get('deadline')
                if deadline is not None and (not isinstance(deadline, (int, float)) or not now < deadline <= now + 3600):
                    raise BrokerRejection('invalid resume deadline')
                if deadline is not None:
                    # A resume has fresh human authority and a new bounded
                    # runtime lifetime, but preserves task-wide spend counters.
                    self.db.execute('UPDATE task_phase_budgets SET deadline=?,phase=?,terminal_reason=NULL,updated=? WHERE task_id=?',
                                    (deadline, 'started', now, checkpoint['task_id']))
                self.db.execute('INSERT INTO task_scopes VALUES (?,?,?,?,?,?)',
                                (req['scope'], checkpoint['task_id'], requester, req['channel'], req['network'], now))
                self.db.commit()
                return self.checkpoint_summary(checkpoint) | {'resumed_scope': req['scope']}
            if (req['phase'] not in ('started', 'stopped', 'reported') or req['reason'] not in
                    ('admitted', 'deadline', 'iteration_limit', 'runtime_error', 'no_report',
                     'final_report', 'execution_limit')):
                raise BrokerRejection('invalid task status')
            binding = self.task_binding(scope)
            if 'requester' in binding.keys() and (binding['requester'] != requester or binding['channel'] != req['channel']
                                                   or binding['network'] != req['network']):
                raise BrokerRejection('task identity mismatch')
            now = time.time()
            deadline = req.get('deadline')
            if deadline is not None and (not isinstance(deadline, (int, float)) or deadline > now + 3600):
                raise BrokerRejection('invalid task deadline')
            terminal = req['phase'] == 'reported' and req['reason'] == 'final_report'
            self.admit_transition(binding['task_id'], 'terminal_report' if terminal else 'checkpoint', now,
                                  deadline=deadline, terminal_reason=req['reason'] if terminal else None)
            self.db.execute('INSERT OR IGNORE INTO task_scopes VALUES (?,?,?,?,?,?)',
                            (scope, binding['task_id'], requester, req['channel'], req['network'], now))
            parent = self.db.execute('SELECT id FROM task_checkpoints WHERE task_id=? ORDER BY created DESC,id DESC LIMIT 1',
                                     (binding['task_id'],)).fetchone()
            checkpoint = uuid.uuid4().hex
            self.db.execute('INSERT INTO task_checkpoints VALUES (?,?,?,?,?,?,?,?,?,?)',
                            (checkpoint, binding['task_id'], parent['id'] if parent else None, scope, requester,
                             req['channel'], req['network'], now, req['phase'], req['reason']))
            self.prune_audit()
            self.db.commit()
            row = self.db.execute('SELECT * FROM task_checkpoints WHERE id=?', (checkpoint,)).fetchone()
            return self.checkpoint_summary(row)
        if action == 'task_progress':
            budget = self.admit_transition(self.task_binding(scope)['task_id'], 'progress')
            self.db.commit()
            return {'budget': budget}
        if action == 'task_status':
            if (req['phase'] not in ('started', 'stopped', 'reported') or req['reason'] not in
                    ('admitted', 'deadline', 'iteration_limit', 'runtime_error', 'no_report',
                     'final_report', 'execution_limit')):
                raise BrokerRejection('invalid task status')
            old = self.db.execute('SELECT channel FROM task_status WHERE scope=?', (scope,)).fetchone()
            if old and old['channel'] != req['channel']:
                raise BrokerRejection('task channel mismatch')
            now = time.time()
            deadline = req.get('deadline')
            if deadline is not None and (not isinstance(deadline, (int, float)) or deadline > now + 3600):
                raise BrokerRejection('invalid task deadline')
            # A final answer or no-report fallback spends the independent
            # terminal direct-report reservation; status-only stop markers
            # remain recoverable and do not poison a later admitted execution.
            terminal = (req['phase'] == 'reported' and req['reason'] == 'final_report') or req['reason'] == 'no_report'
            model_iterations = req.get('model_iterations')
            budget = self.admit_transition(self.task_binding(scope)['task_id'],
                                           'terminal_report' if terminal else 'status', now,
                                           deadline=deadline, terminal_reason=req['reason'] if terminal else None,
                                           model_iterations=model_iterations)
            self.db.execute('INSERT INTO task_status VALUES (?,?,?,?,?,?,?) '
                            'ON CONFLICT(scope) DO UPDATE SET updated=excluded.updated, '
                            'phase=excluded.phase,reason=excluded.reason',
                            (scope, req['channel'], req['network'], now, now, req['phase'], req['reason']))
            self.prune_audit()
            self.db.commit()
            # No audit/read tool is exposed to the model. Return only broker-owned
            # task facts and actual job metadata.
            return {'jobs': [{'id': row['id'], 'state': row['state']} for row in
                             self.task_job_rows(self.task_binding(scope)['task_id'])], 'budget': budget}
        if action in GITHUB_ACTIONS:
            return self.github_action(req)
        if action == 'reference':
            return self.references.read(req['key'])
        if action == 'job_inspect':
            job_id = req['id']
            if not isinstance(job_id, str) or not re.fullmatch(r'[a-f0-9]{32}', job_id):
                raise BrokerRejection('invalid job id')
            job = self.load_job(req, job_id, 'saved job not found in this request')
            return self.result(job) | {'files': json.loads(job['files'])}
        if action in ('repo_inspect', 'repo_repair', 'repo_diagnose'):
            job_id = req['id']
            if not isinstance(job_id, str) or not re.fullmatch(r'[a-f0-9]{32}', job_id):
                raise BrokerRejection('invalid job id')
            job = self.load_job(req, job_id, 'repository job not found in this request')
            dest = self.db.execute('SELECT destination FROM repo_jobs WHERE id=?', (job_id,)).fetchone()
            if not job or not dest:
                raise BrokerRejection('repository job not found in this request')
            destination = json.loads(dest['destination'])
            if action == 'repo_inspect':
                return self.result(job) | {'files': json.loads(job['files']), 'destination': destination}
            if job['state'] not in ('passed', 'failed'):
                raise BrokerRejection('only an unsubmitted completed job can be repaired')
            if destination.get('diagnostic_only'):
                raise BrokerRejection('use the original repository test job, not a diagnostic')
            if action == 'repo_diagnose':
                # Same exact source, different diagnostic argv. This job can NEVER
                # publish, even if its command exits zero.
                source = self.load_snapshot(req, destination['snapshot_id'], require_active=False)
                changes, deleted = self.candidate_delta(source['files'], json.loads(job['files']))
                return Broker._handle(self, {k: req[k] for k in ('scope','requester','channel','network','argv','title')}
                                     | {'action':'repo_run', 'snapshot_id':source['snapshot_id'],
                                        'changes':changes, 'delete':deleted},
                                     _diagnostic=True, _saved_snapshot=True)
            files = self.materialize_files(json.loads(job['files']), req['changes'], req['delete'])
            source = self.load_snapshot(req, destination['snapshot_id'], require_active=False)
            changes, deleted = self.candidate_delta(source['files'], files)
            # Re-enter the ordinary run path through the same snapshot materializer.
            return self._handle({k: req[k] for k in ('scope','requester','channel','network','argv','title')}
                               | {'action': 'repo_run', 'snapshot_id': source['snapshot_id'],
                                  'changes': changes, 'delete': deleted}, _saved_snapshot=True)
        destination = None
        policy = None
        if action == 'repo_read':
            if 'repo' not in req:
                if 'ref' in req or 'path' in req:
                    raise BrokerRejection('ref/path require repo')
                validate_source(req.get('branch'), req.get('project'))
            return self.create_snapshot(req)
        if action == 'repo_run':
            snapshot = self.load_snapshot(req, req['snapshot_id'], require_active=not _saved_snapshot)
            current = (self.repository.snapshot(repo=snapshot['repository'], ref=snapshot['branch'], path=snapshot['path'])
                       if snapshot.get('explicit_repo') else self.repository.snapshot(snapshot['branch'], snapshot['project']))
            if any(current[key] != snapshot[key] for key in ('base_sha', 'tree_sha', 'exists', 'files')):
                raise BrokerRejection('branch changed; read project and retest against the new base')
            files = self.materialize_files(snapshot['files'], req['changes'], req['delete'])
            candidate_changes, candidate_deleted = self.candidate_delta(snapshot['files'], files)
            destination = {k: snapshot[k] for k in ('branch','project','base_sha','tree_sha','exists','snapshot_id')}
            destination['candidate_material'] = bool(candidate_changes or candidate_deleted)
            if self.verification is not None:
                policy = self.verification.policy(snapshot)
                destination['verification_policy'] = self.verification.identity(policy)
            if _diagnostic:
                destination['diagnostic_only'] = True
        if action in ('run', 'repo_run'):
            files, argv = validate({'files': files if action == 'repo_run' else req['files'], 'argv': req['argv']},
                                   max_input_bytes=MAX_INPUT_BYTES if action == 'repo_run' else MAX_GIST_INPUT_BYTES)
            # Gists use flat filenames. No extraction, generated paths, symlinks,
            # stdout-as-files, or host file reads are part of publishing.
            project_total = None
            if action == 'repo_run':
                validate_files(files)
                project_total = sum(len(v.encode('utf-8')) for v in files.values())
                if policy is not None and not _diagnostic:
                    self.verification.prepare(snapshot, files)
            elif any(not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,99}', n)
                   or '\x00' in v for n, v in files.items()):
                raise BrokerRejection('use flat ASCII filenames and text without NUL')
            title = req['title']
            if not isinstance(title, str) or not 1 <= len(title) <= 200 or any(ord(c) < 32 for c in title):
                raise BrokerRejection('invalid title')
            digest = hashlib.sha256(json.dumps([files, argv, title, destination], sort_keys=True).encode()).hexdigest()
            old = self.db.execute('SELECT * FROM jobs WHERE scope=? AND digest=?', (scope, digest)).fetchone()
            if old:
                # Replaying a material passed request is an explicit retest
                # selection, not stale history: restore its durable candidate
                # position so direct publication cannot select later files.
                if action == 'repo_run' and old['state'] == 'passed' and destination is not None:
                    self.remember_repository_candidate(req, old['id'], destination)
                if not _diagnostic:
                    verdict = self.execution_verdict(old)
                    if verdict:
                        self.remember_task_execution_selection(req, old['id'], verdict)
                self.db.commit()
                return self.result(old)
            task_id = self.task_binding(scope)['task_id']
            # The final shared execution belongs to a trusted complete repository
            # verification. Diagnostics and standalone code runs cannot consume it.
            trusted_verification = action == 'repo_run' and policy is not None and not _diagnostic
            if (self.verification is not None and not trusted_verification
                    and self.task_attempt_count(task_id) >= self.max_attempts() - 1):
                raise BrokerRejection('last execution reserved for trusted project verification')
            now = time.time()
            # Retain a bounded journal; ambiguous submissions remain for manual reconciliation.
            # Retain checkpointed bundles as well as uncertain publications.
            self.prune_jobs(now)
            count = self.db.execute('SELECT COUNT(*) FROM jobs WHERE created>?', (now - 3600,)).fetchone()[0]
            if count >= 30:
                raise BrokerRejection('global limit: 30 sandbox runs per hour')
            self.admit_transition(task_id, 'sandbox', now)
            job_id = uuid.uuid4().hex
            self.db.execute('INSERT INTO jobs VALUES (?,?,?,?,?,?,?,?,?)',
                            (job_id, scope, digest, now, json.dumps(files), title, '{}', 'running', None))
            # D7: a repo_run/repo_repair project at >=80% of MAX_INPUT_BYTES
            # logs one warning per job; below that threshold logs nothing.
            if project_total is not None and project_total * 5 >= MAX_INPUT_BYTES * 4:
                log_limit('project_near_limit', action, job_id, scope, req['channel'],
                          project_total, MAX_INPUT_BYTES, 'bytes')
            self.consume_task_attempt(task_id, now)
            self.resource_checkpoint('job', job_id, req, 'running', now)
            if destination:
                self.db.execute('INSERT INTO repo_jobs VALUES (?,?)', (job_id, json.dumps(destination)))
            self.db.execute('DELETE FROM repo_jobs WHERE id NOT IN (SELECT id FROM jobs)')
            self.db.commit()
            try:
                if policy is not None and not _diagnostic:
                    result = self.verify_execute({'files': files, 'argv': policy['argv']}, policy['checks'])
                    result['requested_argv'] = argv
                    result['verification'] = {'policy_sha256': self.verification.identity(policy),
                                              'argv': policy['argv'], 'kind': 'trusted_checks'}
                else:
                    result = self.execute({'files': files, 'argv': argv})
            except Exception as exc:
                result = {'reason': 'runner_error', 'exit_code': None, 'output': ''}
                log_runner_error(action, job_id, scope, req['channel'], exc)
            # D6: the runner's labeled kills (D1) and output cutoff are
            # sandbox-stopped jobs, not code failures; log one line each.
            if result.get('reason') in ('time_limit', 'memory_limit', 'output_limit'):
                limit, unit = {'time_limit': (TIME_LIMIT_SECONDS, 's'), 'memory_limit': (MEMORY_LIMIT_BYTES, 'bytes'),
                              'output_limit': (MAX_OUTPUT_BYTES, 'bytes')}[result['reason']]
                value = result.get('elapsed_seconds') if result['reason'] == 'time_limit' else None
                log_limit(result['reason'], action, job_id, scope, req['channel'], value, limit, unit)
            result['argv'] = policy['argv'] if policy is not None and not _diagnostic else argv
            if action == 'repo_run' and policy is None:
                result['verification'] = {'kind': 'command_only_unverified'}
            state = 'passed' if result.get('reason') == 'exited' and result.get('exit_code') == 0 else 'failed'
            if _diagnostic:
                result['verification'] = {'kind': 'diagnostic_only'}
            # Logs are data, not publisher instructions. Never publish logs implicitly.
            output = result.get('output', '')
            result['output_truncated'] = len(output) > 8192
            result['output'] = output if len(output) <= 8192 else output[:4096] + '\n[output excerpted]\n' + output[-4096:]
            self.db.execute('UPDATE jobs SET result=?,state=? WHERE id=?', (json.dumps(result), state, job_id))
            if action == 'repo_run' and state == 'passed' and destination is not None:
                self.remember_repository_candidate(req, job_id, destination)
            if not _diagnostic:
                self.remember_task_execution_selection(req, job_id, state)
            self.resource_checkpoint('job', job_id, req, state)
            self.db.commit()
            return self.result(self.db.execute('SELECT * FROM jobs WHERE id=?', (job_id,)).fetchone())
        job_id = req['id']
        if not isinstance(job_id, str) or not re.fullmatch(r'[a-f0-9]{32}', job_id):
            raise BrokerRejection('invalid job id')
        job = self.load_job(req, job_id)
        job_id = job['id']
        repo_job = self.db.execute('SELECT destination FROM repo_jobs WHERE id=?', (job_id,)).fetchone()
        if repo_job:
            raise BrokerRejection('job publication destination does not match tool')
        job_task_id = self.task_binding(job['scope'])['task_id']
        if any(row['state'] in ('publishing', 'uncertain') for row in
               self.task_job_rows(job_task_id)):
            raise BrokerRejection('publication outcome requires operator reconciliation')
        if job['state'] == 'published':
            return self.result(job)
        if job['state'] != 'passed' or (not repo_job and job['created'] < time.time() - 900):
            raise BrokerRejection('only a successful, recent, unsubmitted job can be published')
        if not self.token.is_file():
            raise BrokerRejection('Burt gist credential is not installed; ask the operator')
        if self.token.stat().st_mode & 0o077:
            raise BrokerRejection('gist credential must have mode 600')
        # Check rate budget before crossing the irreversible network boundary.
        if self.publication_attempt_count() >= 10:
            raise BrokerRejection('global limit: 10 gist submissions per day')
        task_id = self.task_binding(scope)['task_id']
        self.admit_transition(task_id, 'public_write', limit_message='limit: one gist submission per IRC request')
        self.consume_task_publication(task_id, time.time())
        self.record_publication_attempt(job_id)
        self.db.execute("UPDATE jobs SET state='publishing' WHERE id=?", (job_id,))
        self.resource_checkpoint('publication', job_id, req, 'publishing')
        self.db.commit()
        payload = {'description': job['title'], 'public': True,
                   'files': {n: {'content': c} for n, c in json.loads(job['files']).items()}}
        try:
            url = self.post_gist(payload)
        except Exception:
            # A lost response may mean GitHub created the gist. Never blindly retry.
            self.db.execute("UPDATE jobs SET state='uncertain' WHERE id=?", (job_id,))
            self.admit_transition(self.task_binding(scope)['task_id'], 'terminal', terminal_reason='publication_uncertain')
            self.resource_checkpoint('publication', job_id, req, 'uncertain')
            self.db.commit()
            raise BrokerRejection('gist submission failed or response was lost; operator reconciliation required; do not retry') from None
        self.db.execute("UPDATE jobs SET state='published',url=? WHERE id=?", (url, job_id))
        self.resource_checkpoint('publication', job_id, req, 'published')
        self.db.commit()
        return self.result(self.db.execute('SELECT * FROM jobs WHERE id=?', (job_id,)).fetchone())

    def post_gist(self, payload):
        # No caller-supplied URL, credential, proxy, redirect or GitHub identity.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        headers = {'Authorization': 'Bearer ' + self.token.read_text().strip(),
                   'Accept': 'application/vnd.github+json', 'User-Agent': 'burt-workbench',
                   'Content-Type': 'application/json'}
        with opener.open(urllib.request.Request('https://api.github.com/user', headers=headers), timeout=10) as response:
            identity = json.loads(response.read(100000))
        if identity.get('login') != 'burt-agent':
            raise BrokerRejection('gist credential is not owned by burt-agent')
        request = urllib.request.Request('https://api.github.com/gists',
                                         data=json.dumps(payload).encode(), headers=headers)
        with opener.open(request, timeout=15) as response:
            data = json.loads(response.read(300000))
        url = data.get('html_url', '')
        if data.get('owner', {}).get('login') != 'burt-agent' or not re.fullmatch(r'https://gist\.github\.com/burt-agent/[a-f0-9]+', url):
            raise BrokerRejection('unexpected gist owner or URL')
        return url

    def result(self, job):
        verdict = self.execution_verdict(job)
        return {'id': job['id'], 'state': job['state'], 'execution_state': verdict,
                'result': json.loads(job['result']), 'url': job['url'], 'files': list(json.loads(job['files'])),
                'attempts_remaining': max(0, self.max_attempts() - self.task_attempt_count(
                    self.task_binding(job['scope'])['task_id']))}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(5)
        raw, req, dispatched = b'', None, False
        try:
            raw = self.rfile.readline(MAX_REQUEST + 1)
            if len(raw) > MAX_REQUEST or not raw.endswith(b'\n'):
                raise BrokerRejection('oversized or unterminated request')
            req = json.loads(raw)
            dispatched = True
            result = self.server.broker.handle(req)
        except (ValueError, TypeError, KeyError) as exc:
            result = getattr(exc, 'rejection', None)
            if result is None:
                result = self.server.broker.record_rejection(req, exc, raw=raw)
        except Exception as exc:
            result = getattr(exc, 'rejection', None)
            if result is None:
                result = self.server.broker.record_rejection(req, exc, raw=raw)
        try:
            self.wfile.write(json.dumps(result).encode() + b'\n')
        except (BrokenPipeError, TimeoutError):
            pass


def main():
    os.umask(0o077)
    BASE.mkdir(parents=True, exist_ok=True)
    ipc = BASE / 'ipc'
    ipc.mkdir(mode=0o700, exist_ok=True)
    path = ipc / 'broker.sock'
    if path.exists():
        path.unlink()
    # Serialized, bounded jobs: at most one execution or publication at a time.
    with socketserver.UnixStreamServer(str(path), Handler) as server:
        policy_path = os.environ.get('BURT_VERIFICATION_POLICY')
        server.broker = Broker(verification=Verification.load(policy_path) if policy_path else None)
        os.chmod(path, 0o600)
        server.serve_forever()


if __name__ == '__main__':
    main()
