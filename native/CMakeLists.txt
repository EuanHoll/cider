# Builds the Windows programs. Called by build.cmd; native/README.md says what else is needed.
cmake_minimum_required(VERSION 3.20)
project(cider CXX ASM_MASM)
set(CMAKE_CXX_STANDARD 20)
string(REPLACE "/EHsc" "/EHa" CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS}")
# Windows' headers would put the names of our folders into the programs
add_compile_definitions(WINRT_NO_SOURCE_LOCATION)
# cider runs one Mac program; ciderserver holds what the Mac processes share, with the Mach kernel code of
# scripts/build-xnu.sh.
set(BOTH
  src/base.cpp src/profile.cpp src/vm.cpp src/files.cpp src/files_names.cpp src/files_windows.cpp src/files_info.cpp
  src/files_attributes.cpp src/files_calls.cpp src/events.cpp)
add_library(ciderparts OBJECT
  src/main.cpp src/faults.cpp src/client.cpp src/spawn.cpp src/hooks.cpp src/instance.cpp src/inet.cpp
  src/interfaces.cpp src/proc.cpp src/window.cpp src/window_calls.cpp src/window_frames.cpp src/window_input.cpp
  src/window_picture.cpp src/window_screens.cpp src/clipboard.cpp src/dialogs.cpp src/drag.cpp src/place.cpp
  src/reading.cpp src/notes.cpp src/gl.cpp src/libraries.cpp src/ahead.cpp src/media.cpp src/encode.cpp
  src/capture.cpp src/screen.cpp src/film.cpp src/sound.cpp src/sockets.cpp src/linux.cpp src/threads.cpp
  src/futex.cpp src/signals.cpp src/elfcalls.cpp src/patch.cpp src/entry.asm ${BOTH})
add_executable(cider src/passkeys.cpp $<TARGET_OBJECTS:ciderparts>)
# For tests/passkeys.py, which builds them: the same program with a stand-in for Windows' passkeys, so that no test
# asks the user for a finger, and cider.exe has no way to one.
add_executable(cidertest EXCLUDE_FROM_ALL src/passkeys.cpp $<TARGET_OBJECTS:ciderparts>)
target_compile_definitions(cidertest PRIVATE CIDER_PASSKEY_STANDIN)
add_library(standin SHARED EXCLUDE_FROM_ALL tests/standin.cpp)
target_link_libraries(standin PRIVATE bcrypt)
add_dependencies(cidertest standin)
# For tests/webrtc.py window: Windows' pictures of a window, taken of one of its own.
add_executable(screentest EXCLUDE_FROM_ALL tests/media/screen.cpp)
target_compile_options(screentest PRIVATE /W3 /utf-8 /wd4996 /wd4244 /wd4267)
add_executable(ciderserver
  src/server.cpp src/server_calls.cpp src/server_sockets.cpp src/server_memory.cpp src/sandbox.cpp
  src/sandbox_files.cpp src/inet.cpp src/interfaces.cpp src/patch.cpp src/mach.cpp src/mach_kernel.cpp
  src/mach_answers.cpp src/mach_channels.cpp src/surfaces.cpp src/xnu_env.cpp src/chkstk.asm ${BOTH})
foreach(t ciderparts cider cidertest ciderserver)
  target_compile_options(${t} PRIVATE $<$<COMPILE_LANGUAGE:CXX>:/W3 /utf-8 /wd4996 /wd4244 /wd4267 /wd4018 /wd4838 /wd4309>)
  # Windows' own shadow stacks and control flow guard would reject Mac code; both are opt-in per program.
  if(NOT t STREQUAL ciderparts)
    target_link_options(${t} PRIVATE /CETCOMPAT:NO /STACK:8388608)
  endif()
endforeach()
target_include_directories(ciderserver PRIVATE build/xnu/include)
# Loaded with the first window: a forked copy of a process that has them crashes in them.
foreach(t cider cidertest)
  target_link_options(${t} PRIVATE
    /DELAYLOAD:user32.dll /DELAYLOAD:gdi32.dll /DELAYLOAD:dwmapi.dll /DELAYLOAD:shell32.dll /DELAYLOAD:opengl32.dll
    /DELAYLOAD:mfplat.dll /DELAYLOAD:ole32.dll /DELAYLOAD:oleaut32.dll /DELAYLOAD:api-ms-win-core-winrt-l1-1-0.dll
    /DELAYLOAD:api-ms-win-core-winrt-string-l1-1-0.dll /DELAYLOAD:api-ms-win-core-winrt-error-l1-1-0.dll
    /DELAYLOAD:api-ms-win-core-winrt-error-l1-1-1.dll /DELAYLOAD:avrt.dll /DELAYLOAD:d3d11.dll /DELAYLOAD:dcomp.dll
    /DELAYLOAD:crypt32.dll)
endforeach()
target_link_libraries(ciderserver PRIVATE ${CMAKE_SOURCE_DIR}/build/xnu/xnu.lib legacy_stdio_definitions.lib)
# The thing to double-click, one folder up.
add_executable(Safari WIN32 src/launch.cpp src/launch.rc)
target_compile_options(Safari PRIVATE /W3 /utf-8)
set_target_properties(Safari PROPERTIES RUNTIME_OUTPUT_DIRECTORY ${CMAKE_SOURCE_DIR})
# Protected films with Windows' own PlayReady (playready/); cider.exe starts it for the first one.
add_executable(ciderfilm WIN32 playready/film.cpp playready/protected.cpp)
target_compile_options(ciderfilm PRIVATE /W3 /utf-8 /wd4996 /wd4244)
target_compile_definitions(ciderfilm PRIVATE _WIN32_WINNT=0x0A00 UNICODE)
target_link_options(ciderfilm PRIVATE /ENTRY:wmainCRTStartup)
