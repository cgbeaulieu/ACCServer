# 406 ACC Paddock: live dashboard

A self-updating timing-screen dashboard for the **406 ACC Server** (Assetto Corsa Competizione).
It's the sister of the ARK "Saga of 406" and the Dragonwilds dashboards and works the same way:
a collector on the server PC, a `data.json` pushed to GitHub, and a page on GitHub Pages.

**Live at <https://cgbeaulieu.github.io/ACCServer/>** (repo `cgbeaulieu/ACCServer`, public, published
2026-11-28). The page is unlisted (`noindex`). Everything in this repo is public, so nothing secret
goes in it: `collector\config.ps1` and `collector\state.json` are gitignored, and the server's
passwords live in `C:\ACCServer\cfg`, outside the repo.

**What's on it.** Two tabs, with one rule so nothing shows up twice: **Paddock** is the server,
races, people and history; **Leaderboards** is anything ranked by lap time.

Paddock, top to bottom:

| Section | Where the data comes from |
|---|---|
| Top bar (both tabs): server status + "updated X ago" | the server process, the UDP ping, `data.json`'s timestamp |
| Live status: track (links to its leaderboard), session, weather, format, running time, how many are connected | the server process, its deployed `cfg\*.json`, TCP connections to the game port |
| On the server now (names) | join/leave lines in the server log (see "Tuning" below) |
| Hot laps strip: the current track's record and holder, the one link across to Leaderboards | per-track boards, see "Leaderboards" below |
| Results (last 15 sessions, full classification; the newest race opens) | `server\results\*.json` |
| Race championship (points, wins, podiums, poles, fastest laps, form) | result files |
| Chronicle (wins, debuts, lap/km milestones) | worked out from the result files in order |
| Drivers (race points, wins, podiums, poles, sessions, laps, km, hours, valid-lap %, PBs per track linking to each board) | result files |
| Honours (winningest, pole sitter, iron man, Mr Clean, track limits enjoyer, purple patch; ties share a title) | result files |
| Garage, When we race, The ledger (all-time totals) | result files |
| Pit wall (uptime, boots, hang restarts, backups, connected + RAM charts) | collector samples, archived logs, `..\watch_server.log`, `..\Backups` |

Race championship points are 25-18-15-12-10-8-6-4-2-1 for every race with **at least two cars**
that did a lap. Poles come from qualifying (two or more cars), fastest laps from the race.

## Leaderboards (`#lb`)

The second tab in the top bar (<https://cgbeaulieu.github.io/ACCServer/#lb>, or `#lb/<track>` for
one track, e.g. `#lb/spa`) is the crew's competition page. Its look borrows from
[w-racingteam.com](https://www.w-racingteam.com/): black, red and white full-width bands, giant
ghosted words behind the headings, countdown-style tiles and stacked driver cards. Everything is
worked out from valid laps in the result files, per car class (GT3 never ranks against GT4; class
buttons appear only once more than one class has times).

| Band | What it shows |
|---|---|
| Hero | PBs and records set this week, days the oldest record has stood, the closest P1-P2 gap anywhere (both click through to that track), an **"I am"** picker (remembered per browser: highlights your rows, sets your head-to-head and "Your target") and the track picker showing every track's record and holder. The server's current track comes first, with a live dot. |
| Track record (red) | Record time, holder, car, average km/h, how long it has stood (days/hours/minutes), who it was taken from, the best S1/S2/S3 with who holds each, and the best sectors combined |
| Hot lap leaderboard | "Your target" (gap to the driver ahead and to the record), a top-3 podium, track awards (closest battle, most improved, metronome, most laps here), the full board rankable by lap, S1, S2, S3, ideal lap or consistency, the record's progression over time, and the fastest lap per car model |
| Hot lap championship (white) | Each track's board scored 25-18-15-12-10-8-6-4-2-1 once two drivers have a time there; records held, sector crowns, pace (average % of each record) and every driver's place on every track |
| Fresh times | The latest PBs and records with deltas and places gained (`pbs` in `data.json`, last 80) |
| Speed trap (red) | Fastest laps by **average** speed (track length ÷ lap time). ACC's server doesn't log speed-trap or top speed, so this is the honest stand-in. |
| Head to head | Any two drivers across every shared track: tracks and sectors won, average gap, per-track diverging bars |

Definitions: a **valid** lap is one ACC didn't invalidate (no cutting). Sectors are each driver's
best S1/S2/S3 at that track from any valid lap; the ideal lap adds them up. Consistency is the
standard deviation of a driver's best run of 5+ **steady** laps (valid and within 107% of that
run's best). A PB's places are worked out at the end of its
session (before → after), and only a session's fastest lap can take a record, since the result
file doesn't say who set their lap first.

## How it works

ACC has **no RCON**, so the collector reads what the server leaves on disk:

```
server\results\*.json ──┐
..\Backups\*\results ───┤
server\log\server.log ──┼─► collector\collect.ps1 ─► data.json ─► git push ─► GitHub Pages ─► index.html
..\logs\server_*.log ───┤        (every 5 min)        (state.json keeps the history)
process, TCP, UDP ping ─┘
```

- **Result files** (`dumpLeaderboards: 1` in `C:\ACCServer\cfg\settings.json`) are written once
  per session, when it ends. They are UTF-16 LE and repeat `"sessionType"`, so the collector reads
  them with .NET's JavaScriptSerializer rather than `ConvertFrom-Json`. Sessions nobody drove in are
  skipped. Laps are summed per driver per session ("stints") in `state.json`, which keeps it small;
  each stint also keeps its clean lap times (`cl`) for the consistency stat.
- **Logs**: ACC keeps one `log\server.log` and overwrites it each boot.
  `C:\ACCServer\backup_saves.ps1` archives each run's log to `C:\ACCServer\logs\server_<boot time>.log`.
  Each log line starts with milliseconds since boot, so line time = boot time + that offset. The
  server writes its log in bursts, so names under "On the server now" can lag a few minutes. The
  connected **count** comes from live TCP connections and is always current.
- **Privacy**: Steam IDs never leave this PC. ACC profile names are often real names, so drivers
  show as "First L." by default. Change that with `NameStyle` / `Aliases` in `collector\config.ps1`.
  The join password is not on the page. Join/leave times (`presence` in `state.json`) stay on this
  PC too: the page doesn't show them, so they aren't published in `data.json`.

`collector\state.json` is the long-term history. Don't delete it (if you do, `-Rebuild` re-reads
every result file still in `server\results` and the backups).

