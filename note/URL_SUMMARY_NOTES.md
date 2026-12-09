# URL summary notes

## 2026-10-03 — no nested raid from summarize_url

Live hang on clawd: burt/treb froze after Ollama `/api/chat` returned when the
model called `summarize_url` for a gist URL. Root cause in-repo:
`Bot::Runtime::WebTools::summarize_url` called `$self->_raider->raid(...)`
while already inside an active raid/tool loop. That re-enters the
single-threaded POE/IO::Async stack and never returns.

Fix: `summarize_url` returns extractive page text only. The outer raid writes
the IRC answer. `RaidFlow` also refuses nested `do_raid` if `_raid_in_progress`.

## 2026-03-28 — curl 63 on large pages can still be acceptable

Observed case:
- Command: `:sum https://github.com/openclaw/openclaw/releases`
- Runtime log showed: `curl: (63) Exceeded the maximum allowed file size (786432) with 786432 bytes`
- User-facing result was still good enough to keep: concise, accurate release summary with useful highlights.

Interpretation:
- `curl` exit/status 63 here is a bounded-fetch warning, not automatically a feature failure.
- The current fetch cap is still doing useful safety work by preventing overly large page downloads.
- If enough page content is captured before the cap is hit, Treb may still produce a valid summary.

Current policy:
- Do not treat this case as urgent if the resulting summary quality is still acceptable.
- Keep the bounded fetch cap for now.
- Revisit only if this becomes noisy/frequent or starts degrading summary quality.

Future improvement ideas:
- Downgrade curl 63 to soft-warning semantics when partial content is already usable.
- Optionally raise cap modestly only if multiple real pages need it.
- Prefer smarter extraction over blunt cap increases if this becomes common.

## 2026-11-11 — regex shortcut dumped raw page text into #ai

`burt_bot: summarize https://huggingface.co/LiquidAI/LFM3-Omni-2B` matched the
`summarize <url>` regex in `Bot::Runtime::UtilityCommands`, which sent the
`summarize_url` return value directly to the channel. Since the 2026-10-03
change that value is the 12,000-character tool evidence block, so burt flooded
#ai line by line (no raid, no LLM: the log shows no "Processing buffer").
"Stop" could not help because the lines were already queued in the sender.

Fix: removed the `sum`/`:sum`/`sum:`/`summarize <url>` shortcuts from both the
strict and relaxed styles. Addressed requests fall through to the
conversational raid, which calls the MCP tool and writes the answer.

Follow-up (same day): addressed stop requests from humans now cancel the
channel's queued output (`Dispatch::clear_send_queue`). Gotcha found while
testing against real POE: `POE::Kernel->delay_add` returns 0 on success, not an
alarm ID, so `send_to_channel` now schedules with `delay_set`, which does.

## 2026-12-09 — public addresses only

`summarize_url` takes URLs from anyone who can talk to a bot, and the bots run
on hosts that can also reach loopback, LAN and tailnet services. `_fetch_url`
passed the URL to `curl -L` unchecked, so the destination was whatever the URL,
a DNS answer or a redirect said.

Now, in `Bot::Runtime::WebTools`:

- The URL is parsed strictly and rebuilt, so this code and curl read the same
  host. Credentials, backslashes, IPv6 literals, single-label names and address
  forms other than a plain dotted quad are refused.
- A name is resolved once, in a child process bounded by the fetch deadline.
  Every address must be public IPv4, and curl is pinned to those addresses with
  `--resolve`, so a second DNS answer cannot move it.
- IPv6 is not used. A LAN host's global IPv6 address is public by range but
  reachable only from inside, so a range check cannot protect it.
- curl follows no redirect (`-L` is gone). Each redirect target goes back
  through the same checks, up to eight hops within the one 15-second budget.
- `--globoff` stops `{}` and `[]` in a URL from expanding into many requests,
  `--noproxy '*'` keeps a proxy from doing the name lookup, `-q` ignores any
  curlrc, and `--proto =http,https` replaces the old `--proto https,http`,
  which added to curl's default protocols instead of limiting them.
- After the transfer, curl's reported peer address must be one of the pinned
  ones; otherwise the body is discarded.

A refused URL and a name that does not resolve get the same reply, so the tool
does not reveal which internal names exist. A lookup that fails or times out is
an ordinary failed fetch.

Not covered: an address that is public by range but belongs to the bot's own
site. The check uses only the standard library (`Socket`), so there is no new
module to install.
