<#
============================================================
  406 ACC Dashboard collector
  Runs on the SERVER PC (Task Scheduler, every 5 minutes).

  ACC has no RCON, so instead of asking the server we read what it
  leaves on disk, plus a couple of live checks:
    - server\results\*.json  -> every finished session: classification,
                                every lap (time, sectors, valid?), penalties.
                                This is where almost everything comes from.
    - ..\Backups\Backup_*\results -> same files, in case the live folder
                                is ever cleared
    - server\log\server.log + ..\logs\server_*.log
                             -> joins / leaves (who was on, and for how long)
    - the server process, TCP connections to the game port, the UDP
      ping (same one the hang watcher uses) -> live status
  Everything is accumulated in state.json (the server keeps one log and
  overwrites it every boot) and published as ..\data.json.

  Privacy: Steam IDs never leave this PC. Drivers are shown by name
  ("First L." by default, see config.ps1 NameStyle / Aliases).

  Switches:
    -NoPush      write data.json but don't git push
    -Offline     write sample data to data.sample.json (page: ?demo)
    -Rebuild     forget everything parsed and re-read all results + logs
    -TestLog <f> parse one server log and print what it finds (for tuning)
============================================================
#>
param(
  [switch]$Offline,
  [switch]$NoPush,
  [switch]$Rebuild,
  [string]$TestLog
)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Web.Extensions
$Here      = $PSScriptRoot
$Root      = Split-Path -Parent $Here                 # the Dashboard folder (git repo)
$DataFile  = Join-Path $Root "data.json"
$StateFile = Join-Path $Here "state.json"
$Unparsed  = Join-Path $Here "unparsed.log"

# ---------------- config ----------------
$Config = @{
  ServerRoot = "C:\ACCServer"
  Title      = "406 ACC"
  NameStyle  = "first-initial"     # first-initial | full | first | short
  Aliases    = @{}                 # @{ "S7656119xxxxxxxxx" = "Soop" }  (Steam64 with the S)
  Push       = $false
}
$cfgPath = Join-Path $Here "config.ps1"
if (Test-Path $cfgPath) { . $cfgPath }

$Server     = Join-Path $Config.ServerRoot "steamcmd\steamapps\common\Assetto Corsa Competizione Dedicated Server\server"
$ResultsDir = Join-Path $Server "results"
$LiveLog    = Join-Path $Server "log\server.log"
$LogArchive = Join-Path $Config.ServerRoot "logs"
$Backups    = Join-Path $Config.ServerRoot "Backups"
$WatchLog   = Join-Path $Config.ServerRoot "watch_server.log"
$ProcName   = "accServer"
$KeepSamplesDays = 7
$NoTime     = 2147483647            # ACC's "no time" (int max)
$Points     = @(25, 18, 15, 12, 10, 8, 6, 4, 2, 1)

# Track keys -> display name + length (km). Keys from ServerAdminHandbook.pdf IX.1.
$TrackInfo = @{
  monza=@("Monza",5.793); zolder=@("Zolder",4.011); brands_hatch=@("Brands Hatch",3.908)
  silverstone=@("Silverstone",5.891); paul_ricard=@("Paul Ricard",5.770); misano=@("Misano",4.226)
  spa=@("Spa-Francorchamps",7.004); nurburgring=@(("N" + [char]0xFC + "rburgring"),5.137); barcelona=@("Barcelona",4.657)
  hungaroring=@("Hungaroring",4.381); zandvoort=@("Zandvoort",4.259); kyalami=@("Kyalami",4.522)
  mount_panorama=@("Mount Panorama",6.213); suzuka=@("Suzuka",5.807); laguna_seca=@("Laguna Seca",3.602)
  imola=@("Imola",4.909); oulton_park=@("Oulton Park",4.307); donington=@("Donington Park",4.020)
  snetterton=@("Snetterton",4.779); cota=@("COTA",5.513); indianapolis=@("Indianapolis",4.167)
  watkins_glen=@("Watkins Glen",5.552); valencia=@("Valencia",4.005); nurburgring_24h=@("Nordschleife 24h",25.378)
  red_bull_ring=@("Red Bull Ring",4.318)
}
function Track-Name([string]$k) { if ($TrackInfo.ContainsKey($k)) { $TrackInfo[$k][0] } else { $k } }
function Track-Km([string]$k)   { if ($TrackInfo.ContainsKey($k)) { [double]$TrackInfo[$k][1] } else { 0.0 } }
# Car model -> ACC car group (same names as settings.json carGroup), so the leaderboards
# never rank a GT4 lap against a GT3 one. Model numbers from ServerAdminHandbook.pdf IX.3.
function Car-Class([int]$m) {
  if ($m -ge 50 -and $m -le 61) { return "GT4" }
  if ($m -ge 80 -and $m -le 86) { return "GT2" }
  if ($m -eq 27) { return "TCX" }
  if (@(9, 18, 26, 28, 29) -contains $m) { return "GTC" }
  return "GT3"
}

function Iso([datetime]$d) { $d.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ") }
function UnixMs([datetime]$d) { [DateTimeOffset]::new($d.ToUniversalTime()).ToUnixTimeMilliseconds() }
function ParseIso([string]$s) { [datetime]::Parse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
function Ms($v) { if ($null -eq $v) { return $null }; $n = [int64]$v; if ($n -le 0 -or $n -ge $NoTime) { return $null }; return $n }
# Safe "o.k": works on JavaScriptSerializer's Dictionary[string,object] (whose indexer throws
# on a missing key), on hashtables / ordered dictionaries, and on plain objects.
function Get($o, [string]$k) {
  if ($null -eq $o) { return $null }
  if ($o -is [Collections.Generic.IDictionary[string, object]]) { $v = $null; if ($o.TryGetValue($k, [ref]$v)) { return $v }; return $null }
  if ($o -is [Collections.IDictionary]) { return $o[$k] }
  return $o.$k
}

$Json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$Json.MaxJsonLength = [int]::MaxValue
$Json.RecursionLimit = 256

# ================= reading ACC files =================
# ACC writes UTF-16 LE (results: no BOM) and repeats "sessionType" at the top level.
# JavaScriptSerializer keeps the last duplicate instead of failing like ConvertFrom-Json.
function Read-AccText([string]$path) {
  $b = [IO.File]::ReadAllBytes($path)
  if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return [Text.Encoding]::Unicode.GetString($b, 2, $b.Length - 2) }
  if ($b.Length -ge 2 -and $b[1] -eq 0) { return [Text.Encoding]::Unicode.GetString($b) }
  if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return [Text.Encoding]::UTF8.GetString($b, 3, $b.Length - 3) }
  return [Text.Encoding]::UTF8.GetString($b)
}

function Remember-Driver($x, $names) {
  $id = [string](Get $x "playerId"); if (-not $id) { return $null }
  $names[$id] = @{ first = [string](Get $x "firstName"); last = [string](Get $x "lastName"); short = [string](Get $x "shortName") }
  return $id
}

