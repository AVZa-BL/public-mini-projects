cmake_minimum_required(VERSION 3.22)
project(mt_jni C CXX)

# whisper.cpp at the tag pinned in tools/fetch_whisper_cpp.sh (run that first).
set(WHISPER_DIR "${CMAKE_CURRENT_LIST_DIR}/../../../../third_party/whisper.cpp")
if (NOT EXISTS "${WHISPER_DIR}/CMakeLists.txt")
    message(FATAL_ERROR "whisper.cpp is not in ${WHISPER_DIR}: run tools/fetch_whisper_cpp.sh")
endif()

# Shared libraries, with the ggml CPU code built once per CPU feature set (libggml-cpu-android_armv8.0_1.so ...
# libggml-cpu-android_armv9.2_2.so on arm64). At start the app loads the best one the phone can run
# (WhisperNative.load -> ggml_backend_load_all_from_path).
set(BUILD_SHARED_LIBS ON CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_BACKEND_DL ON CACHE BOOL "" FORCE)
set(GGML_CPU_ALL_VARIANTS ON CACHE BOOL "" FORCE)
set(WHISPER_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_SERVER OFF CACHE BOOL "" FORCE)

add_subdirectory(${WHISPER_DIR} whisper.cpp EXCLUDE_FROM_ALL)

add_library(mt_jni SHARED mt_jni.c speech_segments.c)
target_link_libraries(mt_jni PRIVATE whisper ggml android log)
