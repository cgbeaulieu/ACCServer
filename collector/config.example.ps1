# ============================================================
#  406 ACC Dashboard collector - configuration
#  Copy this file to  config.ps1  and edit. config.ps1 is
#  gitignored. (No passwords needed: ACC has no RCON, the
#  collector just reads the server's files on this PC.)
# ============================================================
$Config = @{
  # Where the server lives (the folder with run_acc_server.bat)
  ServerRoot = "C:\ACCServer"

  # --- Shown on the dashboard ---
  Title      = "406 ACC"

  # How drivers' ACC profile names appear on the public page. ACC profiles are often
  # people's real names, so the default is "First L.".
  #   first-initial | full | first | short (the 3-letter code)
  NameStyle  = "first-initial"

  # Per-driver overrides, by Steam64 ID with ACC's "S" in front (look them up in any
  # server\results\*.json file under "playerId"). These IDs stay on this PC.
  Aliases    = @{
    # "S7656119xxxxxxxxxx" = "Soop"
  }

  # --- Publish (leave $false until git + GitHub Pages are wired up; see README) ---
  Push       = $false
}
