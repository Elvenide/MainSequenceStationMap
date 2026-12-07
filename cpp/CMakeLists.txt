cmake_minimum_required(VERSION 3.20)
project(ElvenidesStationMapNative LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT MSVC)
    message(FATAL_ERROR "UE4SS C++ mods require MSVC (x64 /MD Release) to match UE4SS.dll ABI.")
endif()

# Generate UE4SS.lib import library directly from our minimal .def file
# (contains only the exact UE4SS v3.0.1 C++ symbols we call — zero full SDK needed!)
set(UE4SS_DEF "${CMAKE_CURRENT_SOURCE_DIR}/ue4ss_exports.def")
set(UE4SS_LIB "${CMAKE_CURRENT_BINARY_DIR}/UE4SS.lib")

find_program(MSVC_LIB_TOOL NAMES lib.exe REQUIRED)

add_custom_command(
    OUTPUT "${UE4SS_LIB}"
    COMMAND "${MSVC_LIB_TOOL}" /NOLOGO /MACHINE:X64 /DEF:"${UE4SS_DEF}" /OUT:"${UE4SS_LIB}"
    DEPENDS "${UE4SS_DEF}"
    COMMENT "Generating UE4SS.lib import library from ue4ss_exports.def"
)
add_custom_target(generate_ue4ss_lib DEPENDS "${UE4SS_LIB}")

add_library(main SHARED
    src/dllmain.cpp
)

add_dependencies(main generate_ue4ss_lib)

target_include_directories(main PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
)

target_link_libraries(main PRIVATE "${UE4SS_LIB}")

# Match UE4SS Game__Shipping__Win64 (/MD dynamic release CRT, /O2, SEH /EHa)
target_compile_options(main PRIVATE /O2 /MD /EHa /W3 /DNDEBUG)
set_target_properties(main PROPERTIES
    OUTPUT_NAME "main"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/../dlls"
    RUNTIME_OUTPUT_DIRECTORY_RELEASE "${CMAKE_CURRENT_SOURCE_DIR}/../dlls"
)
