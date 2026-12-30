# WebSphere Restart Health Check

**Does the JVM restart look successful because it actually is, or just
because `systemctl` says so?**

This toolkit verifies that a WebSphere JVM restarted by systemd is
**genuinely open for e-business, with no startup errors** — not just that
the process launched. It's built for the moment right after a restart,
when you need a trustworthy answer at a glance rather than a log to parse.

**Who it's for:** anyone who runs IBM WebSphere Application Server
(traditional) under systemd on Linux and wants a scriptable "did that
restart really work?" check, by hand, from cron, from Ansible, or from a
CI/CD pipeline such as Azure Pipelines.

New to this toolkit? Start with [HOWTO.md](HOWTO.md) for a full
step-by-step walkthrough with a glossary. This file is the more compact
technical reference.

## Features

- **Four independent checks**, not just "did the process start": server
  process state, a clean (non-degraded) "open for e-business", every
  application individually confirmed `STARTED`, and optional real HTTP
  smoke tests
- **Catches degraded starts**, like `open for e-business with issues` —
  the exact failure mode where systemd reports success but WebSphere's
  own log is quietly saying otherwise
- **Tells you what to do next, not just that something's wrong** — a
  configurable action line (e.g. "Investigate the failures below before
  treating this restart as healthy") under a NOT OK banner, plus the specific failure reason(s)
  below it
- **Config files can write themselves** — `discover-setup.sh` scans a
  box's real WebSphere install and generates a starting `.conf` per JVM
  found, instead of hunting for paths and ports by hand
- **Glanceable output**: a short colored checklist plus one big OK/NOT OK
  banner by default; full detailed trace available with `-v`/`--verbose`
  when you need to dig in
- **One JVM or many on the same box** — `washealthcheck.sh` checks one
  JVM; `washealthcheck-all.sh` runs it across every JVM on a box (one
  config file each) and gives a single rollup result
- **Survives switching SSH sessions**: every run saves its result, so
  `--status` gives you the last outcome instantly from a different
  session, without re-running anything
- **Hardened against hangs**: every external call (`serverStatus.sh`,
  `wsadmin`) has a hard timeout, so a stuck connection fails loudly
  instead of freezing your terminal
- **Fully non-interactive** — no prompts, safe for cron/Ansible/CI; driven
  entirely by config files and flags
- **Heavily commented, plain-language code** — readable and editable by
  anyone, not just bash experts
- **No dependencies beyond what RHEL6+ already ships**: bash, WebSphere's
  own `serverStatus.sh`/`wsadmin.sh`, `curl`, `timeout` (all standard)

## The problem this solves

When WebSphere runs under a systemd unit, `systemctl restart` reports
success as soon as `startServer.sh` launches (or attaches to) the JVM
process. That happens well before the server has finished initializing —
individual applications, JDBC/JMS resources, or listeners can still fail
after systemd has already marked the unit "active". A green systemd status
does not mean the app is actually usable.

This toolkit checks four independent signals instead of trusting the exit
code of the restart:

1. **`serverStatus.sh`** reports the server process state as `STARTED`
2. **`SystemOut.log`** emits `WSVR0001I ... open for e-business` after the
   restart — with no error-pattern lines logged in between, *and* the
   open-for-business line itself checked for degraded wording (see
   **"Open for e-business... with issues"** below, the exact original
   failure mode this toolkit exists to catch)
3. **Each application** reports itself as `STARTED` via a live `wsadmin`
   query (a server can be fully up while one specific app failed to start)
4. **(Optional) smoke tests** hit a real HTTP endpoint for apps that have
   one — see **Deferred/lazy failures** below for why this matters

## How it works

```mermaid
flowchart TD
    A["Step 1, you or your automation:<br/>systemctl restart the unit"] -. "then, separately -<br/>NOT called by systemd itself" .-> B["Step 2, you or your automation:<br/>run washealthcheck.sh"]
    B --> C{"Check 1: serverStatus.sh<br/>reports STARTED?"}
    C -->|"no / timeout"| F["NOT OK"]
    C -->|"yes"| D{"Check 2: clean 'open for<br/>e-business', no errors<br/>logged in between?"}
    D -->|"'with issues' / errors<br/>found / timeout"| F
    D -->|"yes, clean"| E{"Check 3: every application<br/>reports STARTED?"}
    E -->|"no"| F
    E -->|"yes"| G{"Check 4: any smoke<br/>test URLs configured?"}
    G -->|"none configured"| H["OK"]
    G -->|"yes"| I{"HTTP response matches<br/>expected status / body?"}
    I -->|"no"| F
    I -->|"yes"| H
    H --> J["Green OK banner<br/>exit code 0"]
    F --> K["Red NOT OK banner<br/>ACTION line + Failures list<br/>exit code 1"]
```

Any single "no" along that chain is enough to fail the whole check — a
JVM only gets the green banner if all four say yes.

The dashed arrow at the top is deliberate: `washealthcheck.sh` is never
triggered *by* systemd (no `ExecStartPost`, no hook in the unit file) —
you or your automation run it as a distinct next step, on purpose, so a
slow or failed health check can never hold up or affect the restart
itself. See **Integrating into automation** below for why.

## Architecture

```mermaid
flowchart LR
    subgraph Setup["Setup, once per box"]
        DS["discover-setup.sh"] -->|"writes"| C1["server1.conf"]
        DS -->|"writes"| C2["server2.conf"]
        TPL["washealthcheck.conf.example"] -.->|"or copy by hand"| C1
    end

    subgraph Single["Checking one JVM"]
        C1 --> WHC["washealthcheck.sh"]
        WHC -->|"polls"| SS["serverStatus.sh"]
        WHC -->|"tails"| LOG["SystemOut.log"]
        WHC -->|"runs via wsadmin"| CA["check_apps.py"]
        WHC -->|"curl"| APP["app HTTP endpoint (optional)"]
        WHC -->|"writes"| RL["RESULT_LOG"]
    end

    subgraph Multi["Checking a whole box"]
        C1 --> WHA["washealthcheck-all.sh"]
        C2 --> WHA
        WHA -->|"runs once per .conf"| WHC
    end
```

## Files

| File | Purpose |
|---|---|
| `washealthcheck.sh` | Checks one JVM. Run it right after triggering a restart. Heavily commented — safe to open and read even if you're new to bash. |
| `washealthcheck-all.sh` | Checks every JVM on a box in one command — a thin wrapper around `washealthcheck.sh`. See **Multiple JVMs on one box** below. |
| `washealthcheck.conf.example` | Template for per-JVM settings — paths, server name, wsadmin connection, credentials, app list, timeouts. Copy to a real `*.conf` file (git-ignored) and edit the copy, one per JVM. |
| `check_apps.py` | `wsadmin` (Jython) helper invoked by the script to query per-application state. |
| `discover-setup.sh` | Optional: scans a box's real WebSphere install and writes a `.conf` file per JVM found, pre-filled with what it could detect (server names, SOAP port, admin security on/off). Best-effort — see **Auto-generating config files** below. |
| `HOWTO.md` | Step-by-step walkthrough for first-time users, with a glossary. |
| `LICENSE` | MIT licence. |

## Prerequisites

You do **not** need to be (or run as) the WebSphere profile owner — a
lower-privileged account works, as long as it has:

- **Read** access to `SystemOut.log` for the target server
- **Execute** access to `serverStatus.sh` and `wsadmin.sh` (both are
  typically world-executable in a standard WebSphere install)
- **Write** access to wherever `RESULT_LOG` points and to the system temp
  directory (`mktemp`) — this is ordinary filesystem access for the
  toolkit's own output, unrelated to WebSphere's own files, and any
  account normally has this in its own home directory or a shared ops
  folder
- If admin security is enabled: valid **WebSphere admin credentials** —
  this is a WebSphere-level login (see **Credentials** below), separate
  from the OS account entirely. A restricted OS account with the right
  WebSphere admin credentials can still successfully query app state via
  `wsadmin`; OS identity and WebSphere identity are two different things.
- Standard RHEL tools: `bash`, `curl` (only needed if you enable the
  webhook alert), `mail` (only needed if you enable the email alert)

A common pattern: add the account you actually want to run this as (a
"monitoring" or "readonly" service account, for instance) to the same OS
group as the WebSphere profile owner, so it inherits group-read on the
logs/config it needs, without needing to *be* that owner.

If you run it as a restricted account, test step 3 (the `wsadmin` app
check) as that account before relying on it. See **Limitations** below.

## Setup

### Auto-generating config files

Run `./discover-setup.sh` (optionally with a WebSphere install path,
e.g. `./discover-setup.sh /opt/IBM/WebSphere/AppServer` if it isn't found
automatically) to scan the box and write a `.conf` file per JVM found,
with `WAS_HOME`/`PROFILE_HOME`/`SERVER_NAME` filled in, and the SOAP port
and admin-security setting auto-detected from WebSphere's own
`serverindex.xml`/`security.xml` where it can read them cleanly. Anything
it can't determine confidently is left as the template default and
flagged in its output — it never guesses silently. This is best-effort
text-scanning (not a real XML parser, and not yet run against a live WAS
box), so **always review the generated `.conf` file(s) before relying on
them** — treat it as a head start on setup, not a finished config.

This only fills in what can be read off disk. Credentials, `APP_LIST`,
`SMOKE_TEST_URLS`, and `ERROR_GREP_PATTERN` tuning are still yours to add
by hand — see the manual steps below for those.

**Finding `WAS_HOME` if `discover-setup.sh` can't find it itself:** it
tries a few common install paths first, then falls back to reading the
path straight off a running WebSphere process (WebSphere launches using
its own bundled Java, so the install path is right there in the process
list — no filesystem search needed). If both of those come up empty, it
prints exactly what to run to find it yourself:

```mermaid
flowchart TD
    Start["Run ./discover-setup.sh"] --> A{"WAS_HOME given<br/>as an argument?"}
    A -->|"yes"| Found["Use it"]
    A -->|"no"| B{"Matches a common<br/>install path?"}
    B -->|"yes"| Found
    B -->|"no"| C{"Found in a running<br/>WebSphere process?"}
    C -->|"yes"| Found
    C -->|"no"| D["Print ps / find commands<br/>for you to run manually"]
    Found --> E["Scan profiles/servers,<br/>write one .conf per JVM"]
```

For example:
```bash
# Check what a running WebSphere JVM's own command line says:
ps -ef | grep -i websphere

# Or search common top-level folders directly (bounded depth, not a
# full-disk search, but can still take a moment):
find /opt /usr /home -maxdepth 6 -iname serverStatus.sh 2>/dev/null
```
Once you have the path, run `./discover-setup.sh /path/you/found`.

### Manual setup

1. Copy the template to a real config and edit the copy — never edit
   `washealthcheck.conf.example` itself, and never commit a real `*.conf`
   file (git already ignores them):
   ```bash
   cp washealthcheck.conf.example washealthcheck.conf
   ```
   (Checking more than one JVM on this box? See **Multiple JVMs on one
   box** below — same idea, one `*.conf` file per JVM.)
   Fill in the fields marked `# EDIT`:
   - `WAS_HOME`, `PROFILE_HOME`, `SERVER_NAME`
   - `WSADMIN_PORT` (the SOAP connector port for this server)
   - `SECURITY_ENABLED` and your credential source (see below)
   - `APP_LIST` — space-separated app names to verify, or leave empty to
     check every deployed application
2. **Tune `ERROR_GREP_PATTERN`** against a real sample of your own
   `SystemOut.log`. WebSphere's log format and severity markers vary
   enough between environments/log configs that the shipped default is a
   reasonable starting point, not a guarantee — grab a snippet from a
   known-good and a known-bad startup and adjust the regex accordingly.
   The default already includes common classloading/version-mismatch
   errors (`NoClassDefFoundError`, `NoSuchMethodError`,
   `ClassNotFoundException`, `ClassCastException`,
   `UnsupportedClassVersionError`, `LinkageError`) — relevant if a library
   like `log4j` or `guava` resolves to a different version between where
   an app was tested and where it's deployed.
3. **(Optional) list smoke test URLs** in `SMOKE_TEST_URLS` for any
   applications on this server that expose an HTTP endpoint. Apps with no
   HTTP endpoint (batch, JMS-driven, etc.) can simply be left out — the
   array only needs entries for the apps that have something to hit.
4. Make sure the script is executable: `chmod +x washealthcheck.sh` (and
   `chmod +x washealthcheck-all.sh` too, if this box has multiple JVMs —
   see **Multiple JVMs on one box** below)

### Credentials

**Running the script on the same box as WebSphere does not remove the
need for credentials.** Whether `wsadmin` (steps 3/4) needs a
username/password depends entirely on whether *WebSphere administrative
security* is enabled for this cell, not on local vs. remote — if the
admin console asks you to log in, `wsadmin` will ask too, even for a
local/`localhost` connection. Check `SECURITY_ENABLED` matches reality
for this server. (Step 1, `serverStatus.sh`, never needs credentials
either way — it reads a local status file, not the admin connector.)

If `SECURITY_ENABLED=true`, prefer pointing `WSADMIN_PROPS_FILE` at a
wsadmin properties file containing your admin credentials, with
permissions locked down (`chmod 600`, owned by the service account) rather
than putting a plaintext password in the conf file. The inline
`WSADMIN_USER` / `WSADMIN_PASS` fields exist as a fallback only — if you
use them, treat that conf file as a secret and exclude it from version
control (see `.gitignore`).

## Usage

Run it **immediately after** triggering the restart, so its log baseline
is captured before "open for e-business" appears:

```bash
systemctl restart <your-unit>
./washealthcheck.sh -c /path/to/washealthcheck.conf
echo $?   # 0 = healthy, 1 = failed
```

By default, output is a short checklist plus one big colored banner —
designed to be readable at a glance, when you just need an OK/NOT OK,
not a log to parse. See **Sample
output** below.

Options:

```
./washealthcheck.sh [-c conf_file] [--apps "App1 App2"] [-v|--verbose]
                     [--color|--no-color] [--syslog] [--alert-webhook URL]
                     [--alert-email addr]
```

| Flag | Effect |
|---|---|
| `-c conf_file` | Use a specific config instead of `washealthcheck.conf` next to the script |
| `--apps "App1 App2"` | Override `APP_LIST` from the command line |
| `-v`, `--verbose` | Also print the full detailed trace (timestamps, every sub-step) — off by default to keep the output short |
| `--color` | Force ANSI colors **on**, even when stdout isn't a real terminal — see **Color in CI / Azure Pipelines** below |
| `--no-color` | Force colors **off**. Color is auto-disabled by default when output isn't a live terminal (e.g. redirected to a file or piped). |
| `--syslog` | Log the summary line via `logger` (also settable as `ENABLE_SYSLOG=true` in the conf) |
| `--alert-webhook URL` | POST a JSON `{"text": "..."}` summary to a webhook (e.g. Slack) on failure |
| `--alert-email addr` | Email the summary to `addr` on failure |
| `--status` | Print the last saved result for this server and exit — runs no checks. See **Checking results from another session** below. |
| `-h`, `--help`, `-?` | Show usage and exit |

All three notification methods are **opt-in and off by default**. The
script always exits `0` (healthy) or `1` (failed/timed out) regardless of
whether any of them are enabled, so it works standalone in any
orchestration tool (Ansible, cron, a manual runbook, CI) that just checks
the exit code.

### Color in CI / Azure Pipelines

By default, color auto-detects based on whether stdout is a real
terminal (`[ -t 1 ]` in bash terms). That's right for an interactive SSH
session, but **in Azure Pipelines** (and most CI systems), stdout is
captured into a log stream, not a real terminal — so auto-detection
comes back "no" and color gets switched off, even though Azure's own log
viewer actually renders ANSI color perfectly well. The fix is to say so
explicitly, either way:

```bash
./washealthcheck.sh -c server1.conf --color
```
or, without touching the script invocation at all, set an environment
variable in the pipeline (either works; `--color`/`--no-color` on the
command line always wins if both are set):
```yaml
# azure-pipelines.yml
variables:
  FORCE_COLOR: '1'
```
`NO_COLOR` (any non-empty value) forces color off the same way, following
the [no-color.org](https://no-color.org) convention other CLI tools use.
`washealthcheck-all.sh` understands the same flag/env vars, and forwards
`--color`/`--no-color` to every JVM it checks.

If you're piping the output on into another tool that doesn't handle raw
ANSI escape codes well (parsing it as text, archiving it as a build
artifact, etc.), leave color off for that step — the checklist and
banner are still perfectly readable as plain text, just without the
color coding.

> **Zsh users:** if you type `-?` directly at an interactive zsh prompt
> without quoting it, zsh will try to glob-expand it as a filename pattern
> and fail with "no matches found" before the script even runs. Quote it
> (`./washealthcheck.sh '-?'`) or just use `-h`/`--help` instead. Bash
> (what the script itself runs under, and what systemd/cron use) isn't
> affected.

### Sample output (default, healthy)

```
WebSphere restart health check - server1
Started: 2026-09-30 20:45:01

  [1/4] Server process state        OK      (15s)
  [2/4] Open for e-business (clean) OK      (25s)
  [3/4] Application states          OK      (1 app(s), 3s)
  [4/4] Smoke tests                 SKIPPED (no URLs configured)

============================================================
  OK - server1 is genuinely open for e-business
============================================================
```
(`[1/4]`/`OK`/`FAILED`/`SKIPPED` and the final banner are color-coded —
green for OK, red for FAILED, yellow for SKIPPED — when run in a real
terminal.)

Exit code `0`.

### Sample output (default, failed — the degraded-start case)

```
WebSphere restart health check - server1
Started: 2026-09-30 20:45:01

  [1/4] Server process state        OK      (15s)
  [2/4] Open for e-business (clean) FAILED  (25s)
  [3/4] Application states          OK      (1 app(s), 3s)
  [4/4] Smoke tests                 SKIPPED (no URLs configured)

============================================================
  NOT OK - server1 has issues, do not consider this
  restart healthy
============================================================
  ACTION: Investigate the failures below before treating this restart as healthy.
============================================================

Failures:
  - Server reported open for e-business WITH ISSUES (after 25s): WSVR0001I: Server server1 open for e-business with issues
```

The `ACTION:` line is configurable (`FAILURE_ACTION_MESSAGE` in the conf,
default shown above) or can be turned off entirely by setting it to `""`
— it's meant as a short "what to do now" instruction for whoever's
watching the restart, separate from the `Failures:` detail below it.

Exit code `1`. Add `-v`/`--verbose` to also see the full timestamped trace
behind each step, useful once you know something's wrong and want the
detail.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | All checks passed |
| `1` | One or more checks failed or timed out — see the `FAIL:` lines in the output for details |
| `2` | Script/config error (missing conf file, `serverStatus.sh`/`wsadmin.sh` not found or not executable, bad arguments) — distinct from an actual health failure |

## Multiple JVMs on one box

`washealthcheck.sh` always checks exactly one JVM, using whichever config
file you pass with `-c`. Some boxes only ever run one JVM — on those,
that's all you need. Other boxes run several WebSphere servers side by
side, and `washealthcheck-all.sh` handles that case: it's a thin wrapper
that runs `washealthcheck.sh` once per config file it finds, then prints
one rollup table (one line per JVM) plus a single overall OK/NOT OK
banner for the whole box.

Setup is the same idea as a single JVM, just one config file per JVM
instead of one:
```bash
cp washealthcheck.conf.example server1.conf   # edit SERVER_NAME, ports, etc.
cp washealthcheck.conf.example server2.conf
cp washealthcheck.conf.example server3.conf
```
(Any name ending in `.conf` works and is git-ignored automatically —
`server1.conf`, `orders.conf`, whatever makes sense to your team. Only
`washealthcheck.conf.example` itself, the tracked template, is meant to
be committed.)

Then, instead of running `washealthcheck.sh` three times by hand:
```bash
./washealthcheck-all.sh
```
This auto-discovers every `*.conf` file next to it (or pass `--conf-dir DIR`
to look elsewhere, or list specific files:
`./washealthcheck-all.sh server1.conf server2.conf`) and checks each one
in turn. Add `--parallel` to check them all at the same time instead of
one after another — much faster with many JVMs, at the cost of each
JVM's full output appearing as one block once it finishes, rather than
interleaved live.

### Sample output (3 JVMs, one degraded)

```
WebSphere restart health check - 3 JVM(s) on this box

WebSphere restart health check - server1
...
============================================================
  OK - server1 is genuinely open for e-business
============================================================

WebSphere restart health check - server2
...
============================================================
  OK - server2 is genuinely open for e-business
============================================================

WebSphere restart health check - server3
...
============================================================
  NOT OK - server3 has issues, do not consider this
  restart healthy
============================================================

============================================================
  Rollup: 3 JVM(s) checked
============================================================
  server1                            OK
  server2                            OK
  server3                            FAILED

============================================================
  NOT OK - one or more JVMs on this box have issues
  (see the FAILED row(s) above, and the detail higher up)
============================================================
  ACTION: Investigate the failed JVM(s) before treating this
  restart as healthy.
============================================================
```
Exit code `1` (any JVM failing fails the whole rollup). Full per-JVM
detail is right there above the rollup if something needs digging into —
nothing is hidden behind a flag.

`washealthcheck-all.sh` also understands `-v`/`--verbose`, `--no-color`,
and `--status` (passed straight through to each JVM's own check — so
"run it, switch SSH sessions, come back later" works the same way across
a whole box, not just one JVM: `./washealthcheck-all.sh --status` prints
every JVM's last saved result). It does *not* forward
`--syslog`/`--alert-webhook`/`--alert-email` — those stay per-JVM,
configured independently in each JVM's own conf file, so one noisy JVM
doesn't spam a notification on behalf of the whole box.

## Checking results from another session

Every run automatically saves its full output to `RESULT_LOG` (default:
`last-result-<SERVER_NAME>.log` next to the conf file, overwritten each
run, configurable in the conf). This means the common pattern of "run it on this box, switch to another SSH session to check
something else, come back later" doesn't need you to keep the original
terminal open or watch it live:

```mermaid
sequenceDiagram
    participant You1 as You (session 1)
    participant Srv as WebSphere box
    participant You2 as You (later, any session)

    You1->>Srv: systemctl restart the unit
    You1->>Srv: ./washealthcheck.sh -c server1.conf
    Srv-->>Srv: runs 4 checks, writes RESULT_LOG
    Srv-->>You1: checklist + OK / NOT OK banner
    You1--xSrv: switch to another SSH session
    Note over You2,Srv: minutes or hours later
    You2->>Srv: ./washealthcheck.sh --status
    Srv-->>You2: last saved result, instantly, no checks re-run
```

```bash
# Session 1, on the box, right after the restart:
./washealthcheck.sh -c washealthcheck.conf

# ...switch away to another SSH session, do other work...

# Session 1 again, or a brand new SSH session to the same box:
./washealthcheck.sh -c washealthcheck.conf --status
```

`--status` runs no checks at all — it just prints the saved result
instantly and exits with that run's exit code (`0`/`1`), so it's also
usable from automation ("did the check I kicked off earlier ever finish,
and did it pass?"). If nothing has been recorded yet, it exits `2` with a
short explanation instead of a blank/confusing result.

Note this only works if the *first* run actually got to finish and write
its result — if you close the terminal running the check before it's
done, the check process itself dies with it (standard SSH/foreground
process behavior, not something this flag changes). If you want the
restart-and-check to genuinely keep running unattended while you
disconnect entirely, run it under `nohup` or inside `tmux`/`screen`:
```bash
nohup ./washealthcheck.sh -c washealthcheck.conf > /dev/null 2>&1 &
disown
```
then `--status` picks up the result whenever it finishes, from any
session.

## "Open for e-business... with issues"

WebSphere can log "open for e-business" and still be degraded. This is
the scenario this toolkit was built to catch: a systemd restart reports
success, and the log line looks like a pass at a
glance ("open for e-business" is right there in the text), but WebSphere
is telling you something didn't come up cleanly by appending extra
wording to that same line.

Step 2 does not just check whether the line *contains* "open for
e-business" — it captures the whole line and checks it (case-insensitively)
against `OPEN_FOR_BUSINESS_ISSUES_PATTERN` in the conf (default: `with
issues`). A match fails the check even though the server did technically
report open for business. If your environment phrases a degraded start
differently, update that pattern to match — it's a regex, so multiple
phrases can be listed separated by `|`.

## Deferred/lazy failures — why step 4 exists

Steps 1–3 only observe what happens during startup. A classloading or
library-version conflict (a common cause: the app was tested somewhere
with one version of a shared library like `log4j` or `guava` on the
classpath, and deployed somewhere — e.g. a different OS/JDK combination —
where a different version resolves instead) often doesn't throw until the
*first time* the affected code path actually runs. If nothing exercises
that path during initialization, the error won't happen until after
"open for e-business" has already been logged and this script has already
declared the restart healthy — a log/startup check structurally cannot
catch a failure it never observed.

The optional smoke test step exists to force that: hitting a real endpoint
after step 2/3 pass makes any lazy classloading failure happen *before*
this script exits, instead of waiting for the first real user request to
find it. It's opt-in per server/app because not every application has an
HTTP endpoint to hit (batch jobs, JMS listeners, etc.) — leave
`SMOKE_TEST_URLS` empty for those, and populate it for the apps that do.

This only covers whatever code path the smoke-test URL actually exercises,
not every code path in the app — it narrows the gap, it doesn't close it
entirely. If you suspect a version mismatch, confirming library versions match between the test and deployment
environments (or isolating the app's own copy of the library with a
`PARENT_LAST` classloader policy) addresses the root cause; the smoke test
just catches it faster than a user would.

## Troubleshooting

- **Timing out waiting for `serverStatus.sh` or "open for e-business"** —
  increase `SERVERSTATUS_TIMEOUT` / `OPEN_FOR_BUSINESS_TIMEOUT` in the
  conf if your environment's normal startup is slower than the defaults
  (120s / 300s).
- **`wsadmin` check fails to connect** — confirm `WSADMIN_CONN_TYPE` /
  `WSADMIN_HOST` / `WSADMIN_PORT` match this server's actual SOAP (or
  RMI/IPC) connector port, and that credentials are valid if security is
  enabled.
- **False-positive error matches** — narrow `ERROR_GREP_PATTERN` in the
  conf; the default is intentionally broad.
- **An application reports `ERROR(...)` instead of `STARTED`/`STOPPED`** —
  usually means the `ApplicationManager` MBean query didn't find a match
  for the server/app name; double check `SERVER_NAME` and the exact app
  name as WebSphere has it deployed (`AdminApp.list()`).
- **Script seems to hang** — each `serverStatus.sh` call is capped at 30s
  and the whole `wsadmin` step is capped at `WSADMIN_TIMEOUT` (default
  60s) via the `timeout` command, so a single stuck call shouldn't freeze
  the script indefinitely. If it's stuck anyway, check `WSADMIN_TIMEOUT`
  is actually reachable in your environment (some minimal RHEL6 installs
  can lack `coreutils`' `timeout` — the script falls back to no limit if
  so) and re-run with `-v` to see exactly which step it's stuck in.

## Integrating into automation

Run this as a follow-up step after whatever already triggers your
restarts — a post-task step in Ansible, a wrapper around
`systemctl restart`, or a manual step in a runbook. It's deliberately
*not* wired into the systemd unit itself (e.g. via `ExecStartPost`) so
that a slow or failed health check never blocks systemd from considering
the restart complete, and so any team can run it independently of how the
restart was triggered.

## Limitations

- **Not yet run against a live WebSphere install.** The scripts are
  written against WebSphere's documented tools, files and log messages,
  but have not been tested end to end on a real server. Try it on a
  server you know is healthy first (see HOWTO.md, step 4).
- **`discover-setup.sh` is best-effort.** It scans `serverindex.xml` and
  `security.xml` as plain text, not with an XML parser. Always review
  the `.conf` files it writes.
- **Restricted accounts and `wsadmin`.** `wsadmin` may write its own
  trace or cache files under the profile while it runs (for example
  `wsadmin.traceout`). If the account you use can't write there,
  `wsadmin` might behave differently than it does as the profile owner.
  Test step 3 as the account you plan to use.
- **Smoke tests narrow the gap, they don't close it.** A failure in code
  that no smoke-test URL exercises can still appear after the check has
  passed.
- **`ERROR_GREP_PATTERN` needs tuning.** The default is deliberately
  broad. Expect to adjust it against your own `SystemOut.log`.
- Written for **traditional WebSphere (WAS) on Linux under systemd**.
  Liberty, AIX and Windows are not covered.

## Licence

MIT. See [LICENSE](LICENSE).