# One result file -> compact session record (or $null if nobody drove).
# Laps are summed per car + driver ("stints"): count, valid count, time, best valid
# lap with its sectors, and the best of each sector. That is all the stats need, and it
# keeps state.json small however many laps the crew drives.
function Read-Result([string]$path) {
  $name = [IO.Path]::GetFileNameWithoutExtension($path)
  $m = [regex]::Match($name, '^(\d{6})_(\d{6})_(\w+)$')
  if (-not $m.Success) { return $null }
  $t = [datetime]::ParseExact($m.Groups[1].Value + $m.Groups[2].Value, "yyMMddHHmmss", [Globalization.CultureInfo]::InvariantCulture)  # server local time
  $d = $Json.DeserializeObject((Read-AccText $path))
  $sr = Get $d "sessionResult"
  $lines = @(Get $sr "leaderBoardLines")
  if ($lines.Count -eq 0) { return $null }
  $type = [string](Get $d "sessionType"); if ($type -eq "FP") { $type = "P" }
  $names = @{}
  $cars = New-Object System.Collections.ArrayList
  $pos = 0
  foreach ($ln in $lines) {
    $pos++
    $car = Get $ln "car"; $tm = Get $ln "timing"
    $drv = @(); foreach ($x in @(Get $car "drivers")) { $id = Remember-Driver $x $names; if ($id) { $drv += $id } }
    [void]$cars.Add([ordered]@{
      pos = $pos; carId = [int](Get $car "carId"); num = [int](Get $car "raceNumber"); model = [int](Get $car "carModel")
      cup = [int](Get $car "cupCategory"); drivers = $drv
      best = (Ms (Get $tm "bestLap")); total = (Ms (Get $tm "totalTime")); laps = [int](Get $tm "lapCount")
      miss = [int](Get $ln "missingMandatoryPitstop")
    })
  }
  $agg = [ordered]@{}
  $validLaps = @{}
  foreach ($l in @(Get $d "laps")) {
    if (-not $l) { continue }
    $cid = [int](Get $l "carId"); $di = [int](Get $l "driverIndex"); $k = "$cid|$di"
    if (-not $agg.Contains($k)) { $agg[$k] = [ordered]@{ car = $cid; di = $di; laps = 0; valid = 0; ms = [int64]0; best = $null; bs = @($null, $null, $null); sec = @($null, $null, $null); cl = @() }; $validLaps[$k] = New-Object System.Collections.ArrayList }
    $a = $agg[$k]; $ms = Ms (Get $l "laptime"); $sp = @(Get $l "splits")
    $a.laps++; if ($ms) { $a.ms += [int64]$ms }
    if ([bool](Get $l "isValidForBest") -and $ms) {
      $a.valid++; [void]$validLaps[$k].Add([int64]$ms)
      if (-not $a.best -or $ms -lt $a.best) { $a.best = $ms; $a.bs = @((Ms $sp[0]), (Ms $sp[1]), (Ms $sp[2])) }
      for ($i = 0; $i -lt 3; $i++) { $v = Ms $sp[$i]; if ($v -and (-not $a.sec[$i] -or $v -lt $a.sec[$i])) { $a.sec[$i] = $v } }
    }
  }
  # "Clean" laps for the consistency stat: valid and within 107% of that stint's best,
  # so a lap lost in traffic or a spin doesn't count against anyone.
  foreach ($k in @($agg.Keys)) {
    $a = $agg[$k]; if (-not $a.best) { continue }
    $cut = [int64]$a.best * 1.07
    $a.cl = @($validLaps[$k] | Where-Object { $_ -le $cut })
  }
  $pens = New-Object System.Collections.ArrayList
  foreach ($kind in "penalties", "post_race_penalties") {
    foreach ($p in @(Get $d $kind)) {
      if (-not $p) { continue }
      [void]$pens.Add(@([int](Get $p "carId"), [int](Get $p "driverIndex"), [string](Get $p "reason"), [string](Get $p "penalty"), [int](Get $p "penaltyValue"), [int](Get $p "violationInLap"), $(if ($kind -eq "post_race_penalties") { 1 } else { 0 })))
    }
  }
  return [ordered]@{
    id = $name; t = (Iso $t); type = $type; track = [string](Get $d "trackName"); wet = [int](Get $sr "isWetSession")
    best = (Ms (Get $sr "bestlap")); cars = @($cars); stints = @($agg.Values); pens = @($pens)
    drivers = $names   # names as they were in this session
  }
}

# ================= server log =================
# Every line is "<ms since boot>: <text>". The server keeps one log\server.log and
# overwrites it on boot; backup_saves.ps1 archives each run's log as
# logs\server_<boot time>.log, so a line's time is that boot time + its ms.
$rxLine = [regex]'^(\d+):\s?(.*)$'
# Join/leave lines (format from ACC server logs; verify against unparsed.log after the
# first real session and adjust here if needed).
$rxReq  = [regex]'New connection request: id (\d+) (.+?) (S\d{10,20}) on car model (\d+)'
$rxCar  = [regex]'Creating new car connection: carId (\d+), carModel (\d+), raceNumber #(\d+)'
$rxDead = [regex]'(?i)Removing dead connection (\d+)'
$rxDisc = [regex]'(?i)car disconnect.*?connection (\d+)'
$rxNoDrv= [regex]'(?i)Car (\d+) has no driving connection anymore'
$rxPhase= [regex]'Detected sessionPhase <(.+?)> -> <(.+?)> \((\w+)\)'
$rxSess = [regex]'Session changed: (\w+) -> (\w+)'
$rxLobby= [regex]'Updated lobby with (\d+) drivers'
$rxTrack= [regex]'^Track (\S+) was set'
$rxBuild= [regex]'Server starting with version (\d+)'
$rxLook = [regex]'(?i)connect|driver|kick|\bban|disqualif|\blap\b'
$rxIgnore = [regex]'(?i)lobby|TCP connect returns|TCPQueue|pakSizeMax'

function Parse-Log([string]$path, [datetime]$boot) {
  $out = @{ joins = New-Object System.Collections.ArrayList; leaves = New-Object System.Collections.ArrayList
            phase = $null; session = $null; lobby = $null; track = $null; build = $null; lastMs = 0; unknown = New-Object System.Collections.ArrayList }
  if (-not (Test-Path -LiteralPath $path)) { return $out }
  $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite,Delete')
  try { $rd = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8); $text = $rd.ReadToEnd() } finally { $fs.Close() }
  $conn = @{}; $carConn = @{}; $lastReq = $null
  foreach ($raw in ($text -split "`r?`n")) {
    $m = $rxLine.Match($raw); if (-not $m.Success) { continue }
    $ms = [int64]$m.Groups[1].Value; $s = $m.Groups[2].Value
    $out.lastMs = [Math]::Max($out.lastMs, $ms)
    $t = Iso ($boot.AddMilliseconds($ms))
    $x = $rxReq.Match($s)
    if ($x.Success) {
      $c = $x.Groups[1].Value; $conn[$c] = @{ name = $x.Groups[2].Value.Trim(); id = $x.Groups[3].Value; model = [int]$x.Groups[4].Value }; $lastReq = $c
      [void]$out.joins.Add(@{ t = $t; id = $x.Groups[3].Value; name = $x.Groups[2].Value.Trim(); model = [int]$x.Groups[4].Value }); continue
    }
    $x = $rxCar.Match($s); if ($x.Success) { if ($lastReq) { $carConn[$x.Groups[1].Value] = $lastReq }; continue }
    $gone = $null
    $x = $rxDead.Match($s); if ($x.Success) { $gone = $x.Groups[1].Value }
    if (-not $gone) { $x = $rxDisc.Match($s); if ($x.Success) { $gone = $x.Groups[1].Value } }
    if (-not $gone) { $x = $rxNoDrv.Match($s); if ($x.Success -and $carConn.ContainsKey($x.Groups[1].Value)) { $gone = $carConn[$x.Groups[1].Value] } }
    if ($gone) { if ($conn.ContainsKey($gone)) { [void]$out.leaves.Add(@{ t = $t; id = $conn[$gone].id }); $conn.Remove($gone) }; continue }
    $x = $rxPhase.Match($s); if ($x.Success) { $out.phase = $x.Groups[2].Value; $out.session = $x.Groups[3].Value; continue }
    $x = $rxSess.Match($s);  if ($x.Success) { $out.session = $x.Groups[2].Value; continue }
    $x = $rxLobby.Match($s); if ($x.Success) { $out.lobby = [int]$x.Groups[1].Value; continue }
    $x = $rxTrack.Match($s); if ($x.Success) { $out.track = $x.Groups[1].Value; continue }
    $x = $rxBuild.Match($s); if ($x.Success) { $out.build = $x.Groups[1].Value; continue }
    if ($rxLook.IsMatch($s) -and -not $rxIgnore.IsMatch($s)) { [void]$out.unknown.Add($s) }
  }
  return $out
}

