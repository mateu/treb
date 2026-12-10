"""The rollout tools under script/ops agree about the policy hash in the ledger."""
import hashlib
import importlib.util
import json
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


if __name__ == '__main__':
    unittest.main()
