@echo off
rem Open Safari in a window on the Windows desktop. "Safari.cmd --update" takes over the newest development build first.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\desktop.ps1" %*
