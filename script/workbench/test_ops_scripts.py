"""The rollout tools under script/ops agree about the policy hash in the ledger."""
import hashlib
import importlib.util
import json
import subprocess
from pathlib import Path
import tempfile
import unittest

OPS = Path(__file__).resolve().parent.parent / 'ops'


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_').replace('.', '_'), OPS / name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class OpsScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.policy = root / 'dictionary.json'
        self.policy.write_text('{"policy": 1}')
        self.ledger = root / 'deployment.json'
        self.ledger.write_text(json.dumps({'active_runtime': {
            'policy': str(self.policy), 'policy_sha256': hashlib.sha256(self.policy.read_bytes()).hexdigest(),
            'commit': 'old'}, 'kept': [1]}, indent=2) + '\n')
        self.deploy = load('deploy.py')
        self.deploy.LEDGER = self.ledger
        self.renew = load('renew-policy.py')

    def record(self):
        self.deploy.record('a' * 40, Path('/release'), Path('/backup'), 'connected', None)

    def test_renewal_records_the_hash_deploy_checks(self):
        self.record()
        self.policy.write_text('{"policy": 2}')
        with self.assertRaisesRegex(AssertionError, 'policy changed outside rollout'):
            self.record()
        previous, new = self.renew.record_policy_hash(self.ledger, self.policy)
        self.assertNotEqual(previous, new)
        self.assertEqual(new, hashlib.sha256(self.policy.read_bytes()).hexdigest())
        self.record()
        ledger = json.loads(self.ledger.read_text())
        self.assertEqual(ledger['active_runtime']['policy_sha256'], new)
        self.assertEqual(ledger['active_runtime']['commit'], 'a' * 40)
        self.assertEqual(ledger['kept'], [1])
        self.assertEqual(self.ledger.stat().st_mode & 0o777, 0o600)
        self.assertEqual(sorted(p.name for p in self.ledger.parent.iterdir()), ['deployment.json', 'dictionary.json'])

    def test_renewal_refuses_a_ledger_for_another_policy(self):
        with self.assertRaisesRegex(AssertionError, 'different policy path'):
            self.renew.record_policy_hash(self.ledger, self.policy.with_name('other.json'))

    def test_bot_only_tool_compiles(self):
        compile((OPS / 'deploy-burt-bot-release.py').read_text(), 'deploy-burt-bot-release.py', 'exec')

    def test_bot_only_tool_lets_only_workbench_unit_tests_through(self):
        blocking = load('deploy-burt-bot-release.py').blocking_workbench_paths
        self.assertEqual(blocking(['script/workbench/test_ops_scripts.py']), [])
        refused = ['script/workbench/broker.py', 'script/workbench/research/test_x.py',
                   'script/workbench/workbench_test_support.py', 'script/workbench/model-smoke.pl',
                   'script/workbench/test_ops_scripts.py.orig', 'script/workbench/test_dir/x.py',
                   'script/workbench']
        self.assertEqual(blocking(['script/workbench/test_broker.py'] + refused), refused)


    def test_bot_only_tool_sees_renamed_and_oddly_named_workbench_files(self):
        tool = load('deploy-burt-bot-release.py')
        repo = Path(self.tmp.name) / 'repo'
        wb = repo / 'script/workbench'
        wb.mkdir(parents=True)
        git = lambda *a: subprocess.run(['git', '-C', str(repo), *a], check=True, capture_output=True)
        git('init', '-q')
        git('config', 'user.email', 't@example.test')
        git('config', 'user.name', 't')
        (wb / 'model-smoke.pl').write_text('print "smoke";\n' * 20)
        git('add', '-A')
        git('commit', '-qm', 'one')
        old = git('rev-parse', 'HEAD').stdout.decode().strip()
        git('mv', 'script/workbench/model-smoke.pl', 'script/workbench/test_smoke.py')
        (wb / 'odd\tname.pl').write_text('1;\n')
        (wb / 'test_trailing.py ').write_text('pass\n')
        git('add', '-A')
        git('commit', '-qm', 'two')
        new = git('rev-parse', 'HEAD').stdout.decode().strip()
        self.assertEqual(sorted(tool.blocking_workbench_paths(tool.workbench_changes(repo, old, new))),
                         ['script/workbench/model-smoke.pl', 'script/workbench/odd\tname.pl',
                          'script/workbench/test_trailing.py '])

if __name__ == '__main__':
    unittest.main()