# Boot time of an archived log, from its name (server_yyyy-MM-dd_HH-mm-ss.log, local time).
function Log-Boot([string]$path) {
  $m = [regex]::Match([IO.Path]::GetFileName($path), 'server_(\d{4}-\d\d-\d\d)_(\d\d)-(\d\d)-(\d\d)\.log$')
  if (-not $m.Success) { return $null }
  return [datetime]::ParseExact(("{0} {1}:{2}:{3}" -f $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value, $m.Groups[4].Value), "yyyy-MM-dd HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
}

if ($TestLog) {
  $r = Parse-Log $TestLog ((Get-Item -LiteralPath $TestLog).LastWriteTime)
  Write-Host ("build {0}  track {1}  session {2}  phase {3}  lobby {4}  last line at {5:N1} s" -f $r.build, $r.track, $r.session, $r.phase, $r.lobby, ($r.lastMs / 1000))
  Write-Host "joins:";  $r.joins  | ForEach-Object { Write-Host ("  {0}  {1} (car model {2})" -f $_.t, $_.name, $_.model) }
  Write-Host "leaves:"; $r.leaves | ForEach-Object { Write-Host ("  {0}  {1}" -f $_.t, $_.id) }
  Write-Host "unrecognised connection/lap lines:"; $r.unknown | Select-Object -Unique | ForEach-Object { Write-Host "  $_" }
  exit 0
}

# ================= sample data (-Offline) =================
# Writes fake ACC result files (UTF-16 LE, duplicate sessionType and all) and runs them
# through the real parser, so ?demo exercises the same code path as the live data.
function New-SampleResults([string]$dir) {
  if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
  New-Item -ItemType Directory -Path $dir | Out-Null
  $rng = New-Object Random 406
  $crew = @(
    @{ id="S76561190000000001"; f="Rick";    l="Redline"; s="RED"; car=32; skill=0.000 },
    @{ id="S76561190000000002"; f="Lola";    l="Lockup";  s="LOL"; car=34; skill=0.004 },
    @{ id="S76561190000000003"; f="Gina";    l="Gravel";  s="GRV"; car=30; skill=0.007 },
    @{ id="S76561190000000004"; f="Benny";   l="Brakes";  s="BRK"; car=33; skill=0.011 },
    @{ id="S76561190000000005"; f="Max";     l="Throttle";s="MXT"; car=25; skill=0.016 },
    @{ id="S76561190000000006"; f="Pat";     l="Apex";    s="APX"; car=31; skill=0.024 })
  $base = @{ spa=137600; monza=107300; silverstone=118200; brands_hatch=83900; nurburgring=114200; misano=93300; barcelona=103900; zandvoort=95800 }
  $order = @("spa","spa","monza","silverstone","spa","brands_hatch","nurburgring","monza","misano","spa","barcelona","zandvoort")
  $day = (Get-Date).Date.AddDays(-26)
  $wk = 0
  foreach ($tk in $order) {
    $wk++; $day = $day.AddDays($rng.Next(1, 4)); $clock = $day.AddHours(19 + $rng.Next(0, 3)).AddMinutes($rng.Next(0, 50))
    $wet = [int]($rng.NextDouble() -lt 0.15)
    $field = @($crew | Where-Object { $rng.NextDouble() -lt 0.85 }); if ($field.Count -lt 3) { $field = $crew[0..3] }
    foreach ($st in @(@("FP", 20), @("Q", 10), @("R", 20))) {
      $type = $st[0]; $mins = $st[1]; $clock = $clock.AddMinutes($mins + 3)
      $lt = $base[$tk] * $(if ($wet) { 1.09 } else { 1.0 })
      $nLaps = [int][Math]::Floor($mins * 60000 / $lt)
      $carsOut = @(); $lapsOut = @(); $pensOut = @(); $cid = 1000
      foreach ($p in $field) {
        $form = ($rng.NextDouble() - 0.5) * 0.016
        $cid++
        $myLaps = if ($type -eq "R") { $nLaps } else { [Math]::Max(2, $nLaps - $rng.Next(0, 4)) }
        $tot = 0; $best = $NoTime; $bs = @($NoTime, $NoTime, $NoTime)
        for ($i = 0; $i -lt $myLaps; $i++) {
          $pace = $lt * (1 + $p.skill + $form + ($rng.NextDouble() * 0.018) - (0.002 * $wk / 12)) + $(if ($i -eq 0 -and $type -eq "R") { 6500 } elseif ($i -eq 0) { 25000 } else { 0 })
          if ($rng.NextDouble() -lt 0.04) { $pace += 9000 + $rng.Next(0, 14000) }   # off / traffic
          $ms = [int]$pace; $s1 = [int]($ms * 0.29 + $rng.Next(-300, 300)); $s2 = [int]($ms * 0.44 + $rng.Next(-300, 300)); $s3 = $ms - $s1 - $s2
          $valid = ($i -gt 0) -and ($rng.NextDouble() -gt 0.12)
          if ($valid -and $ms -lt $best) { $best = $ms }
          if ($valid) { if ($s1 -lt $bs[0]) { $bs[0] = $s1 }; if ($s2 -lt $bs[1]) { $bs[1] = $s2 }; if ($s3 -lt $bs[2]) { $bs[2] = $s3 } }
          $tot += $ms
          $lapsOut += [ordered]@{ carId = $cid; driverIndex = 0; laptime = $ms; isValidForBest = $valid; splits = @($s1, $s2, $s3) }
        }
        if ($type -eq "R" -and $rng.NextDouble() -lt 0.22) {
          $reason = @("Cutting", "PitSpeeding", "Cutting", "IgnoredDriveThrough")[$rng.Next(0, 4)]
          $pensOut += [ordered]@{ carId = $cid; driverIndex = 0; reason = $reason; penalty = $(if ($reason -eq "PitSpeeding") { "StopAndGo_10" } else { "DriveThrough" }); penaltyValue = 3; violationInLap = $rng.Next(1, [Math]::Max(2, $myLaps)); clearedInLap = 0 }
          $tot += 25000
        }
        $carsOut += [ordered]@{ car = [ordered]@{ carId = $cid; raceNumber = 10 + [int]$p.s[0] % 80; carModel = $p.car; cupCategory = 0; teamName = ""; drivers = @([ordered]@{ firstName = $p.f; lastName = $p.l; shortName = $p.s; playerId = $p.id }) }
          currentDriver = [ordered]@{ firstName = $p.f; lastName = $p.l; shortName = $p.s; playerId = $p.id }; currentDriverIndex = 0
          timing = [ordered]@{ lastLap = 0; lastSplits = @(0,0,0); bestLap = $best; bestSplits = $bs; totalTime = $tot; lapCount = $myLaps; lastSplitId = 0 }
          missingMandatoryPitstop = 0; driverTotalTimes = @(0.0) }
      }
      $sorted = if ($type -eq "R") { @($carsOut | Sort-Object { -$_.timing.lapCount }, { $_.timing.totalTime }) } else { @($carsOut | Sort-Object { $_.timing.bestLap }) }
      $sb = ($sorted | ForEach-Object { $_.timing.bestLap } | Measure-Object -Minimum).Minimum
      $doc = [ordered]@{ sessionType = $type; trackName = $tk; sessionIndex = 0; raceWeekendIndex = 0; metaData = "406"; serverName = "406 ACC Server"
        sessionResult = [ordered]@{ bestlap = $sb; bestSplits = @(0,0,0); isWetSession = $wet; type = 1; leaderBoardLines = $sorted }
        laps = $lapsOut; penalties = $pensOut; post_race_penalties = @() }
      $txt = ($doc | ConvertTo-Json -Depth 10) -replace '^\{', ('{' + "`r`n" + '    "sessionType": "' + $type + '",')
      [IO.File]::WriteAllText((Join-Path $dir ("{0}_{1}.json" -f $clock.ToString("yyMMdd_HHmmss"), $type)), $txt, (New-Object Text.UnicodeEncoding($false, $false)))
    }
  }
  return $crew
}

# ================= state =================
function Load-State {
  $empty = @{ v = 1; sessions = @{}; seen = @{}; names = @{}; logs = @{}; presence = @(); samples = @(); unknown = @(); boots = @{} }
  if ($Rebuild -or $Offline -or -not (Test-Path $StateFile)) {
    if ($Rebuild -and (Test-Path $StateFile)) { $o = $Json.DeserializeObject([IO.File]::ReadAllText($StateFile)); $empty.samples = @($o["samples"]) }
    return $empty
  }
  $o = $Json.DeserializeObject([IO.File]::ReadAllText($StateFile))
  foreach ($k in @($empty.Keys)) { if ($o.ContainsKey($k) -and $null -ne $o[$k]) { $empty[$k] = $o[$k] } }
  # Dictionaries come back as Dictionary[string,object]; make the ones we add to into hashtables.
  foreach ($k in "sessions", "seen", "names", "logs", "boots") { $h = @{}; foreach ($kk in @($empty[$k].Keys)) { $h[$kk] = $empty[$k][$kk] }; $empty[$k] = $h }
  return $empty
}
$state = Load-State
$unknownSeen = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($u in @($state.unknown)) { [void]$unknownSeen.Add([string]$u) }
$newUnknown = New-Object System.Collections.ArrayList

# ================= results =================
$resultDirs = @()
if ($Offline) {
  $sampleDir = Join-Path $env:TEMP "acc406-sample-results"
  $null = New-SampleResults $sampleDir
  $resultDirs = @($sampleDir)
} else {
  if (Test-Path $ResultsDir) { $resultDirs += $ResultsDir }
  if (Test-Path $Backups) { $resultDirs += @(Get-ChildItem -LiteralPath $Backups -Directory -Filter "Backup_*" | Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName "results" } | Where-Object { Test-Path $_ }) }
}
$newSessions = 0
foreach ($dir in $resultDirs) {
  foreach ($f in Get-ChildItem -LiteralPath $dir -Filter "*.json" -File) {
    $key = $f.BaseName
    if ($state.sessions.ContainsKey($key) -or $state.seen.ContainsKey($key)) { continue }
    # A session file is written once, when the session ends; skip one that is still very fresh
    # in case we caught it mid-write (it will be read on the next run).
    if (-not $Offline -and ((Get-Date) - $f.LastWriteTime).TotalSeconds -lt 20) { continue }
    try { $s = Read-Result $f.FullName } catch { Write-Host "Skipping unreadable result $($f.Name): $($_.Exception.Message)"; continue }
    if ($s) { $state.sessions[$key] = $s; $newSessions++ } else { $state.seen[$key] = 1 }
  }
}
# Latest known name per driver (from every session, oldest first so the newest wins).
$sessList = @($state.sessions.Values | Sort-Object { $_.t })
foreach ($s in $sessList) { $dd = $s.drivers; foreach ($k in @($dd.Keys)) { $state.names[$k] = $dd[$k] } }

