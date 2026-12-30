# How to Use This Script — A Walkthrough for Everyone

This guide assumes no prior experience with this specific toolkit. If
you've never touched it before, start here. For a more compact technical
reference (once you're comfortable), see [README.md](README.md).

## What problem does this solve?

When someone restarts a WebSphere server through systemd
(`systemctl restart <unit>`), systemd reports "success" as soon as the
server process launches. It does **not** know whether WebSphere actually
finished starting up cleanly — an application inside it can still fail
while systemd is happily reporting everything is fine.

This toolkit is a script you run right after a restart to actually confirm
the application is working, not just that the process is running. It's
built for the moment right after a restart: SSH to the box, run one
command, and get a big, unmissable **OK** or **NOT OK** that you can trust
at a glance, without reading a scrolling log.

## Glossary (skip this if you already know WebSphere/bash)

| Term | Meaning |
|---|---|
| JVM | Java Virtual Machine — the running process WebSphere lives inside |
| WebSphere / WAS | The application server software this checks |
| systemd | The service manager on RHEL that starts/stops the JVM as a background service |
| `serverStatus.sh` | A command WebSphere ships that reports whether a server is STARTED |
| `wsadmin` | WebSphere's built-in admin scripting tool — used here to ask "is this application actually running?" |
| SystemOut.log | The main log file WebSphere writes startup and runtime messages to |
| "Open for e-business" | The specific message WebSphere logs once it has *fully* finished starting — but see the warning below, it can still be degraded |
| Smoke test | A quick real-world check (e.g. calling a web address) to confirm something actually works, not just that it started |
| Exit code | A number a script returns when it finishes — `0` conventionally means "success", anything else means "something's wrong" |

## What's in this folder

- `washealthcheck.sh` — checks one JVM. This is the one you run normally.
- `washealthcheck-all.sh` — checks every JVM on a box in one go, for
  boxes that run more than one. See **If this box has more than one
  JVM** below. If your box only ever has one JVM, you can ignore this
  file entirely.
- `washealthcheck.conf.example` — the template; copy it to a real config
  and edit the copy (never edit this file itself)
- `check_apps.py` — a helper the script calls automatically; you don't run this yourself
- `README.md` — technical reference
- `HOWTO.md` — this file

## Step-by-step: first-time setup

**1. Get the files onto your server.**
Copy this whole folder to somewhere on the RHEL box, e.g.
`/opt/scripts/washealthcheck/`. (If your team already has it in a shared
location or via git, just make sure you have a local copy you can edit.)

**2. Get a config file, the easy way or the manual way.**

Easy way — let the box tell you its own settings:
```bash
./discover-setup.sh
```
This scans the WebSphere install on this box and writes a `.conf` file
per JVM it finds, with the server name, SOAP port, and admin-security
setting already filled in where it could read them. It's best-effort
(not yet tested against a live WAS box), so still open the file(s) it
writes and check them — but it's usually faster than typing everything
in by hand. Skip to step 3 once you've reviewed what it wrote.

If it can't find WebSphere automatically, it tells you exactly what to
type to find it yourself — no guessing needed:
```bash
# Shows the install path straight from a running WebSphere process:
ps -ef | grep -i websphere
```
Then run it again with that path: `./discover-setup.sh /path/you/found`

Manual way:
```bash
cp washealthcheck.conf.example washealthcheck.conf
```
`washealthcheck.conf.example` is the template tracked in git — it never
contains real credentials. `washealthcheck.conf` is your real, local copy
(git is set up to ignore it, so it's safe to put actual values in it).
Open `washealthcheck.conf` in a text editor. Every line has a comment
above it explaining what it's for. Look for lines ending in `# EDIT` —
those are the ones you almost certainly need to change:

- `WAS_HOME` and `PROFILE_HOME` — where WebSphere is installed on this box
- `SERVER_NAME` — the name of the server/JVM you're checking (e.g. `server1`)
- `WSADMIN_PORT` — found in the WebSphere admin console under your
  server's Ports section (`SOAP_CONNECTOR_ADDRESS`)
- `SECURITY_ENABLED` — `true` if WebSphere asks for a login when you use
  the admin console, `false` if it doesn't
- Credentials, if security is enabled (see the comments in the conf file —
  a properties file is safer than typing a password directly in)
- `APP_LIST` — leave this blank to check every application automatically,
  or list specific ones by name

Don't worry about the rest for now — the defaults are reasonable starting
points.

**3. Make the script runnable.**
```bash
chmod +x washealthcheck.sh
```

**4. Try it on a server you know is currently healthy.**
This confirms your settings are correct before you rely on it.
```bash
./washealthcheck.sh
echo $?
```
You should see a short checklist followed by a big green **OK** banner,
something like:
```
WebSphere restart health check - server1
Started: 2026-09-30 20:45:01

  [1/4] Server process state        OK      (15s)
  [2/4] Open for e-business (clean) OK      (25s)
  [3/4] Application states          OK      (3 app(s), 3s)
  [4/4] Smoke tests                 SKIPPED (no URLs configured)

============================================================
  OK - server1 is genuinely open for e-business
============================================================
```
and `echo $?` should print `0`.

If instead you get an error near the top of the output (like
"serverStatus.sh not found" or a connection failure), that's a setup
problem in the conf file, not a real health issue — recheck the paths and
port. See **Troubleshooting** below.

## Step-by-step: using it after a restart

This is the normal day-to-day use:

```bash
# 1. Restart the server as you normally would
systemctl restart <your-unit-name>

# 2. Immediately run the health check
./washealthcheck.sh

# 3. Check whether it passed
echo $?
```

- `0` → genuinely healthy: server STARTED, open for e-business, no errors
  logged, every application STARTED (and, if configured, every smoke test
  passed). You'll see a green **OK** banner.
- `1` → something's wrong. You'll see a red **NOT OK** banner with a
  `Failures:` list right above it — that list is exactly which check(s)
  failed and why, no need to read anything else to decide "stop and
  investigate."
- `2` → the script itself couldn't run properly (bad config, missing
  file). This is different from a real health failure — fix the
  configuration and try again.

You can run this by hand, paste it into a runbook, or call it from
whatever tool already triggers your restarts (Ansible, a cron job, a
CI/CD pipeline) — anything that can check a command's exit code can use
it.

### During a busy deploy window

Run it exactly as above. The quiet checklist-plus-banner output is
already the default. Some flags that help:

- Add `-v` (or `--verbose`) if something fails and you want the full
  blow-by-blow trace instead of just the summary — useful once you know
  *something's* wrong and want to see exactly what happened, second by
  second.
- If you're piping the output somewhere that doesn't handle color well
  (redirecting to a file, an old terminal), add `--no-color` for plain
  text. The script already detects this automatically in most cases and
  turns color off on its own.
- Running this from **Azure Pipelines or another CI system** and the
  output looks colorless even though the log viewer supports color? That's
  expected — CI captures output into a log stream, not a real terminal, so
  the script can't auto-detect that color would actually work there. Add
  `--color` to force it on (or set `FORCE_COLOR: '1'` in the pipeline's
  variables, no flag needed) — see **Color in CI / Azure Pipelines** in
  README.md for details.
- `-h`, `--help`, or `-?` prints the flag list if anyone forgets it mid-deploy.
  (One gotcha: if your login shell is `zsh` and you type `-?` bare at the
  prompt, zsh tries to treat it as a filename wildcard and errors before
  the script even runs. Quote it — `'-?'` — or just use `-h`.)

If a stuck network call or a hung `wsadmin` connection would otherwise
freeze the script indefinitely, it won't — each step has its own time
limit built in, so you'll get a `FAILED` and a reason instead of a frozen
terminal.

### Run it on one box, switch away, come back later

This is a completely normal pattern and the script supports it directly:

```bash
# On box A, right after restarting:
./washealthcheck.sh

# Now switch to a different SSH session — box B, another task, whatever —
# without needing to babysit this terminal.

# Later, back on box A (same terminal, or a brand new SSH session — either
# works):
./washealthcheck.sh --status
```

`--status` doesn't re-run anything. It just prints whatever the last real
run found — checklist, banner, failures and all — instantly, and exits
`0` or `1` to match. Every run saves its result automatically, so there's
nothing extra to set up.

The one thing to know: this only works if the original run actually got
to *finish*. If you close the terminal it's running in before it
completes, the check itself stops too (that's just how SSH sessions and
foreground commands work everywhere, not something specific to this
script). Two ways around that if you genuinely want to disconnect
mid-check:
- Leave the terminal/tab open in the background instead of closing it
  (most SSH clients, and just not exiting the session, are enough).
- Or start it detached from the beginning, so it survives you logging out
  entirely:
  ```bash
  nohup ./washealthcheck.sh > /dev/null 2>&1 &
  disown
  ```
  Either way, `--status` afterward picks up the result the same way.

## Understanding the output

The script runs four checks, in order, and prints what it's doing at each
stage:

1. **Is the server process STARTED?** (asks `serverStatus.sh`)
2. **Did the log say "open for e-business" *cleanly* — no errors along
   the way, and no degraded wording like "with issues" tacked onto that
   same line?** (watches `SystemOut.log`) — this is the check that
   catches the original problem: systemd says the restart succeeded, but
   WebSphere's own log is quietly saying it came up with issues
3. **Is every application individually STARTED?** (asks `wsadmin`)
4. **(Optional) Do the real web addresses you listed actually respond
   correctly?** (only runs if you've filled in `SMOKE_TEST_URLS`)

Each check prints its own pass/fail line, so if something fails you can
tell immediately which of the four it was, without having to guess.

## The most important line in the config: `OPEN_FOR_BUSINESS_ISSUES_PATTERN`

This is worth calling out on its own. A "good" restart logs
**"open for e-business"**. A "bad" one can log basically the same line,
just with something like **"open for e-business with issues"** appended —
meaning WebSphere itself is telling you the start was degraded, even
though it still technically reports as open for business.

The script catches this specifically: it doesn't just check whether the
line contains "open for e-business", it checks the whole line for that
degraded wording and fails the check if found. The phrase it looks for is
set in `washealthcheck.conf` as `OPEN_FOR_BUSINESS_ISSUES_PATTERN`
(default: `with issues`). If your team has seen this phrased differently
in your own logs, add it there — separate multiple phrases with `|`.

## Adding smoke tests (optional, but recommended if the app has a URL)

Some failures — particularly library version mismatches (a classic one:
an app tested against one version of a shared library like `log4j` or
`guava`, then deployed somewhere a different version is in effect) — don't
cause an error until the first time the affected code actually runs. If
nothing exercises that code during startup, the server can report "open
for e-business" and still be broken for the first real user who hits it.

If your application has a web address you can call to sanity-check it —
even something as simple as a `/health` page, or any page that reliably
returns a `200` — add it to `SMOKE_TEST_URLS` in the conf file:

```bash
SMOKE_TEST_URLS=(
  "https://localhost:9443/myapp/health"
)
```

If it has nothing like that (a batch job, a message queue listener), just
leave the list empty — that's completely fine, and steps 1–3 still run
normally.

## If this box has more than one JVM

Some boxes only run one WebSphere JVM — if that's yours, skip this
section, nothing here applies. Other boxes run several JVMs side by side,
and checking each one by hand gets tedious fast. `washealthcheck-all.sh`
exists for that:

**1. Set up one config file per JVM**, same as the single-JVM setup
above, just with different names:
```bash
cp washealthcheck.conf.example server1.conf
cp washealthcheck.conf.example server2.conf
```
Edit each one for its own JVM (different `SERVER_NAME`, port, etc — same
fields as before, just repeated per JVM). Any filename ending in `.conf`
works and is automatically kept out of git.

**2. Run the wrapper instead of `washealthcheck.sh` directly:**
```bash
./washealthcheck-all.sh
```
It finds every `*.conf` file in the folder automatically, checks each JVM
one after another, and finishes with a short table (one line per JVM,
`OK` or `FAILED`) and one overall banner for the whole box. Full detail
for each JVM is printed above the table, so if one fails you don't have
to guess why - just scroll up to that JVM's section.

Add `--parallel` if you have a lot of JVMs and don't want to wait for
each one's full timeout in turn - it checks them all at once instead.

Everything else you already know still applies: `-v`/`--verbose`,
`--no-color`, and `--status` (which shows every JVM's last saved result,
so "walked away and came back" works across the whole box too, not just
one JVM) all work the same way, just applied to every JVM instead of one.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| "serverStatus.sh not found/executable" | `WAS_HOME`/`PROFILE_HOME` in the conf file don't match where WebSphere is actually installed |
| "wsadmin app-state check failed to run cleanly" | Wrong `WSADMIN_PORT`, wrong `WSADMIN_CONN_TYPE`, or bad/missing credentials while `SECURITY_ENABLED=true` |
| Times out waiting for `serverStatus.sh` or "open for e-business" | The server genuinely takes longer than the configured timeout to start — raise `SERVERSTATUS_TIMEOUT` / `OPEN_FOR_BUSINESS_TIMEOUT` in the conf |
| An application shows `ERROR(...)` instead of `STARTED`/`STOPPED` | Usually a name mismatch — check `SERVER_NAME` and the exact application name as WebSphere has it deployed |
| Errors get flagged that you don't think are real problems | `ERROR_GREP_PATTERN` in the conf is intentionally broad — narrow it to match your actual log format |
| A real problem *didn't* get flagged | Check whether it happened only after the server logged "open for e-business" (see the smoke test section above), or whether its wording isn't covered by `ERROR_GREP_PATTERN` yet — add the relevant keyword |

If you're stuck, the script's own comments (open `washealthcheck.sh` in a
text editor — every section explains itself in plain language) are the
next place to look, followed by `README.md` for the fuller technical
picture.