## Preview it on this PC

```powershell
powershell -ExecutionPolicy Bypass -File C:\ACCServer\Dashboard\serve.ps1
```
Open <http://localhost:8407/> for the real data, or <http://localhost:8407/?demo> for sample data
(`collect.ps1 -Offline` regenerates `data.sample.json` from fake result files run through the real
parser). Port 8407, because the Dragonwilds preview uses 8406.

## One-time setup (all done 2026-11-28)

1. **GitHub repo:** `cgbeaulieu/ACCServer` (public, like `Dragonwilds-Dashboard`).
2. **Pushed this folder** as `main` (`origin` = `https://github.com/cgbeaulieu/ACCServer.git`; Git
   Credential Manager holds the login, same as the other dashboards).
3. **Pages:** Settings → Pages → Deploy from a branch → `main` / root.
4. **Config:** `collector\config.ps1` has `Push = $true`.
5. **Schedule:** `collector\install-collector-task.ps1` registered
   **"406 ACC Dashboard Collector"** every 5 minutes with absolute paths and "Start in" set, under
   `conhost.exe --headless` so no window pops up. Last Run Result always reads 0 that way, so check
   that `collector\state.json` keeps updating instead.

It pushes at most every ~10 minutes (GitHub Pages' soft limit is ~10 builds an hour), and right
away when a new session result comes in.

## Collector switches

| Command | What it does |
|---|---|
| `collect.ps1` | Normal run: read results + logs, check the server, write `data.json`, push if `Push = $true` |
| `collect.ps1 -NoPush` | Same, but never pushes |
| `collect.ps1 -Offline` | Writes sample data to `data.sample.json` for `?demo` |
| `collect.ps1 -TestLog <file>` | Parses one server log and prints joins, leaves, session and unrecognised lines. Use this for tuning |
| `collect.ps1 -Rebuild` | Forgets parsed history and re-reads every result file and log still on disk (keeps the 7-day samples) |

## Tuning after the first real session

Everything from result files follows ACC's documented format (ServerAdminHandbook.pdf, VIII) and
was checked against this server's own files. The **join/leave log lines** were written from known
ACC server output but haven't been seen on this server yet, because nobody had joined when it was
built (2026-11-28):

- Joins: `New connection request: id <n> <name> S<steam64> on car model <m>`
- Leaves: `Removing dead connection <n>`, `... car disconnect ... connection <n>`, or
  `Car <carId> has no driving connection anymore`

Any line that mentions connections, drivers, kicks, bans or laps and doesn't match lands once in
`collector\unparsed.log`. After the first session, run
`collect.ps1 -TestLog C:\ACCServer\logs\<that run's log>` and adjust `$rxReq` / `$rxDead` /
`$rxDisc` / `$rxNoDrv` in `collect.ps1` if needed. Only "On the server now" and the time-on-server
data depend on this. Everything else comes from result files.