# ---- display names (never Steam IDs) ----
$Display = @{}
function Make-Name([string]$id) {
  if ($Config.Aliases -and $Config.Aliases.ContainsKey($id)) { return [string]$Config.Aliases[$id] }
  $n = $state.names[$id]
  $first = ([string](Get $n "first")).Trim(); $last = ([string](Get $n "last")).Trim(); $short = ([string](Get $n "short")).Trim()
  switch ($Config.NameStyle) {
    "full"  { $v = ("$first $last").Trim() }
    "first" { $v = $first }
    "short" { $v = $short }
    default { $v = if ($last) { "$first $($last.Substring(0,1))." } else { $first } }
  }
  if (-not $v) { $v = if ($short) { $short } else { "Driver" } }
  return $v
}
$used = @{}
foreach ($id in @($state.names.Keys | Sort-Object)) {
  $v = Make-Name $id; $base = $v; $i = 2
  while ($used.ContainsKey($v)) { $v = "$base ($i)"; $i++ }
  $used[$v] = 1; $Display[$id] = $v
}
function DN([string]$id) { if ($Display.ContainsKey($id)) { $Display[$id] } else { "Driver" } }
function Short([string]$id) { $n = $state.names[$id]; $s = [string](Get $n "short"); if ($s) { $s.ToUpper() } else { (DN $id).Substring(0, [Math]::Min(3, (DN $id).Length)).ToUpper() } }

# ================= logs: joins / leaves =================
$liveProc = if ($Offline) { $null } else { Get-Process -Name $ProcName -ErrorAction SilentlyContinue | Select-Object -First 1 }
$liveInfo = $null
if (-not $Offline) {
  if (Test-Path $LogArchive) {
    foreach ($f in Get-ChildItem -LiteralPath $LogArchive -File -Filter "server_*.log") {
      $boot = Log-Boot $f.FullName; if (-not $boot) { continue }
      $state.boots[(Iso $boot)] = 1
      if ($state.logs.ContainsKey($f.Name)) { continue }
      $r = Parse-Log $f.FullName $boot
      foreach ($j in $r.joins)  { $state.presence += ,@{ id = $j.id; name = $j.name; t = $j.t; end = $null; log = $f.Name } }
      foreach ($l in $r.leaves) { foreach ($p in @($state.presence | Where-Object { $_.log -eq $f.Name -and $_.id -eq $l.id -and -not $_.end })) { $p.end = $l.t } }
      # anyone still "on" when the log ends left when the server stopped
      $endT = Iso ($boot.AddMilliseconds($r.lastMs))
      foreach ($p in @($state.presence | Where-Object { $_.log -eq $f.Name -and -not $_.end })) { $p.end = $endT }
      foreach ($u in $r.unknown) { if ($unknownSeen.Add($u)) { [void]$newUnknown.Add($u) } }
      $state.logs[$f.Name] = 1
    }
  }
  if ($liveProc) {
    $state.boots[(Iso $liveProc.StartTime)] = 1
    $liveInfo = Parse-Log $LiveLog $liveProc.StartTime
    foreach ($u in $liveInfo.unknown) { if ($unknownSeen.Add($u)) { [void]$newUnknown.Add($u) } }
  }
}
if ($newUnknown.Count) {
  Add-Content -Path $Unparsed -Value ($newUnknown | ForEach-Object { "[{0}] {1}" -f (Get-Date -Format s), $_ }) -Encoding UTF8
  $state.unknown = @(@($state.unknown) + @($newUnknown) | Select-Object -Last 300)
}
# Live presence: joins in the live log without a leave yet.
$onlineNames = @()
if ($liveInfo) {
  $open = @{}
  foreach ($j in $liveInfo.joins) { $open[$j.id] = $j }
  foreach ($l in $liveInfo.leaves) { $open.Remove($l.id) }
  foreach ($j in $open.Values) { $onlineNames += [ordered]@{ name = $(if ($Display.ContainsKey($j.id)) { $Display[$j.id] } else { ($j.name -split ' ')[0] }); since = $j.t; model = $j.model } }
}

