# Run on WINDOWS with the drive plugged in. Deletes the 4 entries macOS cannot open.
# Usage:  powershell -ExecutionPolicy Bypass -File .\delete_ghost_files.ps1 -Root "E:\34"
# Run it once for the SSD ("SSDport CH1") and once for "AZ" (their drive letters differ).
param([Parameter(Mandatory=$true)][string]$Root)
$targets = @(
  @{ dir="AR";                                        pattern="7. Karim Yoav and ?ngel Luis Elices.mp4" },
  @{ dir="_standardize_logs\ffmpeg_2026-08-18_01-01-40"; pattern="00011_7._Karim_Yoav_and_?ngel_Luis_Elices.log" },
  @{ dir="_standardize_logs\ffmpeg_2026-08-18_11-45-22"; pattern="00023_7._Karim_Yoav_and_?ngel_Luis_Elices.log" },
  @{ dir="_standardize_logs\ffmpeg_2026-08-30_09-14-29"; pattern="00024_7._Karim_Yoav_and_?ngel_Luis_Elices.log" }
)
foreach ($t in $targets) {
  $d = Join-Path $Root $t.dir
  # '?' matches the accented letter in whatever Unicode form Windows sees; also match 2 chars (decomposed form).
  $m = Get-ChildItem -LiteralPath $d -File | Where-Object { $_.Name -like $t.pattern -or $_.Name -like ($t.pattern -replace '\?','??') }
  if (-not $m) { Write-Host "NOT FOUND: $d\$($t.pattern)"; continue }
  foreach ($f in $m) { Remove-Item -LiteralPath $f.FullName -Force; Write-Host "DELETED: $($f.FullName)" }
}
