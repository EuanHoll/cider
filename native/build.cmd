@echo off
rem Builds native\build\cider.exe with Visual Studio 2022; with names, only those targets.
setlocal
call "%~dp0env.cmd" || exit /b 1
cmake -S "%~dp0." -B "%~dp0build" -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo >nul && cmake --build "%~dp0build" -- --quiet %*
