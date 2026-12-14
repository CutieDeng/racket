# Temporary (see ci_win.yml): runs tests/racket/test with a limit of 30 minutes, kills the
# process tree at the limit, and writes the end of the output as an error annotation.
$out = Join-Path $env:RUNNER_TEMP "t.out"
$err = Join-Path $env:RUNNER_TEMP "t.err"
$p = Start-Process -FilePath "racket\raco.exe" -ArgumentList "test","-l","tests/racket/test" -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -NoNewWindow
$done = $p.WaitForExit(30 * 60 * 1000)
if (-not $done) { taskkill /T /F /PID $p.Id | Out-Null }
$state = if ($done) { "exit $($p.ExitCode)" } else { "killed after 30 minutes" }
$lines = @(Get-Content $out -ErrorAction SilentlyContinue | Select-Object -Last 22) + @("--- stderr ---") + @(Get-Content $err -ErrorAction SilentlyContinue | Select-Object -Last 14)
$lines = $lines | ForEach-Object { if ($_.Length -gt 150) { $_.Substring(0, 150) } else { $_ } }
$lines
$text = ($lines -join "`n") -replace "%", "%25" -replace "`r", "" -replace "`n", "%0A"
Write-Output "::error title=3m tests/racket/test $state::$text"
exit 0