# ================= derived stats =================
$drivers = @{}
function D([string]$id) {
  if (-not $drivers.ContainsKey($id)) {
    $drivers[$id] = @{ id = $id; sessions = 0; races = 0; wins = 0; podiums = 0; poles = 0; fl = 0; points = 0; laps = 0; valid = 0; km = 0.0; ms = [int64]0
      pens = @{}; carLaps = @{}; trackLaps = @{}; pb = @{}; finishes = New-Object System.Collections.ArrayList; first = $null; last = $null; dnf = 0 }
  }
  return $drivers[$id]
}
$tracks = @{}
function Tk([string]$k) {
  # drv: one leaderboard entry per driver + car class ("id|GT3"); crec: record per class;
  # hist: every time a class record fell; cars: fastest lap per car model.
  if (-not $tracks.ContainsKey($k)) { $tracks[$k] = @{ key = $k; laps = 0; sessions = 0; races = 0; km = 0.0; record = $null; last = $null
    drv = @{}; crec = @{}; hist = New-Object System.Collections.ArrayList; cars = @{} } }
  return $tracks[$k]
}
$pbEvents = New-Object System.Collections.ArrayList
# Sample standard deviation of a list of lap times (ms).
function Lap-Sd($xs) {
  $n = @($xs).Count; if ($n -lt 2) { return $null }
  $mean = (@($xs) | Measure-Object -Average).Average
  $sq = 0.0; foreach ($x in @($xs)) { $sq += ([double]$x - $mean) * ([double]$x - $mean) }
  return [Math]::Sqrt($sq / ($n - 1))
}
$models = @{}
function Get-ModelStat([int]$m) { if (-not $models.ContainsKey($m)) { $models[$m] = @{ model = $m; laps = 0; wins = 0; drivers = @{}; km = 0.0 } }; return $models[$m] }
$chron = New-Object System.Collections.ArrayList
# A name that ends in "." ("Rick R.") would end a sentence with "..": collapse it.
# $who (a Steam ID) is accepted for the callers' sake but never written out: data.json is public,
# and Steam IDs never leave this PC.
function Ev([string]$t, [string]$kind, [string]$text, [string]$who = "") { $text = $text -replace '\.\.(?=$|\s)', '.'; [void]$chron.Add([ordered]@{ t = $t; kind = $kind; text = $text }) }
$milestones = @(100, 250, 500, 1000, 2500, 5000)
$kmMilestones = @(500, 1000, 2500, 5000, 10000)

