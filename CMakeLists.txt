cmake_minimum_required(VERSION 3.21)
project(swbf2_online_gc LANGUAGES C CXX)

# The game is a 32-bit program, so both DLLs must be 32-bit.
if(NOT CMAKE_SIZEOF_VOID_P EQUAL 4)
   message(FATAL_ERROR "Configure a 32-bit build: cmake -S . -B build -A Win32")
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Link the C++ runtime statically, so players need no Visual C++ redistributable.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

add_compile_definitions(WIN32_LEAN_AND_MEAN NOMINMAX _CRT_SECURE_NO_WARNINGS)

# Put every built DLL in build/<Config>/ next to each other.
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/$<CONFIG>)
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/$<CONFIG>)

# --- Microsoft Detours (MIT), git submodule in third_party/Detours ----------
# Same hooking library BF2GameExt uses, so hooks on the same function stack.
set(DETOURS_SRC ${CMAKE_SOURCE_DIR}/third_party/Detours/src)
if(NOT EXISTS ${DETOURS_SRC}/detours.cpp)
   message(FATAL_ERROR "Detours is missing. Run: git submodule update --init")
endif()
add_library(detours STATIC
   ${DETOURS_SRC}/detours.cpp
   ${DETOURS_SRC}/modules.cpp
   ${DETOURS_SRC}/disasm.cpp
   ${DETOURS_SRC}/image.cpp
   ${DETOURS_SRC}/creatwth.cpp
   ${DETOURS_SRC}/disolx86.cpp
)
target_include_directories(detours PUBLIC ${DETOURS_SRC})
# Detours predates C++20's stricter rules; build it the way its own makefile does.
set_target_properties(detours PROPERTIES CXX_STANDARD 14)

# --- Voice: Opus (BSD) and RNNoise (BSD), downloaded on the first configure --
# Opus compresses the voice (as Discord, Mumble and the proximity chat mods
# do); RNNoise removes background noise and tells speech from noise. Both
# are checked against their published SHA-256 / SHA-512 before use.
include(FetchContent)
if(POLICY CMP0169)
   cmake_policy(SET CMP0169 OLD) # FetchContent_Populate for RNNoise's files, compiled below
