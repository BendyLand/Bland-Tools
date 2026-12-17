cmake_minimum_required(VERSION 3.16)
project(blandtools VERSION 0.3.1 LANGUAGES C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

option(BLAND_ENABLE_LZMA "Use liblzma (XZ + BCJ) for higher binary compression when available" ON)
option(BLAND_BUILD_SUBTOOLS "Invoke platform build script to build & pack all child subtools" ON)
set(BLAND_TOOLS "blcap blconv bldiff blfmt blmake blmath" CACHE STRING "Space-separated subtools to embed")

set(ZLIB_DIR "${CMAKE_CURRENT_SOURCE_DIR}/blmake/contrib/zlib")
set(ZLIB_DEC_SRCS
    "${ZLIB_DIR}/adler32.c"
    "${ZLIB_DIR}/crc32.c"
    "${ZLIB_DIR}/inffast.c"
    "${ZLIB_DIR}/inflate.c"
    "${ZLIB_DIR}/inftrees.c"
    "${ZLIB_DIR}/uncompr.c"
    "${ZLIB_DIR}/zutil.c"
)
set(ZLIB_ENC_SRCS
    ${ZLIB_DEC_SRCS}
    "${ZLIB_DIR}/compress.c"
    "${ZLIB_DIR}/deflate.c"
    "${ZLIB_DIR}/trees.c"
)

find_package(LibLZMA QUIET)

add_executable(blandtools-stub main.c ${ZLIB_DEC_SRCS})
target_include_directories(blandtools-stub PRIVATE "${ZLIB_DIR}" "${CMAKE_CURRENT_SOURCE_DIR}")

if(NOT CMAKE_CROSSCOMPILING)
    add_executable(bland-packer tools/pack.c ${ZLIB_ENC_SRCS})
    target_include_directories(bland-packer PRIVATE "${ZLIB_DIR}" "${CMAKE_CURRENT_SOURCE_DIR}")
endif()

if(BLAND_ENABLE_LZMA AND LibLZMA_FOUND)
    target_compile_definitions(blandtools-stub PRIVATE BLAND_USE_LZMA=1)
    target_link_libraries(blandtools-stub PRIVATE LibLZMA::LibLZMA)
    if(TARGET bland-packer)
        target_compile_definitions(bland-packer PRIVATE BLAND_USE_LZMA=1)
        target_link_libraries(bland-packer PRIVATE LibLZMA::LibLZMA)
    endif()
endif()

if(BLAND_BUILD_SUBTOOLS)
    if(WIN32)
        add_custom_target(blandtools ALL
            COMMAND powershell -ExecutionPolicy Bypass -File "${CMAKE_CURRENT_SOURCE_DIR}/scripts/build.ps1"
            WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
            COMMENT "Building child subtools and packing blandtools.exe"
        )
    else()
        add_custom_target(blandtools ALL
            COMMAND "${CMAKE_CURRENT_SOURCE_DIR}/scripts/build.sh" --tools "${BLAND_TOOLS}"
            WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
            COMMENT "Building child subtools and packing blandtools"
        )
    endif()
endif()
