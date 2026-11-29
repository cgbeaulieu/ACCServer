# 406 ACC Paddock: live dashboard

A self-updating timing-screen dashboard for the **406 ACC Server** (Assetto Corsa Competizione).
It's the sister of the ARK "Saga of 406" and the Dragonwilds dashboards and works the same way:
a collector on the server PC, a `data.json` pushed to GitHub, and a page on GitHub Pages.

**Live at <https://cgbeaulieu.github.io/ACCServer/>** (repo `cgbeaulieu/ACCServer`, public, published
2026-11-28). The page is unlisted (`noindex`). Everything in this repo is public, so nothing secret
goes in it: `collector\config.ps1` and `collector\state.json` are gitignored, and the server's
passwords live in `C:\ACCServer\cfg`, outside the repo.

**What's on it.** One site, five pages, styled after [w-racingteam.com](https://www.w-racingteam.com/)
(inspired by, not copied: our own "406" wordmark, no WRT names or images). Every page opens with a
black hero and continues in full-width black / red / white bands, each with a giant ghost word behind
its heading; red appears once per page for that page's feature. One set of components is used
everywhere: driver plates (the signature card), selector pills, tiles, one table style, news rows,
session cards, trophies, gold numbers. Each fact is shown in exactly one place; other places only
link to it.

| Page (`#hash`) | Bands | Where the data comes from |
|---|---|---|
| **Home** (`#home`) | Lead story (the newest record, win, PB or milestone, as a headline with the driver's plate) · **Your move** (pick yourself once: your race and hot-lap championship places with ▲▼ since your last visit, tracks to attack with the gap to the car ahead, records you're defending, tracks you haven't driven) · **On track now** (red: track, session, weather, weekend format with the current session ringed, who's on, the record to beat, how to join) · **Paddock news** (PBs, records, wins, debuts and milestones with filters; bursts of PBs fold into one row; NEW marks what arrived since your last visit) · **Pit wall** strip (uptime, boots, hang restarts, backups; opens to the connected + RAM charts) | the server process, its deployed `cfg\*.json`, TCP connections, the server log, result files, collector samples, `..\watch_server.log`, `..\Backups` |
| **Leaderboards** (`#leaderboards/<track>`) | Track picker (live track first; closest-fight and longest-reign shortcuts) · **Track record** (red: time, holder, car, km/h, unbeaten for, best S1-S3 and who holds them, ideal lap) · **The board** (podium plates, track awards, the full board rankable by lap / S1 / S2 / S3 / ideal / consistency, your target under your row, record progression, fastest per car) · **Standings** (white: race championship and hot-lap championship) | valid laps in the result files, per car class |
| **Results** (`#results/<session>`) | Session cards with filters (the newest race is selected) · **Classification** (red: the selected session) · **When we race** (white: weekday x hour heat map and the busiest slot) | result files |
| **Drivers** (`#drivers/<name>`) | The grid of driver plates · **Profile** (red: wins, podiums, poles, sessions, laps, km, hours, valid-lap %, favourites, penalties, PBs per track) · **Head to head** (the profile driver against anyone) · **The garage** (white: every car by laps) | result files |
| **Hall of Fame** (`#hall-of-fame`) | Trophy shelf (winningest, pole sitter, iron man, Mr Clean, track limits enjoyer, purple patch; ties share a trophy) · **Speed trap** (red: fastest laps by average speed) · **The 406 in numbers** (all-time totals) | result files |

The top bar (every page) has the five pages, the server status with "updated X ago", and the **YOU**
chip: pick your name once (saved in that browser only) and your rows light up everywhere and Home
shows your targets. Links from before the redesign (`#lb/<track>`, `#paddock`, `#standings`, `#join`,
`#pitwall` ...) still work. `?demo` shows sample data.

Race championship points are 25-18-15-12-10-8-6-4-2-1 for every race with **at least two cars**
that did a lap. Poles come from qualifying (two or more cars), fastest laps from the race. The
hot-lap championship scores each track's board the same way once two drivers have a time there.
Everything lap-time related is per car class (GT3 never ranks against GT4; class buttons appear
only once more than one class has times). Speed is **average** lap speed (track length ÷ lap
time): ACC's server doesn't log speed-trap or top speed.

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
