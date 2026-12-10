# Bot launch scripts

## Canonical launchers
- `run-treb.sh` — start Treb normally
- `run-burt.sh` — start Burt normally
- `run-astrid.sh` — start Astrid normally
- `run-critic.sh` — start Critic normally

All four source `connect-stagger.sh` first. The bots share one IP, and
irc.perl.org (ircd-hybrid 7.2.3) refuses a connection within ~10s of the
previous attempt from that IP (`ERROR :Trying to reconnect too fast.`), so
launches queue behind a lock in `log/connect-slot/` and start
`IRC_CONNECT_GAP` seconds apart (default 15; 0 disables).

## Optional sandbox launchers
- `run-treb-sandbox.sh` — start Treb via the persistent user `treb-sandbox.service`
- `run-burt-sandbox.sh` — start Burt via the persistent user `burt-sandbox.service`
- `run-astrid-sandbox.sh` — start Astrid via the persistent user `astrid-sandbox.service`
- `run-critic-sandbox.sh` — start Critic via the persistent user `critic-sandbox.service`

## Helper env wrappers
- `with-treb-env.sh <cmd>` — run an arbitrary command with Treb's environment loaded
- `with-burt-env.sh <cmd>` — run an arbitrary command with Burt's environment loaded
- `with-astrid-env.sh <cmd>` — run an arbitrary command with Astrid's environment loaded
- `with-critic-env.sh <cmd>` — run an arbitrary command with Critic's environment loaded

## Burt rollout tools (`ops/`)
These run on the host that runs Burt and assume its layout: releases, backups and the
`deployment.json` ledger in `~/.local/share/burt-irc`, the broker in
`~/.local/share/burt-workbench`, and this repository at `~/dev/treb`. This directory is the
source; the host runs installed copies, so copy a changed file to the host after it merges.
- `ops/deploy.py <sha>` — full rollout of a merged commit: stages a release, backs up, installs the broker modules, restarts the broker and the bot, health-checks, and rolls back by itself on failure. Installed as `~/.local/share/burt-irc/deploy.py`. It does not install `github.py`; copy that by hand when it changed.
- `ops/deploy-burt-bot-release.py --sha <sha>` — bot-only release for changes outside `script/workbench/` (its top-level `test_*.py` unit tests excepted); restarts only the bot.
- `ops/renew-policy.py <audited-policy.json>` — replaces the verification policy, keeps the old one in `history/`, restarts both services, and records the new policy hash in the ledger, which `deploy.py` compares before it records a rollout. Installed as `~/.local/share/burt-irc/renew-policy.py`.

## Unicode data
- `update-unicode-additions --version X.Y.Z` — regenerate `lib/Bot/Runtime/UnicodeLookup/Additions.pm`, the characters added to Unicode after Perl's own tables that `unicode_lookup` falls back to, from that release of the Unicode Character Database. Run it after each new Unicode release (usually September); `--ucd-dir DIR` uses files already downloaded.

## Quick examples
- Run the primary live theater regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=theater-grand-bordeaux script/run-local-irc-harness.sh`
- Run the backup live theater regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=theater-graslin-nantes script/run-local-irc-harness.sh`
- Run the Marseille theater scenario when you specifically want to probe timing/interleaving behavior (graph data exists, but this case remains operationally flaky):
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=theater-opera-marseille script/run-local-irc-harness.sh`
- Run the primary live museum regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=museum-orsay script/run-local-irc-harness.sh`
- Run the backup live museum regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=museum-bourse-commerce script/run-local-irc-harness.sh`
- Run the Vieille Charité museum scenario when you specifically want to observe DB-miss-then-fallback behavior (interesting, but not as clean as Orsay or Bourse):
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=museum-vieille-charite script/run-local-irc-harness.sh`
- Run the primary live cinema regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=cinema-cineum-cannes script/run-local-irc-harness.sh`
- Run the backup live cinema regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=cinema-grand-rex script/run-local-irc-harness.sh`
  - Note: this case can be timing-sensitive (occasionally Treb answers only the follow-up `time:`); keep as backup.
- Run the primary live theme-park regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=themepark-ok-corral script/run-local-irc-harness.sh`
- Run the backup live theme-park regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=themepark-asterix script/run-local-irc-harness.sh`
  - Note: usually good, but has shown one miss in live runs; keep as backup.
- Run the legacy live Wikidata/Jena Marseille discovery scenario against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=wikidata-theaters-marseille script/run-local-irc-harness.sh`
- Run the primary live castle regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=castle-petite-malmaison script/run-local-irc-harness.sh`
- Run the backup live castle regression against Treb's real model:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=castle-petit-trianon script/run-local-irc-harness.sh`
- Run the Marseille castle scenario when you specifically want a legacy/flaky discovery probe rather than the stable regression path:
  - `IRC_HARNESS_MODE=real IRC_HARNESS_REAL_MODEL='kimi-k2.5:cloud' IRC_HARNESS_SCENARIO=wikidata-castle-marseille script/run-local-irc-harness.sh`
- Start a bot normally:
  - `script/run-treb.sh`
  - `script/run-burt.sh`
  - `script/run-astrid.sh`
- Start all three in one tmux session:
  - `script/tmux-agents.sh`
- Start a bot in sandbox mode:
  - `script/run-treb-sandbox.sh`
