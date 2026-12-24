@echo off
rem Builds the setup program with Visual Studio 2022 into native\build\setup. Arguments go to cmake --build (for the test: --target setup-test).
setlocal
call "%~dp0..\env.cmd"
cmake -S "%~dp0." -B "%~dp0..\build\setup" -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo >nul && cmake --build "%~dp0..\build\setup" %*
