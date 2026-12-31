@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p='%~dp0download_assets.ps1'; $b=[IO.File]::ReadAllBytes($p); if(-not($b[0]-eq 0xEF -and $b[1]-eq 0xBB -and $b[2]-eq 0xBF)){[IO.File]::WriteAllText($p,[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8),[Text.Encoding]::UTF8)}; & $p"
echo.
pause
