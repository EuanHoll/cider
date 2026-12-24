@echo off
rem Where Visual Studio's compiler and Windows' SDK are. Visual Studio's own vcvars64.bat does more and starts PowerShell twice, and where that hangs no build ever begins.
if defined VSCMD_VER exit /b 0
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set VS=%%i
if not defined VS echo Visual Studio 2022 or its Build Tools with "Desktop development with C++" is needed & exit /b 1
set /p VCT=<"%VS%\VC\Auxiliary\Build\Microsoft.VCToolsVersion.default.txt"
set "VCT=%VS%\VC\Tools\MSVC\%VCT: =%"
set "KIT=%ProgramFiles(x86)%\Windows Kits\10"
for /d %%i in ("%KIT%\Include\10.*") do if exist "%%i\um\windows.h" set SDK=%%~nxi
if not exist "%VCT%\bin\Hostx64\x64\cl.exe" goto :own
if not defined SDK goto :own
set "PATH=%VCT%\bin\Hostx64\x64;%KIT%\bin\%SDK%\x64;%VS%\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin;%VS%\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja;%VS%\Common7\IDE;%PATH%"
set "INCLUDE=%VCT%\include;%KIT%\Include\%SDK%\ucrt;%KIT%\Include\%SDK%\um;%KIT%\Include\%SDK%\shared;%KIT%\Include\%SDK%\winrt;%KIT%\Include\%SDK%\cppwinrt"
set "LIB=%VCT%\lib\x64;%KIT%\Lib\%SDK%\ucrt\x64;%KIT%\Lib\%SDK%\um\x64"
set "VCToolsInstallDir=%VCT%\"
set VSCMD_VER=17
exit /b 0
:own
call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul 2>nul
