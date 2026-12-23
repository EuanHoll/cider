@echo off
rem native\build\cider-llvm.dll: the part of LLVM 21 (Apache License 2.0 with LLVM exceptions) with which Darling's Metal reads compiled shaders,
rem such as those of WebGL. No code generators, only the functions in llvm.def. Takes 10 to 20 minutes; JOBS sets how many files at once.
setlocal
set V=21.1.8
set SUM=4633a23617fa31a3ea51242586ea7fb1da7140e426bd62fc164261fe036aa142
if not defined JOBS set JOBS=8
set W=%~dp0..\build\llvm
if not exist "%W%" mkdir "%W%"
cd /d "%W%" || exit /b 1
set TAR=%SystemRoot%\System32\tar.exe
if not exist src.tar.xz %SystemRoot%\System32\curl.exe -fsSL -o src.tar.xz https://github.com/llvm/llvm-project/releases/download/llvmorg-%V%/llvm-project-%V%.src.tar.xz || exit /b 1
%SystemRoot%\System32\certutil.exe -hashfile src.tar.xz SHA256 | %SystemRoot%\System32\findstr.exe %SUM% >nul || (echo src.tar.xz is not the expected file & exit /b 1)
if not exist src\llvm (mkdir src 2>nul & %TAR% -xf src.tar.xz -C src --strip-components=1 --exclude "*/test/*" --exclude "*/unittests/*" "llvm-project-%V%.src/llvm" "llvm-project-%V%.src/cmake" "llvm-project-%V%.src/third-party" || exit /b 1)
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath`) do set VS=%%i
if not defined VSCMD_VER call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul 2>nul
cmake -S src\llvm -B obj -G Ninja -DCMAKE_BUILD_TYPE=MinSizeRel -DLLVM_TARGETS_TO_BUILD= -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_WARNINGS=OFF -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded > configure.log 2>&1 || (echo configure failed, see %W%\configure.log & exit /b 1)
cmake --build obj --target LLVMPasses LLVMBitReader LLVMCore -- -j %JOBS% > build.log 2>&1 || (echo build failed, see %W%\build.log & exit /b 1)
link /nologo /DLL /OPT:REF /OPT:ICF /DEF:"%~dp0llvm.def" /OUT:"%~dp0..\build\cider-llvm.dll" obj\lib\*.lib psapi.lib shell32.lib ole32.lib uuid.lib advapi32.lib ws2_32.lib ntdll.lib > link.log 2>&1 || (echo link failed, see %W%\link.log & exit /b 1)
echo built cider-llvm.dll
