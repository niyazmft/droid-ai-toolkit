# Contract: `install.sh --api` ⇄ the Android app

The APK is a client. Everything it can do goes through this interface, and nothing in
the app should assume more than what is written here.

## Two frontends, one catalog

`bash install.sh` with no flags is the interactive TUI; `--api` is the machine interface.
Both are supported: the TUI needs no companion app and no `RUN_COMMAND` permission, which
matters for anyone who does not want to install the APK. They must agree because both read
`actions/` — behaviour that exists only in the TUI is a bug in the catalog, and vice versa.

## Invocation

```bash
bash install.sh --api list
bash install.sh --api status [--fast]
bash install.sh --api health
bash install.sh --api run <action-id> [--answers FILE] [--fresh] [--yes] [--force]
```

`--api` runs headless: no menu, no TUI, no TTY required. The TUI is a separate frontend
over the same actions.

### `--force`

`--force` lets the caller override the **capacity** gates (`min_mem_mb`, `min_disk_mb`)
after showing the numbers to a human: it is the "install anyway" button, and without it
that button cannot keep its promise. The preflight event then reports `ok: true` with
`forced: true`.

`requires.tools` names commands an action needs. Install/start actions provision the
missing ones through their own steps (`step_ensure_node` installs Node.js + pnpm,
`step_ensure_pm2` installs PM2); it is not a preflight refusal, because a fresh Termux
starts without them and the action is what installs them.

It does **not** override `requires.arch` or `requires.predicates`. No amount of intent
makes a 32-bit device run an aarch64-only tool, or makes `pkg install` find a package the
repo does not carry; those still return exit 3. A caller that disables the button instead
of relying on the refusal is showing the user the truth earlier.

### `--fast`

`status --fast` returns the same document with the tool version strings left blank
(`tools.pnpm`, `tools.openclaw`, `tools.hermes`, `tools.n8n`, `tools.ollama`). Device
facts, Termux readiness and the `services` array are unaffected.

A consumer must not treat a blank version as "not installed". The flag exists because
each version probe starts a whole Node or Python interpreter: measured on 8x, a full
status run costs 22.6 s wall and 18.9 s of user CPU, which is far too much for a timer.
Use `--fast` for polling, and the full form when a screen is about to display versions.

### `health`

The cheapest question the client asks: **is the toolkit alive?** It reads
`~/.pm2/pm2.pid`, `~/.pm2/pids/*.pid` and `/proc/<pid>` in pure bash — no `pm2 jlist`, no
Node boot — and answers without a runtime:

| command | y6, end to end | inside the command | user CPU |
| --- | --- | --- | --- |
| `health` | 1.2 s | 0.58 s | 0.35 s |
| `status --fast` | 6.1 s | 5.6 s | 4.17 s |
| `status` | 10.8 s | 10.6 s | 9.12 s |

(Measured 2026-11-25; "inside the command" excludes the ~0.6 s bash start-up and library
sourcing every `--api` invocation pays. The ledger that produces these numbers is
`~/.droid_ai_toolkit/usage.ndjson`, summarised by `scripts/usage_report.sh`.)

```json
{"t":"data","kind":"health","payload":{
  "pm2":{"pid":12345,"alive":true},
  "services":[{"name":"openclaw","pid":12400}],
  "online":1,"stale":0,"total":1,"node_procs":4,"checked_at":1795637289
}}
```

- `pm2.alive` is **not** "the pid file exists". A crashed or LMK-killed daemon leaves
  `pm2.pid` behind, so liveness is `[ -d /proc/<pid> ]` — and the same rule applies per
  service, because `~/.pm2/pids/*.pid` survives `pm2 stop`.
- `services` lists **only what is alive**. PM2 leaves `pids/<name>-<id>.pid` behind when a
  process is deleted or restarted — on 8x the folder held thirteen files for two processes
  (hermes ×4, ollama ×5, openclaw ×2, paperclip ×2), so listing the files would hand a caller a
  museum instead of an answer. The leftovers are counted in `stale`, and `total` is
  `online + stale` so an operator can still see the difference. (This was a real bug found by
  running the endpoint on the second device.)
- `node_procs` is a `/proc` count of `node` processes, for measuring how much a refresh
  costs (see the Tier-1 numbers in `TASKS.md`).
- It carries **no versions, memory or catalog**. A caller that needs those uses
  `status --fast`; this endpoint exists so a per-unlock poll does not pay for them.
- Stream shape is the same as every other command: `start`, one `data`, `done`.

## Events (NDJSON, one object per line, stdout)

| `t` | Meaning | Fields |
|---|---|---|
| `start` | run begins | `schema`, `action`, `run_id` |
| `preflight` | device gates evaluated | `ok`, `arch`, `mem_mb`, `disk_mb`, `forced` (only when `--force` overrode a capacity gate) |
| `step` | a step changed state | `id`, `state` (`running`/`ok`/`failed`/`skipped`), `title`, `ms` |
| `ask` | engine needs an answer | `id`, `kind` (`confirm`/`text`/`choice`), `title`, `default`/`options` |
| `log` | a line of detail | `step`, `line` |
| `data` | structured result | `kind`, `payload` |
| `done` | run finished | `code`, `skipped[]` |
| `error` | refused or crashed early | `code`, `msg` |

