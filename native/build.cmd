@echo off
rem Builds native\build\cider.exe with Visual Studio 2022.
setlocal
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath`) do set VS=%%i
if not defined VSCMD_VER call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul 2>nul
cmake -S "%~dp0." -B "%~dp0build" -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo >nul && cmake --build "%~dp0build" -- --quiet
