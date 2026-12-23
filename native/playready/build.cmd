@echo off
rem Builds the test program for protected films: native\build\playready\playready.exe
setlocal
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath`) do set VS=%%i
if not defined VSCMD_VER call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul 2>nul
if not exist "%~dp0..\build\playready" mkdir "%~dp0..\build\playready"
cd /d "%~dp0..\build\playready" && cl /nologo /std:c++20 /EHsc /MP /O2 /W3 /utf-8 /D_WIN32_WINNT=0x0A00 /wd4996 "%~dp0protected.cpp" "%~dp0test.cpp" /Fe:playready.exe
