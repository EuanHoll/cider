# Builds the setup program. Called by build.cmd in this folder.
cmake_minimum_required(VERSION 3.20)
project(cider_setup C CXX RC)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreaded)           # nothing to install on the user's computer beforehand

# Free libraries for the formats in Apple's download, fetched at build time and checked: zlib (zlib licence), xz's
# liblzma (0BSD), bzip2 (BSD-like) and lzfse (BSD).
include(FetchContent)
set(BUILD_SHARED_LIBS OFF)
FetchContent_Declare(zlib
  URL https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz
  URL_HASH SHA256=9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23
  SOURCE_SUBDIR none)
FetchContent_Declare(bzip2
  URL https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz
  URL_HASH SHA256=ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269
  SOURCE_SUBDIR none)
FetchContent_Declare(lzfse
  URL https://github.com/lzfse/lzfse/archive/refs/tags/lzfse-1.0.tar.gz
  URL_HASH SHA256=cf85f373f09e9177c0b21dbfbb427efaedc02d035d2aade65eb58a3cbf9ad267
  SOURCE_SUBDIR none)
FetchContent_Declare(xz
  URL https://github.com/tukaani-project/xz/releases/download/v5.8.1/xz-5.8.1.tar.gz
  URL_HASH SHA256=507825b599356c10dca1cd720c9d0d0c9d5400b9de300af00e4d1ea150795543
  EXCLUDE_FROM_ALL)
set(XZ_NLS OFF CACHE BOOL "")
set(XZ_DOC OFF CACHE BOOL "")
FetchContent_MakeAvailable(zlib bzip2 lzfse xz)
set(Z ${zlib_SOURCE_DIR})
set(B ${bzip2_SOURCE_DIR})
set(L ${lzfse_SOURCE_DIR}/src)
add_library(codecs STATIC
  ${Z}/adler32.c ${Z}/crc32.c ${Z}/inffast.c ${Z}/inflate.c ${Z}/inftrees.c ${Z}/zutil.c
  ${B}/blocksort.c ${B}/huffman.c ${B}/crctable.c ${B}/randtable.c ${B}/compress.c ${B}/decompress.c ${B}/bzlib.c
  ${L}/lzfse_decode.c ${L}/lzfse_decode_base.c ${L}/lzfse_fse.c ${L}/lzvn_decode_base.c)
target_include_directories(codecs PUBLIC ${Z} ${B} ${L})
target_compile_definitions(codecs PRIVATE _CRT_SECURE_NO_WARNINGS)

add_library(reading STATIC dmg.cpp unpack.cpp pkg.cpp install.cpp)
target_link_libraries(reading PUBLIC codecs liblzma)
target_include_directories(reading PUBLIC ${xz_SOURCE_DIR}/src/liblzma/api)
target_compile_definitions(reading PUBLIC LZMA_API_STATIC)
target_compile_options(reading PUBLIC $<$<COMPILE_LANGUAGE:CXX>:/W3 /utf-8 /EHsc /wd4996 /wd4244 /wd4267 /wd4018>)

add_executable(CiderSetup WIN32 setup.cpp setup.rc)
set_target_properties(CiderSetup PROPERTIES OUTPUT_NAME "Cider Setup")
add_executable(setup-test EXCLUDE_FROM_ALL test.cpp)
foreach(t CiderSetup setup-test)
  target_link_libraries(${t} PRIVATE reading)
  target_link_options(${t} PRIVATE /MANIFEST:NO /PDBALTPATH:%_PDB%)
endforeach()