Only these objects appear on stdout. Everything a step prints goes to its own log file
under `~/.droid_ai_toolkit/log/`.

Two things travel as `log` events because a client cannot read those files (Termux's home
is app-private):

- **A refusal says why.** The `preflight` event carries `ok:false`; the sentence after it
  names the arch, memory and disk numbers and any `unmet:` predicates. A client should
  show that line rather than the exit code.
- **A failed step says why.** Before `done`, the last 12 non-empty, ANSI-stripped lines of
  that step's own output are replayed as `log` events with `step` set to the failing step
  id. Without this the stream can only say "that step failed", and the reason
  (`E: Unable to locate package ollama`, `not on PATH: pi`) is invisible to the app.

## Status payload: `services` and `web`

Each `services[]` entry carries the process name, status, restarts, memory, and two
fields the app uses to present a tool rather than a process:

```json
{"name":"n8n-proxy","status":"online","restarts":0,"mem_mb":4,
 "tool":"n8n","internal":true}
```

- `tool` is the catalog tool the process belongs to. Both `n8n` and `n8n-proxy` map to
  `n8n`; `internal` marks the proxy as an implementation detail, so the app does not show
  it as a separate tool.
- `web` is keyed by tool and supplies the address a browser should open. It is present
  while the tool is installed, not only while it runs; the app decides whether Open is
  enabled.

```json
"web": {
  "n8n": {"url":"https://192.0.2.5:8443","setup_password":"…"},
  "paperclip": {"url":"http://127.0.0.1:3100"}
}
```

`setup_password` is present only while n8n has no owner account. The app cannot read the
engine's log, so this is what keeps the one-time password available after the install
banner is dismissed. It is a local, app-private document; do not log it.

## Service actions

Every long-running tool has a `start` and `stop` action, so a card can control it without
knowing PM2's process names:

| tool | start | stop |
| --- | --- | --- |
| OpenClaw | `openclaw.start` | `openclaw.stop` |
| Hermes | `hermes.start` | `hermes.stop` |
| n8n | `n8n.start` (editor + TLS proxy) | `n8n.stop` (both) |
| Paperclip | `paperclip.start` (PostgreSQL + server) | `paperclip.stop` |
| Ollama | `ollama.start` | `ollama.stop` |
| Nanobot | `nanobot.start` | `nanobot.stop` |

Start actions work when there is no PM2 entry, call `pm2 save`, and verify a real process;
they are the recovery path, so they carry no memory gate. A running tool's `start` action is
also its restart: it recreates the PM2 entry rather than relying on `pm2 restart`. Stop
actions save the stopped state so a reboot does not resurrect a tool the user stopped.
`paperclip.start` brings PostgreSQL up itself; `paperclip.stop` leaves the shared database
running. `n8n.start` recreates the proxy because stopping only the editor would leave nginx
answering 502.

The generic `service.start` / `service.stop` / `service.restart` actions still exist for a
PM2 process named by `--arg service=<name>`, but the app does not use them for catalog tools.

## Status payload: `checks`

`status` evaluates every predicate the catalog names in `requires.predicates` and reports
the result:

```json
"checks": { "postgres_running": false, "pkg_available:ollama": true }
```

This is the client-side half of the preflight. Memory and disk are warnings a user may
override with `--force`; an unmet predicate is a refusal, so showing it before the tap is
the difference between a disabled button with a reason and a bare exit 3. A predicate that
cannot be evaluated is reported `false`, which matches the engine's fail-closed behaviour.

## Usage ledger (`~/.droid_ai_toolkit/usage.ndjson`)

Every `--api` command appends one NDJSON line describing what it cost:

```json
{"ts":1795637906646,"cmd":"health","action":"","fast":0,"wall_ms":575,"user_s":0.352,"sys_s":0.244,"node_procs":3}
```

`ts` is epoch **milliseconds**; `wall_ms` is measured inside the command (it excludes the
~0.6 s bash start-up every `--api` call pays); `user_s`/`sys_s` are the shell plus its reaped
children, from bash's `times`; `node_procs` counts live node processes (one `readlink` over
`/proc/*/exe`). `scripts/usage_report.sh [ssh-host]` summarises it, and it is what the
before/after numbers in `TASKS.md` are measured with.

It is a log, not part of the event stream: nothing the app sends or receives references it.

## Status payload: `termux.legacy_global`

```json
"termux": { "legacy_global": { "present": true, "mb": 1252 } }
```

The pre-migration shared pnpm project. `present` decides whether the app offers the cleanup
panel at all; `mb` is what makes removing it worth doing ("12.9 GB"). `mb` is **0 under
`--fast`** on purpose: measuring a multi-gigabyte tree takes seconds on a phone, so only the
panel (which asks for a full read when it needs the number) pays for it.