- Inspect a bot's effective environment:
  - `script/with-treb-env.sh env | rg 'IRC_|BOT_|MODEL|ENGINE'`
- Run a one-off command inside a bot's env:
  - `script/with-treb-env.sh perl -E 'say $ENV{IRC_NICKNAME}'`
- Run repo-safe syntax + test checks with the intended local::lib/bootstrap env:
  - `script/check-all.sh`
  - or individually: `script/with-burt-env.sh perl -c burt.pl`

## Current venue-graph status summary
- The `fuseki_sparql_query` tool is treb-only and off by default. It is registered only when the bot's profile slug is `treb` and `TREB_FUSEKI_ENABLED=1` is set; this work is deferred, so no env file or example sets it today.
- The cumulative `wgraph` bundle workflow is now live and reloadable into Fuseki.
- Generated venue data now includes both `rdf:type` (`a`) and `wdt:P31` class triples so loader verification and Treb's live MCP queries agree.
- Confirmed live online successes after the `wdt:P31` fix include:
  - castles: `castle-petite-malmaison`
  - theaters: `theater-grand-bordeaux`
  - museums: `museum-orsay`
  - cinemas: `cinema-cineum-cannes`
  - theme parks: `themepark-ok-corral` and `themepark-asterix`/Parc Astérix-style opening-date asks
- Known imperfection: `theater-graslin-nantes` still fails live and remains under investigation rather than being treated as a stable regression.

## Rule of thumb
Use `run-*.sh` as the default human-facing entrypoint.
Use `run-*-sandbox.sh` when you explicitly want the extra sandbox wrapper.
Use `with-*-env.sh` for debugging, inspection, or one-off commands.
Use `tmux-agents.sh` when you want one attachable session with Burt, Treb, and Astrid ready in separate panes.

## Dependency/bootstrap gotcha
Do not assume a bare shell reflects this repo's runnable Perl environment.
Treb/Burt/Astrid may rely on user-local Perl deps installed under `~/perl5` via `local::lib`, not globally installed system modules.
If a raw `perl`/`prove` command says something like `Can't locate Moose.pm`, first rerun through the repo wrapper:
- `script/with-burt-env.sh prove -lv t/...`
- `script/with-treb-env.sh perl -c treb.pl`
- `script/check-all.sh`
Treat the wrapper scripts as the canonical bootstrap path before concluding a dependency is missing.

## Burt boot persistence

Burt's sandbox is a persistent user service, installed on Clawd. It starts at
boot without an interactive login (hunter has linger enabled), restarts after
process exits with a 10-second delay, and preserves the original sandbox.
The existing `run-burt.sh` still loads Perl dependencies and `burt.env`.
The IRC library's Connector plugin retries lost/failed IRC connections.

`script/burt-sandbox.service` is fail-closed: its base `ExecStart` only prints a
refusal and exits 1. It only starts the real bot once
`script/burt-sandbox.service.d/80-workbench.conf.example` is installed as a
drop-in with `RELEASE` filled in (see the "Deployment record" section of
`note/BURT_WORKBENCH.md`). Install/update the unit and drop-in from this
checkout (expected at `~/dev/treb`):

```sh
mkdir -p ~/.config/systemd/user/burt-sandbox.service.d
install -m 644 script/burt-sandbox.service ~/.config/systemd/user/burt-sandbox.service
sed 's/RELEASE/<12-char-release-dir>/' script/burt-sandbox.service.d/80-workbench.conf.example \
  > ~/.config/systemd/user/burt-sandbox.service.d/80-workbench.conf
systemctl --user daemon-reload
systemctl --user enable --now burt-sandbox.service
```

When migrating from the old transient launcher, stop its service **before**
reloading and enabling the permanent unit. Enable user lingering if absent
(`loginctl enable-linger hunter`; may require administrator authorization).

```sh
script/run-burt-sandbox.sh                        # start; safe if already running
systemctl --user restart burt-sandbox.service     # restart after changes
systemctl --user stop burt-sandbox.service        # stop without automatic restart
systemctl --user status burt-sandbox.service
journalctl --user -u burt-sandbox.service -f       # replaces attached terminal output
systemctl --user disable --now burt-sandbox.service # stop and disable boot startup
```

Do not start `run-burt.sh` separately while this service is running.

## Treb, Astrid and Critic persistent services

`treb-sandbox.service`, `astrid-sandbox.service` and `critic-sandbox.service` are identical in shape to
Burt's unit (same sandbox properties, `Restart=always`, 10-second delay) and wrap
`run-treb.sh` / `run-astrid.sh` / `run-critic.sh`. The matching `run-*-sandbox.sh`
launchers now just start the unit. Install a bot's unit, then enable it only when you want
the bot on IRC and starting at boot:

```sh
install -m 644 script/treb-sandbox.service ~/.config/systemd/user/treb-sandbox.service   # or astrid/critic
systemctl --user daemon-reload
systemctl --user enable --now treb-sandbox.service                                       # or astrid/critic
```

Controls mirror Burt's (swap the name): `systemctl --user restart|stop|status
treb-sandbox.service`, `journalctl --user -u treb-sandbox.service -f`, and
`systemctl --user disable --now treb-sandbox.service`. Stop any transient
`<bot>-sandbox` unit started by the old launcher before enabling the permanent
one. Critic needs a `critic.env` first (copy `critic.env.example`); without it
the bot runs on defaults instead of `critic_bot`.
