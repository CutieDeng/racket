# Temporary (see ci_win.yml): loads portlib.rktl, the file in which tests/racket/test stops in
# the 3m job, with a trace of the source line of each top-level form; kills the process tree
# after 6 minutes and writes the last lines of the output as an error annotation.
$out = Join-Path $env:RUNNER_TEMP "t.out"
$err = Join-Path $env:RUNNER_TEMP "t.err"
$p = Start-Process -FilePath "racket\racket.exe" -ArgumentList ".github\workflows\trace-load.rkt","portlib.rktl" -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -NoNewWindow
$done = $p.WaitForExit(6 * 60 * 1000)
if (-not $done) { taskkill /T /F /PID $p.Id | Out-Null }
$state = if ($done) { "exit $($p.ExitCode)" } else { "killed after 6 minutes" }
# what the converter of the hanging form answers for an invalid sequence
$probe = & racket\racket.exe -e "(define c (bytes-open-converter (string #\U #\T #\F #\- #\8) (string #\u #\t #\f #\- #\8)))" -e "(write (and c (call-with-values (lambda () (bytes-convert c (bytes 255 255))) list)))" 2>&1 | Out-String
$lines = @("probe: $probe") + @(Get-Content $err -ErrorAction SilentlyContinue | Select-Object -Last 12) + @("--- stdout ---") + @(Get-Content $out -ErrorAction SilentlyContinue | Select-Object -Last 14)
$lines = $lines | ForEach-Object { if ($_.Length -gt 180) { $_.Substring(0, 180) } else { $_ } }
$lines
$text = ($lines -join "`n") -replace "%", "%25" -replace "`r", "" -replace "`n", "%0A"
Write-Output "::error title=3m portlib.rktl $state::$text"
exit 0