$first = $true
$recent = New-Object System.Collections.ArrayList
$when = New-Object System.Collections.ArrayList
foreach ($s in $sessList) {
  $tkey = [string]$s.track; $km = Track-Km $tkey; $tr = Tk $tkey
  $typeName = @{ P = "Practice"; Q = "Qualifying"; R = "Race" }[[string]$s.type]; if (-not $typeName) { $typeName = [string]$s.type }
  # A session nobody drove a lap in (someone joined and left) doesn't count for the track or the
  # chronicle, the same as for totals and Results.
  if (@($s.cars | Where-Object { [int]$_.laps -gt 0 }).Count -ge 1) {
    $tr.sessions++; $tr.last = $s.t
    if ($first) { Ev $s.t "first" ("The lights went out for the first time: {0} at {1}." -f $typeName, (Track-Name $tkey)); $first = $false }
  }
  $carById = @{}; foreach ($c in @($s.cars)) { $carById[[int]$c.carId] = $c }
  $sessBest = $null; $lapCountByDriver = @{}
  # Board as it stood before this session, so a PB reads "P4 -> P2" even when several
  # drivers improve in the same session (the result file doesn't say who went first).
  $preBest = @{}; foreach ($kv in $tr.drv.GetEnumerator()) { if ($kv.Value.best) { $preBest[$kv.Key] = [int64]$kv.Value.best.ms } }
  $preRec = @{}; foreach ($kv in $tr.crec.GetEnumerator()) { $preRec[$kv.Key] = $kv.Value }
  $sessPb = @{}
  foreach ($st in @($s.stints)) {
    $c = $carById[[int]$st.car]; if (-not $c) { continue }
    $drvs = @($c.drivers); if ($drvs.Count -eq 0) { continue }
    $di = [int]$st.di; if ($di -ge $drvs.Count) { $di = 0 }
    $id = [string]$drvs[$di]; $d = D $id
    $n = [int]$st.laps; if ($n -le 0) { continue }
    $wasLaps = $d.laps; $wasKm = $d.km
    $d.laps += $n; $d.km += $km * $n; $d.ms += [int64]$st.ms; $d.valid += [int]$st.valid
    $mk = [string]$c.model; $d.carLaps[$mk] = $n + [int]$d.carLaps[$mk]; $d.trackLaps[$tkey] = $n + [int]$d.trackLaps[$tkey]
    $lapCountByDriver[$id] = $n + [int]$lapCountByDriver[$id]
    $tr.laps += $n; $tr.km += $km * $n
    $mm = Get-ModelStat ([int]$c.model); $mm.laps += $n; $mm.km += $km * $n; $mm.drivers[$id] = 1
    foreach ($ms0 in $milestones) { if ($wasLaps -lt $ms0 -and $d.laps -ge $ms0) { Ev $s.t "milestone" ("{0} has driven {1} laps on the 406 server." -f (DN $id), $ms0) $id } }
    foreach ($k0 in $kmMilestones) { if ($wasKm -lt $k0 -and $d.km -ge $k0) { Ev $s.t "milestone" ("{0} passed {1:N0} km on track." -f (DN $id), $k0) $id } }
    # ---- leaderboard entry for this driver at this track, in this car class ----
    $model = [int]$c.model; $cls = Car-Class $model; $dk = "$id|$cls"
    $td = $tr.drv[$dk]
    if (-not $td) { $td = @{ id = $id; cls = $cls; model = $model; laps = 0; valid = 0; sess = @{}; best = $null; first = $null; sec = @($null, $null, $null); cons = $null }; $tr.drv[$dk] = $td }
    $td.laps += $n; $td.valid += [int]$st.valid; $td.sess[[string]$s.id] = 1; $td.model = $model
    $sec = @($st.sec)
    for ($k = 0; $k -lt 3; $k++) { $v = $sec[$k]; if ($v -and (-not $td.sec[$k] -or [int64]$v -lt $td.sec[$k])) { $td.sec[$k] = [int64]$v } }
    $clean = @(Get $st "cl")
    if ($clean.Count -ge 5) { $sd = Lap-Sd $clean; if ($null -ne $sd -and (-not $td.cons -or $sd -lt $td.cons.sd)) { $td.cons = @{ sd = $sd; n = $clean.Count; t = $s.t } } }
    $ms = $st.best
    if ($ms) {
      $ms = [int64]$ms
      $pb = $d.pb[$tkey]
      if (-not $pb -or $ms -lt $pb.ms) { $d.pb[$tkey] = @{ ms = $ms; model = $model; t = $s.t } }
      if (-not $sessBest -or $ms -lt $sessBest.ms) { $sessBest = @{ ms = $ms; id = $id; model = $model } }
      if (-not $td.first) { $td.first = @{ ms = $ms; t = $s.t } }
      if (-not $td.best -or $ms -lt $td.best.ms) {
        $td.best = @{ ms = $ms; model = $model; t = $s.t; s = @($st.bs); wet = [int]$s.wet; ty = [string]$s.type }
        $sessPb[$dk] = @{ dk = $dk; id = $id; cls = $cls; model = $model; ms = $ms }   # ranked after the session, below
      }
      $cb = $tr.cars[[string]$model]
      if (-not $cb -or $ms -lt $cb.ms) { $tr.cars[[string]$model] = @{ ms = $ms; who = $id; model = $model; t = $s.t } }
    }
  }
  # This session's personal bests, slowest first so the feed (newest first) leads with the
  # fastest. pos = place on the board after the session, was = place before it. Only the
  # session's fastest lap can take a class record from the pre-session holder.
  foreach ($e in @($sessPb.Values | Sort-Object { [int64]$_.ms } -Descending)) {
    $ahead = 0; $aheadPrev = 0; $prevMs = $preBest[$e.dk]
    foreach ($kv in $tr.drv.GetEnumerator()) {
      $o = $kv.Value
      if ($kv.Key -eq $e.dk -or $o.cls -ne $e.cls) { continue }
      if ($o.best -and $o.best.ms -lt $e.ms) { $ahead++ }
      if ($prevMs -and $preBest.ContainsKey($kv.Key) -and $preBest[$kv.Key] -lt $prevMs) { $aheadPrev++ }
    }
    $rec = $preRec[$e.cls]; $isRec = ($ahead -eq 0) -and ((-not $rec) -or $e.ms -lt $rec.ms)
    [void]$pbEvents.Add([ordered]@{ t = $s.t; who = (DN $e.id); track = $tkey; cls = $e.cls; model = $e.model; ms = $e.ms
      prev = $(if ($prevMs) { $prevMs } else { $null }); pos = $ahead + 1; was = $(if ($prevMs) { $aheadPrev + 1 } else { $null })
      rec = [bool]$isRec; beat = $(if ($isRec -and $rec -and $rec.who -ne $e.id) { DN $rec.who } else { $null }) })
    if ($isRec) {
      $tr.crec[$e.cls] = @{ ms = $e.ms; who = $e.id; model = $e.model; t = $s.t }
      [void]$tr.hist.Add([ordered]@{ t = $s.t; ms = $e.ms; who = (DN $e.id); model = $e.model; cls = $e.cls })
    }
  }
  # Overall (any class) lap record, checked once per session. It only marks the record holder's
  # entry purple in the driver cards' PB lists; the records themselves, their history and the
  # "took the record" news are on Leaderboards (per class), so they are not chronicle events.
  if ($sessBest -and (-not $tr.record -or $sessBest.ms -lt $tr.record.ms)) {
    $tr.record = @{ ms = $sessBest.ms; who = $sessBest.id; model = $sessBest.model; t = $s.t }
  }
  # who took part
  $ran = @($s.cars | Where-Object { [int]$_.laps -gt 0 })
  foreach ($id in @($lapCountByDriver.Keys)) {
    $d = D $id; if (-not $d.first) { $d.first = $s.t; Ev $s.t "debut" ("{0} joined the grid at {1}." -f (DN $id), (Track-Name $tkey)) $id }
    $d.sessions++; $d.last = $s.t
  }
  # penalties
  foreach ($p in @($s.pens)) {
    $c = $carById[[int]$p[0]]; if (-not $c) { continue }; $drvs = @($c.drivers); if ($drvs.Count -eq 0) { continue }
    $di = [int]$p[1]; if ($di -ge $drvs.Count) { $di = 0 }
    $d = D ([string]$drvs[$di]); $r = [string]$p[2]; if (-not $r) { $r = "Other" }; $d.pens[$r] = 1 + [int]$d.pens[$r]
  }
  # classification-based honours (only when at least two cars actually drove)
  if ($ran.Count -ge 2) {
    if ($s.type -eq "R") {
      $tr.races++
      $pos = 0
      foreach ($c in $ran) {
        $pos++
        foreach ($id in @($c.drivers)) {
          $d = D ([string]$id); $d.races++; [void]$d.finishes.Add([ordered]@{ p = $pos; t = $s.t; track = $tkey; n = $ran.Count })
          if ($pos -le $Points.Count) { $d.points += $Points[$pos - 1] }
          if ($pos -eq 1) { $d.wins++ }; if ($pos -le 3) { $d.podiums++ }
        }
        if ($pos -eq 1) {
          (Get-ModelStat ([int]$c.model)).wins++
          $names = (@($c.drivers) | ForEach-Object { DN ([string]$_) }) -join " / "
          $second = if ($ran.Count -gt 1 -and $ran[0].total -and $ran[1].total -and [int]$ran[1].laps -eq [int]$ran[0].laps) { " by {0:0.000} s" -f (([int64]$ran[1].total - [int64]$ran[0].total) / 1000.0) } else { "" }
          Ev $s.t "win" ("{0} won the race at {1}{2}, from a field of {3}." -f $names, (Track-Name $tkey), $second, $ran.Count) ([string]@($c.drivers)[0])
        }
      }
      $fast = @($ran | Where-Object { $_.best } | Sort-Object { [int64]$_.best }) | Select-Object -First 1
      if ($fast) { foreach ($id in @($fast.drivers)) { (D ([string]$id)).fl++ } }
    } elseif ($s.type -eq "Q") {
      $pole = $ran[0]; foreach ($id in @($pole.drivers)) { (D ([string]$id)).poles++ }
    }
  }
  if ($ran.Count -ge 1) {
    [void]$when.Add(@((UnixMs (ParseIso $s.t)), [string]$s.type, $ran.Count))
    # session card for "Recent sessions"
    $leader = $ran[0]
    $rows = @()
    $pos = 0
    foreach ($c in $ran) {
      $pos++
      $gap = $null
      if ($s.type -eq "R") {
        if ($pos -gt 1) {
          if ([int]$c.laps -lt [int]$leader.laps) { $gap = "+{0} lap{1}" -f ([int]$leader.laps - [int]$c.laps), $(if (([int]$leader.laps - [int]$c.laps) -gt 1) { "s" } else { "" }) }
          elseif ($c.total -and $leader.total) { $gap = "+{0:0.000}" -f (([int64]$c.total - [int64]$leader.total) / 1000.0) }
        }
      } elseif ($pos -gt 1 -and $c.best -and $leader.best) { $gap = "+{0:0.000}" -f (([int64]$c.best - [int64]$leader.best) / 1000.0) }
      $pc = @($s.pens | Where-Object { [int]$_[0] -eq [int]$c.carId }).Count
      $rows += [ordered]@{ p = $pos; num = [int]$c.num; who = ((@($c.drivers) | ForEach-Object { DN ([string]$_) }) -join " / "); short = (Short ([string]@($c.drivers)[0])); model = [int]$c.model
        laps = [int]$c.laps; best = $c.best; total = $c.total; gap = $gap; pens = $pc }
    }
    $fastest = @($rows | Where-Object { $_.best } | Sort-Object { [int64]$_.best }) | Select-Object -First 1
    [void]$recent.Add([ordered]@{ id = $s.id; t = $s.t; type = [string]$s.type; track = $tkey; trackName = (Track-Name $tkey); wet = [int]$s.wet; rows = $rows; fastest = $(if ($fastest) { $fastest.who } else { $null }) })
  }
}
# Connection times (state.presence) stay in state.json on this PC only: the page doesn't show
# them, and data.json is public.

