@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-chatgpt-cn.ps1" %*
if errorlevel 1 (
  echo [chatgpt-cn] FAILED - see messages above.
  pause
) else (
  echo [chatgpt-cn] OK. You can close this window.
)