endif()
set(OPUS_BUILD_SHARED_LIBRARY OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
# No neural-network extras (they need large model files); RNNoise does the noise.
set(OPUS_DRED OFF CACHE BOOL "" FORCE)
set(OPUS_OSCE OFF CACHE BOOL "" FORCE)
set(OPUS_DEEP_PLC OFF CACHE BOOL "" FORCE)
# Opus picks its own C runtime; the mod links it statically (see above), so Opus must too.
set(OPUS_STATIC_RUNTIME ON CACHE BOOL "" FORCE)
FetchContent_Declare(opus
   URL https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz
   URL_HASH SHA256=65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
   DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_MakeAvailable(opus)

# RNNoise 0.2 builds with autotools, so its sources are compiled here. Its
# trained model is a separate download (too large for its git repository).
FetchContent_Declare(rnnoise
   URL https://github.com/xiph/rnnoise/archive/v0.2.tar.gz
   URL_HASH SHA512=0f7de78494e0f2421c09871e9328437b64d021fd046c2198b836e84028995b43a56d113fb5ebc0bd76c1cb308a9cc53f67d6de5c1f67281248af492eab534bbc
   DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_Declare(rnnoise_model
   URL https://media.xiph.org/rnnoise/models/rnnoise_data-0a8755f8e2d834eff6a54714ecc7d75f9932e845df35f8b59bc52a7cfe6e8b37.tar.gz
   URL_HASH SHA512=b327d2fc5095be9ed66c5246a86b1a1ce180e9de875c4e5e8778f975560d1f035da40a8686dc1c3fd91c8e709be65d2638eccaa9f866b6f3d85f8d0d16bd2184
   DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_GetProperties(rnnoise)
if(NOT rnnoise_POPULATED)
   FetchContent_Populate(rnnoise)
endif()
FetchContent_GetProperties(rnnoise_model)
if(NOT rnnoise_model_POPULATED)
   FetchContent_Populate(rnnoise_model)
endif()
# Their licenses go in the players' zip with gct.dll (tools/package.ps1).
configure_file(${opus_SOURCE_DIR}/COPYING ${CMAKE_BINARY_DIR}/licenses/opus-COPYING.txt COPYONLY)
configure_file(${rnnoise_SOURCE_DIR}/COPYING ${CMAKE_BINARY_DIR}/licenses/rnnoise-COPYING.txt COPYONLY)
file(GLOB_RECURSE RNNOISE_DATA_C ${rnnoise_model_SOURCE_DIR}/rnnoise_data.c)
file(GLOB_RECURSE RNNOISE_DATA_H ${rnnoise_model_SOURCE_DIR}/rnnoise_data.h)
if(NOT RNNOISE_DATA_C OR NOT RNNOISE_DATA_H)
   message(FATAL_ERROR "The RNNoise model download has no rnnoise_data.c / rnnoise_data.h")
endif()
list(GET RNNOISE_DATA_C 0 RNNOISE_DATA_C)
list(GET RNNOISE_DATA_H 0 RNNOISE_DATA_H)
get_filename_component(RNNOISE_DATA_DIR ${RNNOISE_DATA_H} DIRECTORY)
set(RNN_SRC ${rnnoise_SOURCE_DIR}/src)
add_library(rnnoise STATIC
   ${RNN_SRC}/denoise.c ${RNN_SRC}/rnn.c ${RNN_SRC}/pitch.c ${RNN_SRC}/kiss_fft.c
   ${RNN_SRC}/celt_lpc.c ${RNN_SRC}/nnet.c ${RNN_SRC}/nnet_default.c
   ${RNN_SRC}/parse_lpcnet_weights.c ${RNN_SRC}/rnnoise_tables.c
   ${RNNOISE_DATA_C})
# The model's header goes first, so the downloaded one is used.
target_include_directories(rnnoise PRIVATE ${RNNOISE_DATA_DIR} ${RNN_SRC}
   PUBLIC ${rnnoise_SOURCE_DIR}/include)
# RNNoise's neural network code shares a few headers with Opus (os_support.h
# and what it includes), which its own build gets from Opus. Searched last,
# so RNNoise's own headers always win.
target_include_directories(rnnoise AFTER PRIVATE ${opus_SOURCE_DIR}/celt ${opus_SOURCE_DIR}/include)
if(MSVC)
   target_compile_options(rnnoise PRIVATE /wd4244 /wd4305 /wd4018 /wd4996 /wd4005 /O2)
   # RNNoise's fast (SSE2) code is not used: with it, Visual Studio's 32-bit
   # compiler crashed building RNNoise (0.9.84). Its plain C code is slower,
   # but it runs on the microphone's own thread, so it cannot hold up the
   # voices being played.
endif()

# --- dsound.dll: the small loader the game picks up automatically -----------
add_library(proxy_loader SHARED
   src/loader/dllmain.cpp
   src/loader/proxy.def
)
set_target_properties(proxy_loader PROPERTIES OUTPUT_NAME dsound)

# --- gct.dll: the mod -------------------------------------------------------
add_library(gct SHARED
   src/gct/gct_main.cpp
   src/gct/log.cpp
   src/gct/exe_check.cpp
   src/gct/hooks.cpp
   src/gct/lua_bridge.cpp
   src/gct/gc_sync.cpp
    src/gct/battle.cpp
   src/gct/battle_fixes.cpp
   src/gct/voice.cpp
   src/gct/mic.cpp
   src/gct/net_trace.cpp
   src/gct/net_objects.cpp
   src/gc/value.cpp
   src/net/wire.cpp
   src/net/local_transport.cpp
   src/net/steam_transport.cpp
   src/net/net.cpp
)
target_link_libraries(gct PRIVATE bcrypt detours ws2_32 winmm opus rnnoise)

# --- gct_peer.exe: stand-in second player for the network tests ------------
add_executable(gct_peer
   tools/peer/gct_peer.cpp
   src/net/wire.cpp
   src/net/local_transport.cpp
)
target_link_libraries(gct_peer PRIVATE ws2_32)
