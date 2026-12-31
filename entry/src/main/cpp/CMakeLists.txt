cmake_minimum_required(VERSION 3.5.0)
project(AgyProbe)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(probe_worker SHARED probe_worker.cpp)
target_link_libraries(probe_worker PUBLIC libhilog_ndk.z.so)

set_source_files_properties(rtld_shim.cpp PROPERTIES COMPILE_FLAGS "-fno-stack-protector -O2")

add_library(entry SHARED
    probe_napi.cpp
    elf_loader.cpp
    rtld_shim.cpp
)
target_link_libraries(entry PUBLIC libace_napi.z.so libhilog_ndk.z.so)
