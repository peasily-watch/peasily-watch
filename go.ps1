# Peasily Watch - one delivery in one command (Sandeep, 29 Nov 2026)
#   .\go.ps1            the newest wNNN.tgz in this folder
#   .\go.ps1 w001       a given one
# What it does:
#   1. gets the latest code from GitHub first (Manish's changes are never lost);
#   2. stops if any file of the delivery was changed since the delivery was made;
#   3. opens the delivery, commits it and sends it to GitHub (Vercel then puts the
#      wall screen live by itself in about 2 minutes);
#   4. if the delivery changes supabase/watch.sql, copies it: paste it in Watch's
#      Supabase -> SQL Editor -> Run (safe to run again, keeps all data).
# No password or key is ever asked for, kept or sent by this script.
param([string]$Name)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
function Stop-Go([string]$why) { Write-Host ""; Write-Host "STOPPED: $why" -ForegroundColor Red; exit 1 }
function Step([string]$t) { Write-Host ""; Write-Host "== $t" -ForegroundColor Cyan }

if (-not $Name) {
  $tgz = Get-ChildItem -Filter "w*.tgz" | Where-Object { $_.BaseName -match '^w\d+$' } | Sort-Object { [int]($_.BaseName.Substring(1)) } | Select-Object -Last 1
  if (-not $tgz) { Stop-Go "no wNNN.tgz in this folder." }
  $Name = $tgz.BaseName
}
$tgzPath = Join-Path $PSScriptRoot "$Name.tgz"
$notePath = Join-Path $PSScriptRoot "$Name.txt"
if (-not (Test-Path $tgzPath)) { Stop-Go "$Name.tgz is not in this folder." }
if (-not (Test-Path $notePath)) { Stop-Go "$Name.txt is not in this folder." }
$note = Get-Content $notePath
$message = (($note | Where-Object { $_ -like "message:*" }) -replace '^message:\s*', '') | Select-Object -First 1
$base = (($note | Where-Object { $_ -like "base:*" }) -replace '^base:\s*', '') | Select-Object -First 1
if (-not $message) { Stop-Go "$Name.txt has no message line." }
if (-not $base) { Stop-Go "$Name.txt has no base line." }
if ((git branch --show-current) -ne "main") { Stop-Go "you are not on main. Run: git checkout main" }

Step "Getting the latest code from GitHub"
git pull --ff-only --no-edit
if ($LASTEXITCODE -ne 0) { Stop-Go "git pull did not work. If you changed files here, send them to Claude first." }
git cat-file -e "$base^{commit}" 2>$null
if ($LASTEXITCODE -ne 0) { Stop-Go "the base $base of $Name is not in this copy. Nothing was opened." }
$inTgz = @(tar -tzf $tgzPath | Where-Object { $_ -and -not $_.EndsWith('/') })
$changed = @(git diff --name-only $base HEAD -- $inTgz)
if ($changed.Count -gt 0) {
  Write-Host "Changed on GitHub since $Name was made (by Manish or another computer):" -ForegroundColor Yellow
  $changed | ForEach-Object { Write-Host "  $_" }
  Stop-Go "opening $Name would undo those changes. Nothing was opened. Send this to Claude."
}
Write-Host "No clash: nothing changed elsewhere in the files of $Name."

Step "Opening $Name ($message)"
tar -xzf $tgzPath
if ($LASTEXITCODE -ne 0) { Stop-Go "$Name.tgz could not be opened." }
$sqlChanged = [bool](git status --porcelain -- supabase/watch.sql)

Step "Sending to GitHub"
git add -A   # wNNN.tgz and wNNN.txt are ignored by .gitignore
git commit -m $message
if ($LASTEXITCODE -ne 0) { Stop-Go "nothing to commit, or the commit did not work." }
git push
if ($LASTEXITCODE -ne 0) { Stop-Go "git push did not work. Paste the output to Claude." }
Remove-Item $tgzPath, $notePath

Write-Host ""
Write-Host "SENT. The wall screen is live in about 2 minutes (Vercel builds it by itself)." -ForegroundColor Green
if ($sqlChanged) {
  # -Encoding UTF8: without it Windows PowerShell breaks the emoji in Telegram messages (w002 did)
  Get-Content -Raw -Encoding UTF8 "supabase\watch.sql" | Set-Clipboard
  Write-Host ""
  Write-Host "ONE MORE STEP: watch.sql changed and is copied now." -ForegroundColor Yellow
  Write-Host "  Watch Supabase (support@peasily.com) -> SQL Editor -> New query -> paste -> Run." -ForegroundColor Yellow
  Write-Host "  Expected: Success. Safe to run again; it keeps every alert and setting." -ForegroundColor Yellow
}