The cleanup step reports what it removed as a `data` payload, so a client can say it instead
of "done" — the action used to answer "done" while removing nothing on a device that was
already clean:

```json
{"t":"data","kind":"cleanup","payload":{"reclaimed_mb":13200,"shims":812}}
```

`service.cleanup-legacy` declares `requires.predicates: ["legacy_global_present",
"tools_migrated"]`, so on a device where a tool still runs from the legacy folder the refusal
happens in preflight (exit 3, `unmet: tools_migrated`) instead of after the tap.

## Status payload: `termux.boot_script` and `termux.pm2_dump`

```json
"termux": { "boot_installed": true, "boot_script": true,
            "pm2_dump": { "present": true, "count": 1 }, "doze_whitelisted": true }
```

Three separate facts, because "will my services come back after a reboot" needs all of them
and `boot_installed` alone (the Termux:Boot *app*) can be true on a phone that returns to
nothing:

- `boot_script` — `~/.termux/boot/start-pm2.sh` exists **and** is executable (Termux:Boot
  only runs executable files);
- `pm2_dump` — `~/.pm2/dump.pm2` exists, and how many processes `pm2 resurrect` would restore;
- `doze_whitelisted` — the battery-exemption check the app cannot perform itself.

`service.boot` writes the script, runs `pm2 save` and re-checks all three, emitting
`data {boot_app, boot_script, doze_whitelisted, pm2_dump, tested: false}`. `tested` is always
`false`: the engine cannot observe a reboot, so no layer claims one has been verified.

## Live progress (`~/storage/shared/droid-ai/progress.ndjson`)

A background command reports only when it finishes, so a 20–40 minute install showed nothing but
an elapsed timer. Each step transition is therefore also appended to a file both sides can read:

```json
{"run":"1795713610-25493","action":"service.resurrect","index":1,"total":1,
 "step":"resurrect","title":"Resurrect and verify","state":"running","ts":1795713611000}
```

`state` is `running`, `ok`, `failed`, `skipped` or `finished`; the file is truncated at the start
of every run, so a reader never mistakes yesterday's last step for the current one.

It is **best-effort by design**: it needs `termux-setup-storage` in Termux, which the app cannot
grant, and without it every write is a no-op and the app keeps its elapsed-time banner. The app
reads the last line and shows `Step 3 of 7 · Install Pi` inside the running banner. Nothing in
the event stream depends on this file.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | a step failed |
| 2 | usage error |
| 3 | preflight refused (arch, RAM/disk without `--force`, unmet predicate, not Termux) |
| 4 | cancelled — including a destructive action without `--yes` |
| 5 | an `ask` was not answered |
| 137 | a step was SIGKILLed and retries were exhausted |

## Safety semantics

- **Skip only what is idempotent.** A step marked `"idempotent": true` may be skipped
  when its recorded run succeeded **with the same definition** (the state stores a
  fingerprint of the step). Change the spec and the record stops counting.
- **Queries always run.** `status`'s snapshot step is not idempotent, so it re-reads the
  device every time. Skipping it produced a stream with no `data` event, which every
  consumer reads as failure.
- **Uninstalling invalidates the install checkpoint.** A tool's install step is
  idempotent, so its `ok` record would otherwise survive the removal and make the next
  Install a no-op that fails at verify. `step_uninstall_tool` and `step_hermes_uninstall`
  delete `state/<tool>.*.json` for exactly this reason.
- **Presence means either layout.** `tools.installed` is true when the per-tool project
  exists **or** the pre-migration `global/<n>/node_modules/<pkg>` exists *and* the tool's
  bin is on PATH. Devices that never migrated (y6 still serves OpenClaw from `global/5`)
  would otherwise be reported as "Disappeared — its files are gone" while the gateway is
  running; the PATH half is what keeps a removed tool from still counting as installed.
- **Destructive needs `--yes`.** A spec with `"destructive": true` returns exit 4
  without it. The app confirms in a dialog and passes the flag.
- **No answer, no default.** An unanswered `ask` aborts (exit 5). Silence is never
  consent.

## Environment notes the caller must assume

- Termux is the executor: the app cannot touch its files or run its binaries.
- The engine sets `LD_PRELOAD=libtermux-exec.so` and re-execs itself, because Android
  has no `/usr/bin/env` and every shebang script fails without it under `RUN_COMMAND`.
- Results come back through the caller's `PendingIntent` bundle (`result` →
  `stdout`, `stderr`, `exitCode`, `err`, `errmsg`) or a result directory.

## Layout

```text
~/.local/share/pnpm/tools/<tool>/   one pnpm project per tool
~/.local/share/pnpm/store/          shared content store
$PREFIX/bin/<bin>                   exec wrapper into that tool's project
~/.droid_ai_toolkit/state/          per-action checkpoint (step fingerprints)
~/.droid_ai_toolkit/log/            per-run logs
```

## Versioning

`schema` is `1`. A consumer that sees a higher number must refuse rather than guess.
Adding a field is compatible; changing the meaning of an existing one is not.
