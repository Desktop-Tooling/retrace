# Compiles assets/icons/retrace.rc into retrace.res with the Windows SDK resource compiler.
# dub links retrace.res into retrace.exe and retrace-gui.exe. Run with pwsh 7.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$rc = Join-Path $root 'assets/icons/retrace.rc'
$cmd = Get-Command rc.exe -ErrorAction SilentlyContinue
$rcExe = if ($cmd -and $cmd.Source -match 'Windows Kits') { $cmd.Source } else {
    Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\bin' -Recurse -Filter rc.exe |
        Where-Object { $_.FullName -match '\\x64\\' } |
        Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $rcExe) { throw 'Windows SDK rc.exe not found' }
Push-Location (Split-Path $rc)
try { & $rcExe /nologo /fo retrace.res retrace.rc; if ($LASTEXITCODE -ne 0) { throw 'rc.exe failed' } }
finally { Pop-Location }