# ================= output shapes =================
$driverOut = @()
foreach ($d in $drivers.Values) {
  if ($d.laps -eq 0) { continue }
  $fav = ($d.carLaps.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1)
  $favT = ($d.trackLaps.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1)
  $penTotal = 0; foreach ($v in $d.pens.Values) { $penTotal += [int]$v }
  $fin = @($d.finishes | ForEach-Object { $_.p })
  $pbs = @($d.pb.GetEnumerator() | Sort-Object { Track-Name $_.Key } | ForEach-Object { [ordered]@{ track = $_.Key; ms = $_.Value.ms; model = $_.Value.model; t = $_.Value.t; rec = [bool]($tracks[$_.Key].record -and $tracks[$_.Key].record.who -eq $d.id) } })
  $driverOut += [ordered]@{
    name = (DN $d.id); short = (Short $d.id); sessions = $d.sessions; races = $d.races; wins = $d.wins; podiums = $d.podiums; poles = $d.poles; fl = $d.fl
    points = $d.points; laps = $d.laps; valid = $d.valid; km = [Math]::Round($d.km, 1); hours = [Math]::Round($d.ms / 3600000.0, 2)
    pens = $penTotal; penKinds = $d.pens; favCar = $(if ($fav) { [int]$fav.Key } else { $null }); favTrack = $(if ($favT) { $favT.Key } else { $null })
    best = $(if ($fin.Count) { ($fin | Measure-Object -Minimum).Minimum } else { $null }); avg = $(if ($fin.Count) { [Math]::Round(($fin | Measure-Object -Average).Average, 1) } else { $null })
    form = @($d.finishes | Select-Object -Last 6 | ForEach-Object { [ordered]@{ p = $_.p; n = $_.n; track = $_.track; t = $_.t } })
    first = $d.first; last = $d.last; pb = $pbs
  }
}
$driverOut = @($driverOut | Sort-Object @{ e = { $_.points }; Descending = $true }, @{ e = { $_.wins }; Descending = $true }, @{ e = { $_.laps }; Descending = $true })

$trackOut = @()
foreach ($tr in $tracks.Values) {
  if ($tr.laps -eq 0) { continue }
  # Full leaderboard: everyone who drove here, fastest first; drivers with no valid lap yet go last.
  $board = @($tr.drv.Values | Sort-Object @{ e = { if ($_.best) { 0 } else { 1 } } }, @{ e = { if ($_.best) { [int64]$_.best.ms } else { 0 } } }, @{ e = { $_.laps }; Descending = $true } | ForEach-Object {
    $b = $_.best
    [ordered]@{
      who = (DN $_.id); short = (Short $_.id); cls = $_.cls; model = $(if ($b) { $b.model } else { $_.model })
      ms = $(if ($b) { $b.ms } else { $null }); t = $(if ($b) { $b.t } else { $null }); s = $(if ($b) { @($b.s) } else { @() })
      wet = $(if ($b) { $b.wet } else { 0 }); ty = $(if ($b) { $b.ty } else { $null })
      sec = @($_.sec); laps = $_.laps; valid = $_.valid; sess = $_.sess.Count
      cons = $(if ($_.cons) { [ordered]@{ sd = [int][Math]::Round($_.cons.sd); n = $_.cons.n; t = $_.cons.t } } else { $null })
      first = $(if ($_.first) { $_.first.ms } else { $null })
    } })
  $carBest = @($tr.cars.Values | Sort-Object { [int64]$_.ms } | ForEach-Object { [ordered]@{ model = $_.model; cls = (Car-Class $_.model); ms = $_.ms; who = (DN $_.who); t = $_.t } })
  # Records, sector bests and the ideal lap are worked out per class on the page from board[].
  $trackOut += [ordered]@{
    key = $tr.key; name = (Track-Name $tr.key); km = (Track-Km $tr.key); laps = $tr.laps; sessions = $tr.sessions; races = $tr.races; dist = [Math]::Round($tr.km, 1); last = $tr.last
    board = $board; hist = @($tr.hist); cars = $carBest
  }
}
$trackOut = @($trackOut | Sort-Object { $_.laps } -Descending)

$modelOut = @($models.Values | Where-Object { $_.laps -gt 0 } | Sort-Object { $_.laps } -Descending | ForEach-Object { [ordered]@{ model = $_.model; laps = $_.laps; wins = $_.wins; drivers = $_.drivers.Count; km = [Math]::Round($_.km, 1) } })

# ---- live status ----
$cfgDir = Join-Path $Server "cfg"
function Read-Cfg([string]$n) { $p = Join-Path $cfgDir $n; if (Test-Path $p) { try { return $Json.DeserializeObject((Read-AccText $p)) } catch { } }; return $null }
$cConf = Read-Cfg "configuration.json"; $cSet = Read-Cfg "settings.json"; $cEv = Read-Cfg "event.json"
$tcpPort = if (Get $cConf "tcpPort") { [int](Get $cConf "tcpPort") } else { 9232 }
$udpPort = if (Get $cConf "udpPort") { [int](Get $cConf "udpPort") } else { 9231 }
function Ping-Acc([int]$port) {
  $u = New-Object Net.Sockets.UdpClient; $u.Client.ReceiveTimeout = 1500
  try { $tag = [byte[]](@(0x17) + @(1..6 | ForEach-Object { Get-Random -Maximum 256 }) + @(0)); [void]$u.Send($tag, $tag.Length, "127.0.0.1", $port)
        $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0); $r = $u.Receive([ref]$ep); return ($r.Length -ge 7 -and [BitConverter]::ToString($r, 0, 7) -eq [BitConverter]::ToString($tag, 0, 7)) }
  catch { return $false } finally { $u.Close() }
}
$up = $false; $answering = $false; $conns = 0; $ramMB = 0; $startedAt = $null
if ($liveProc) {
  $up = $true; $ramMB = [int]($liveProc.WorkingSet64 / 1MB); $startedAt = Iso $liveProc.StartTime
  $answering = Ping-Acc $udpPort
  # Every connected driver or spectator holds a TCP connection to the game port.
  $conns = @(Get-NetTCPConnection -LocalPort $tcpPort -State Established -OwningProcess $liveProc.Id -ErrorAction SilentlyContinue).Count
}
$sessionsCfg = @(); foreach ($x in @(Get $cEv "sessions")) { if ($x) { $sessionsCfg += [ordered]@{ type = [string](Get $x "sessionType"); mins = [int](Get $x "sessionDurationMinutes") } } }
$track = [string](Get $cEv "track")
$serverInfo = [ordered]@{
  name = $(if (Get $cSet "serverName") { [string](Get $cSet "serverName") } else { "406 ACC Server" }); title = $Config.Title
  online = $up; answering = $answering; startedAt = $startedAt; ramMB = $ramMB; connections = $conns
  track = $track; trackName = (Track-Name $track); trackKm = (Track-Km $track)
  carGroup = [string](Get $cSet "carGroup"); slots = $(if (Get $cSet "maxCarSlots") { [int](Get $cSet "maxCarSlots") } else { 30 })
  format = $sessionsCfg; temp = (Get $cEv "ambientTemp"); clouds = (Get $cEv "cloudLevel"); rain = (Get $cEv "rain"); randomness = (Get $cEv "weatherRandomness")
  session = $(if ($liveInfo) { $liveInfo.session } else { $null }); phase = $(if ($liveInfo) { $liveInfo.phase } else { $null }); build = $(if ($liveInfo) { $liveInfo.build } else { $null })
}
if ($Offline) {
  $serverInfo.online = $true; $serverInfo.answering = $true; $serverInfo.startedAt = Iso ((Get-Date).AddHours(-30)); $serverInfo.ramMB = 9; $serverInfo.connections = 3
  $serverInfo.track = "spa"; $serverInfo.trackName = Track-Name "spa"; $serverInfo.trackKm = Track-Km "spa"; $serverInfo.carGroup = "GT3"; $serverInfo.session = "Practice"; $serverInfo.phase = "session"
  $serverInfo.format = @([ordered]@{ type = "P"; mins = 20 }, [ordered]@{ type = "Q"; mins = 10 }, [ordered]@{ type = "R"; mins = 20 }); $serverInfo.temp = 22; $serverInfo.clouds = 0.2; $serverInfo.rain = 0
  $onlineNames = @([ordered]@{ name = "Rick R."; since = (Iso (Get-Date).AddMinutes(-35)); model = 32 }, [ordered]@{ name = "Lola L."; since = (Iso (Get-Date).AddMinutes(-20)); model = 34 }, [ordered]@{ name = "Gina G."; since = (Iso (Get-Date).AddMinutes(-4)); model = 30 })
}

