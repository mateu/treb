"""Clawd: adopt only a separately audited exact public baseline, never auto-follow.

Usage: renew-policy.py <audited-policy.json>

Replaces the verification policy, keeps the old one in history/, restarts both
services and records the new policy hash in deployment.json, which deploy.py
compares before it records a rollout.
"""
import hashlib,json,os,shutil,subprocess,sys,time
from pathlib import Path
os.umask(0o077)
TARGET=Path.home()/'.local/share/burt-policies/dictionary.json'
LEDGER=Path.home()/'.local/share/burt-irc/deployment.json'


def record_policy_hash(ledger_path,target):
    """Set active_runtime.policy_sha256 to the policy file's hash; return (previous, new)."""
    ledger=json.loads(ledger_path.read_text());active=ledger['active_runtime']
    assert Path(active.get('policy',target))==target,'ledger records a different policy path'
    previous=active.get('policy_sha256');new=hashlib.sha256(target.read_bytes()).hexdigest()
    active['policy_sha256']=new
    temporary=ledger_path.with_suffix('.new');temporary.write_text(json.dumps(ledger,indent=2)+'\n')
    temporary.chmod(0o600);temporary.replace(ledger_path)
    return previous,new


def main():
    base=Path.home()/'.local/share/burt-workbench';sys.path.insert(0,str(base))
    from repository import Repository
    from verification import Verification
    source=Path(sys.argv[1]);gate=Verification.load(source)
    snapshot=Repository().snapshot('burt/dictionary','dictionary')
    gate.policy(snapshot)
    history=TARGET.parent/'history';history.mkdir(mode=0o700,exist_ok=True)
    shutil.copy2(TARGET,history/('dictionary-'+str(time.time_ns())+'.json'))
    # Burt Requires=broker: explicitly stop/start both canonical services. A broker
    # stop also stops Burt; starting just the broker does not start Burt again.
    subprocess.run(['systemctl','--user','stop','burt-sandbox.service'],check=True)
    subprocess.run(['systemctl','--user','stop','burt-workbench.service'],check=True)
    temporary=TARGET.with_suffix('.new');shutil.copyfile(source,temporary);temporary.chmod(0o600);temporary.replace(TARGET)
    try:
        # The policy is already replaced, so the ledger must follow it even if a start fails.
        previous,new=record_policy_hash(LEDGER,TARGET)
    finally:
        subprocess.run(['systemctl','--user','start','burt-workbench.service'],check=True)
        subprocess.run(['systemctl','--user','start','burt-sandbox.service'],check=True)
    print(json.dumps({'base_sha':snapshot['base_sha'],'policy_sha256':new,'previous_ledger_policy_sha256':previous,
                      'ledger_updated':True,'runtime_identity':gate.runtime,'bot_restarted':True,
                      'irc_presence_check_required':True}))


if __name__=='__main__':
    main()
