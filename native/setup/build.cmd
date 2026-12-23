@echo off
rem Builds the setup program with Visual Studio 2022 into native\build\setup. Arguments go to cmake --build (for the test: --target setup-test).
setlocal
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath`) do set VS=%%i
if not defined VSCMD_VER call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul 2>nul
cmake -S "%~dp0." -B "%~dp0..\build\setup" -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo >nul && cmake --build "%~dp0..\build\setup" %*
