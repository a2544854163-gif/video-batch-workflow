@echo off
chcp 65001 >nul
echo 正在通过 winget 安装 FFmpeg (Gyan.FFmpeg)...
winget install --id Gyan.FFmpeg -e --source winget --accept-source-agreements --accept-package-agreements
echo.
echo 安装完成后请重新打开命令行或直接双击 一键批量生成.bat 运行。
pause