# ---- process samples (7-day history) ----
$nowUtc = (Get-Date).ToUniversalTime()
$samples = New-Object System.Collections.ArrayList
if ($Offline) {
  $rng = New-Object Random 7
  for ($i = 7 * 24 * 12; $i -ge 0; $i--) { $tt = $nowUtc.AddMinutes(-5 * $i); $h = $tt.ToLocalTime().Hour; $downNow = ($i -gt 1000 -and $i -lt 1010)
    $n = if (-not $downNow -and $h -ge 19 -and $h -le 23 -and $rng.NextDouble() -lt 0.6) { $rng.Next(1, 6) } else { 0 }
    [void]$samples.Add([ordered]@{ t = (UnixMs $tt); up = [int](-not $downNow); n = $n; ram = $(if ($downNow) { 0 } else { 8 + $n }) }) }
} else {
  foreach ($x in @($state.samples)) { [void]$samples.Add($x) }
  [void]$samples.Add([ordered]@{ t = (UnixMs $nowUtc); up = [int]$up; n = $conns; ram = $ramMB })
  $cut = UnixMs $nowUtc.AddDays(-$KeepSamplesDays)
  $samples = @($samples | Where-Object { [int64](Get $_ "t") -ge $cut })
}

# ---- boots + hang restarts (Pit wall) ----
$boots = @($state.boots.Keys | Sort-Object | Select-Object -Last 60)
$hangs = @()
if ((Test-Path $WatchLog) -and -not $Offline) {
  foreach ($ln in Get-Content $WatchLog -Tail 500) {
    $m = [regex]::Match($ln, '^\[(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)\]\s+(?!\(dry run\))(.*?(HUNG|both gone).*)$')
    if ($m.Success) { $hangs += [ordered]@{ t = (Iso ([datetime]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture))); kind = $(if ($m.Groups[3].Value -eq "HUNG") { "hang" } else { "down" }) } }
  }
}
if ($Offline) { $boots = @((Iso (Get-Date).AddDays(-6)), (Iso (Get-Date).AddDays(-3.2)), (Iso (Get-Date).AddHours(-30))); $hangs = @([ordered]@{ t = (Iso (Get-Date).AddDays(-3.2)); kind = "hang" }) }

# ---- backup vault ----
$bk = [ordered]@{ count = 0; keep = 48; totalMB = 0; newest = $null }
if ((Test-Path $Backups) -and -not $Offline) {
  $dirs = @(Get-ChildItem -LiteralPath $Backups -Directory -Filter "Backup_*" | Sort-Object Name -Descending)
  $total = 0; foreach ($d0 in $dirs) { $sz = (Get-ChildItem -LiteralPath $d0.FullName -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum; if ($sz) { $total += $sz } }
  $bk.count = $dirs.Count; $bk.totalMB = [Math]::Round($total / 1MB, 1); if ($dirs.Count) { $bk.newest = Iso $dirs[0].CreationTime }
}
if ($Offline) { $bk.count = 31; $bk.totalMB = 4.2; $bk.newest = Iso (Get-Date).AddHours(-30) }

# ---- persist state ----
if (-not $Offline) {
  [ordered]@{ v = 1; sessions = $state.sessions; seen = $state.seen; names = $state.names; logs = $state.logs; presence = @($state.presence | Select-Object -Last 5000)
    samples = @($samples); unknown = @($state.unknown); boots = $state.boots } | ConvertTo-Json -Depth 12 -Compress | Set-Content $StateFile -Encoding utf8
}

# ---- data.json ----
$totLaps = 0; $totKm = 0.0; $totMs = [int64]0; foreach ($d in $drivers.Values) { $totLaps += $d.laps; $totKm += $d.km; $totMs += $d.ms }
$data = [ordered]@{
  updated  = (UnixMs $nowUtc)
  demo     = [bool]$Offline
  server   = $serverInfo
  online   = @($onlineNames)
  totals   = [ordered]@{ sessions = @($recent).Count; races = @($recent | Where-Object { $_.type -eq "R" -and @($_.rows).Count -ge 2 }).Count; laps = $totLaps; km = [Math]::Round($totKm, 0); hours = [Math]::Round($totMs / 3600000.0, 1); drivers = @($driverOut).Count; tracks = @($trackOut).Count }
  drivers  = @($driverOut)
  tracks   = @($trackOut)
  models   = @($modelOut)
  recent   = @($recent | Select-Object -Last 15)
  chronicle= @($chron | Select-Object -Last 80)
  pbs      = @($pbEvents | Select-Object -Last 80)
  when     = @($when)
  samples  = @($samples)
  boots    = @($boots)
  hangs    = @($hangs)
  backups  = $bk
}
$outFile = if ($Offline) { Join-Path $Root "data.sample.json" } else { $DataFile }
$data | ConvertTo-Json -Depth 10 -Compress | Set-Content $outFile -Encoding utf8
Write-Host ("Wrote {0}  (server: {1}, connections: {2}, sessions: {3} (+{4} new), drivers: {5}, tracks: {6})" -f `
  $outFile, $(if ($serverInfo.online) { "UP" } else { "down" }), $serverInfo.connections, @($recent).Count, $newSessions, @($driverOut).Count, @($trackOut).Count)
if ($Offline) { exit 0 }

# ---- publish ----
# Runs every 5 min but pushes at most every ~10 min (GitHub Pages' soft limit is ~10
# builds/hour), and right away when a new session result has come in.
$pushFlag = Join-Path $Here "last-push.txt"
$due = $newSessions -gt 0 -or -not (Test-Path $pushFlag) -or ((Get-Date) - (Get-Item $pushFlag).LastWriteTime).TotalMinutes -ge 9
if (($Config.Push -eq $true) -and -not $NoPush -and $due) {
  Set-Content $pushFlag (Get-Date -Format s)
  Push-Location $Root
  try {
    git add data.json | Out-Null
    git commit -m ("data {0}" -f (Get-Date -Format s)) --quiet
    git push --quiet
    Write-Host "Pushed to GitHub."
  } catch { Write-Host "git push skipped/failed: $($_.Exception.Message)" }
  finally { Pop-Location }
}
