@echo off
rem Makes the program that others may have: native\build\one\Cider Setup.exe, and the same as a folder: native\build\dist. For developers; needs WSL and Visual Studio, and once before it every step of
rem "Building it" in the front page's README.md. Apple's image is only read (setup\pack-mac.sh says what for). Usage: pack.cmd <SafariTechnologyPreview.dmg>
setlocal
if not exist "%~1" echo usage: pack.cmd ^<SafariTechnologyPreview.dmg^> & exit /b 1
if not defined DISTRO set DISTRO=safari-on-windows
set N=%~dp0..
call "%~dp0..\env.cmd"
rem A build of its own: the C library inside the programs, because a plain PC does not have Visual Studio's, and no folder names of this computer.
cmake -S "%N%" -B "%N%\build\release" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded "-DCMAKE_EXE_LINKER_FLAGS=/INCREMENTAL:NO /PDBALTPATH:%%_PDB%%" >nul || exit /b 1
cmake --build "%N%\build\release" -- --quiet || exit /b 1
call "%~dp0build.cmd" --target CiderSetup setup-test || exit /b 1
if not exist "%N%\build\dist\files" mkdir "%N%\build\dist\files"
del /q "%N%\build\dist\*" 2>nul
for %%i in (cider.exe ciderserver.exe ciderfilm.exe) do copy /y "%N%\build\release\%%i" "%N%\build\dist\files" >nul || exit /b 1
copy /y "%N%\build\cider-llvm.dll" "%N%\build\dist\files" >nul || (echo run scripts\build-llvm.cmd first & exit /b 1)
copy /y "%N%\Safari.exe" "%N%\build\dist\files" >nul && copy /y "%N%\build\setup\Cider Setup.exe" "%N%\build\dist" >nul || exit /b 1
for /f "usebackq delims=" %%i in (`wsl -d %DISTRO% -u root -- wslpath -a "%~dp0."`) do set LINUX=%%i
for /f "usebackq delims=" %%i in (`wsl -d %DISTRO% -u root -- wslpath -a "%~f1"`) do set IMAGE=%%i
wsl -d %DISTRO% -u root -- bash "%LINUX%/pack-mac.sh" "%IMAGE%" "%USERNAME%" || exit /b 1
wsl -d %DISTRO% -u root -- python3 -I "%LINUX%/one-file.py" "%LINUX%/../build/dist" "%LINUX%/../build/one/Cider Setup.exe"
