cmake_minimum_required(VERSION 3.20)
project(cider CXX ASM_MASM)
set(CMAKE_CXX_STANDARD 20)
string(REPLACE "/EHsc" "/EHa" CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS}")
# cider runs one Mac program; ciderserver holds what the Mac processes share, with the Mach kernel code of scripts/build-xnu.sh.
set(BOTH src/base.cpp src/profile.cpp src/vm.cpp src/files.cpp src/events.cpp)
add_executable(cider src/main.cpp src/client.cpp src/instance.cpp src/inet.cpp src/proc.cpp src/window.cpp src/dialogs.cpp src/place.cpp src/reading.cpp src/notes.cpp src/gl.cpp src/libraries.cpp src/ahead.cpp src/media.cpp src/film.cpp src/sound.cpp src/sockets.cpp src/linux.cpp src/threads.cpp src/patch.cpp src/entry.asm ${BOTH})
add_executable(ciderserver src/server.cpp src/mach.cpp src/surfaces.cpp src/xnu_env.cpp src/chkstk.asm ${BOTH})
foreach(t cider ciderserver)
  target_compile_options(${t} PRIVATE $<$<COMPILE_LANGUAGE:CXX>:/W3 /utf-8 /wd4996 /wd4244 /wd4267 /wd4018 /wd4838 /wd4309>)
  # Windows' own shadow stacks and control flow guard would reject Mac code; both are opt-in per program.
  target_link_options(${t} PRIVATE /CETCOMPAT:NO /STACK:8388608)
endforeach()
target_include_directories(ciderserver PRIVATE build/xnu/include)
# Loaded with the first window: a forked copy of a process that has them crashes in them.
target_link_options(cider PRIVATE /DELAYLOAD:user32.dll /DELAYLOAD:gdi32.dll /DELAYLOAD:dwmapi.dll /DELAYLOAD:shell32.dll /DELAYLOAD:opengl32.dll /DELAYLOAD:mfplat.dll /DELAYLOAD:ole32.dll /DELAYLOAD:oleaut32.dll /DELAYLOAD:api-ms-win-core-winrt-l1-1-0.dll /DELAYLOAD:api-ms-win-core-winrt-string-l1-1-0.dll /DELAYLOAD:api-ms-win-core-winrt-error-l1-1-0.dll /DELAYLOAD:api-ms-win-core-winrt-error-l1-1-1.dll /DELAYLOAD:avrt.dll /DELAYLOAD:d3d11.dll /DELAYLOAD:dcomp.dll /DELAYLOAD:crypt32.dll)
target_link_libraries(ciderserver PRIVATE ${CMAKE_SOURCE_DIR}/build/xnu/xnu.lib legacy_stdio_definitions.lib)
# The thing to double-click, one folder up.
add_executable(Safari WIN32 src/launch.cpp)
target_compile_options(Safari PRIVATE /W3 /utf-8)
set_target_properties(Safari PROPERTIES RUNTIME_OUTPUT_DIRECTORY ${CMAKE_SOURCE_DIR})
# Protected films with Windows' own PlayReady (playready/); cider.exe starts it for the first one.
add_executable(ciderfilm WIN32 playready/film.cpp playready/protected.cpp)
target_compile_options(ciderfilm PRIVATE /W3 /utf-8 /wd4996 /wd4244)
target_compile_definitions(ciderfilm PRIVATE _WIN32_WINNT=0x0A00 UNICODE)
target_link_options(ciderfilm PRIVATE /ENTRY:wmainCRTStartup)
