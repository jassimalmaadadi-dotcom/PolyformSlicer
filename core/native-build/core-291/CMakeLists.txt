cmake_minimum_required(VERSION 3.24)
project(E0SlicerCore LANGUAGES C CXX OBJCXX)

# The driver reuses the pinned core target/source lists without configuring the
# desktop shell. Older bundled subprojects need the explicit CMake4 policy floor.
set(CMAKE_POLICY_VERSION_MINIMUM 3.5 CACHE STRING "Bundled source policy floor")
if(POLICY CMP0167)
  cmake_policy(SET CMP0167 OLD)
endif()
set(E0_UPSTREAM "${CMAKE_CURRENT_LIST_DIR}/../upstream-291" CACHE PATH "Isolated pinned source")
set(E0_PREFIX "" CACHE PATH "Target-specific installed dependency prefix")
option(E0_BUILD_HOST_HARNESS "Build a runnable native host CLI" OFF)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_INTERPROCEDURAL_OPTIMIZATION OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
  set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "Explicit Apple Silicon experiment target" FORCE)
endif()
set(SLIC3R_STATIC ON)
set(SLIC3R_GUI OFF)
set(SLIC3R_PCH OFF)
set(SLIC3R_PROFILE OFF)
set(SLIC3R_ENC_CHECK OFF CACHE BOOL "No target execution during cross-build" FORCE)
set(SLIC3R_ENABLE_OPENMESHCRAFT_BOOLEAN ON)
set(SLIC3R_ALLOW_MCUT_BOOLEAN OFF)
set(IS_CROSS_COMPILE ${CMAKE_CROSSCOMPILING})
set(LIBDIR "${E0_UPSTREAM}/src")
set(LIBDIR_BIN "${CMAKE_BINARY_DIR}/upstream-src")
if(NOT EXISTS "${E0_UPSTREAM}/src/libslic3r/CMakeLists.txt")
  message(FATAL_ERROR "E0_UPSTREAM must be the isolated pinned checkout")
endif()
if(NOT E0_PREFIX OR NOT IS_DIRECTORY "${E0_PREFIX}")
  message(FATAL_ERROR "Build the target dependencies and supply -DE0_PREFIX=<prefix>")
endif()
execute_process(COMMAND git rev-parse HEAD WORKING_DIRECTORY "${E0_UPSTREAM}"
  OUTPUT_VARIABLE E0_SOURCE_COMMIT OUTPUT_STRIP_TRAILING_WHITESPACE
  RESULT_VARIABLE E0_GIT_RESULT)
if(NOT E0_GIT_RESULT EQUAL 0 OR NOT E0_SOURCE_COMMIT STREQUAL "56a57d00a591360cf41bf21383915ee5bf357be5")
  message(FATAL_ERROR "Unexpected upstream baseline; do not silently retarget the experiment")
endif()
include("${E0_UPSTREAM}/version.inc")
set(SLIC3R_BUILD_ID "E0-${E0_SOURCE_COMMIT}")
# Upstream stamps its version header at each configure. Freeze the first actual
# build epoch to avoid recompiling every core member after a link-only repair.
# SOURCE_DATE_EPOCH is CMake's documented timestamp input; this changes metadata,
# not slicing operations. Execution dates remain in the per-attempt evidence.
set(_e0_epoch_file "${CMAKE_BINARY_DIR}/.e0-build-epoch")
if(EXISTS "${_e0_epoch_file}")
  file(READ "${_e0_epoch_file}" E0_BUILD_EPOCH)
  string(STRIP "${E0_BUILD_EPOCH}" E0_BUILD_EPOCH)
else()
  string(TIMESTAMP E0_BUILD_EPOCH "%s")
  file(WRITE "${_e0_epoch_file}" "${E0_BUILD_EPOCH}\n")
endif()
if(NOT E0_BUILD_EPOCH MATCHES "^[0-9]+$")
  message(FATAL_ERROR "Invalid frozen E0 build epoch")
endif()
set(ENV{SOURCE_DATE_EPOCH} "${E0_BUILD_EPOCH}")
list(PREPEND CMAKE_PREFIX_PATH "${E0_PREFIX}")
list(PREPEND CMAKE_MODULE_PATH "${E0_UPSTREAM}/cmake/modules")
set(Boost_USE_STATIC_LIBS ON)
set(Boost_NO_SYSTEM_PATHS ON)
set(BOOST_ROOT "${E0_PREFIX}")
set(OPENVDB_ROOT "${E0_PREFIX}")
set(OPENVDB_USE_STATIC_LIBS ON)
set(USE_BLOSC TRUE)
find_package(Threads REQUIRED)
if(APPLE)
  # Static try-compiles cannot prove iconv symbols exist in libc. Both selected
  # Apple SDKs provide the separate public libiconv; require that real library.
  set(Iconv_IS_BUILT_IN FALSE CACHE INTERNAL "Apple SDK iconv needs explicit linkage" FORCE)
endif()
find_package(Iconv REQUIRED)
if(APPLE)
  # SDK headers already belong to the compiler sysroot. Avoid injecting the SDK
  # usr/include directory ahead of libc++ through an imported target interface.
  set_property(TARGET Iconv::Iconv PROPERTY INTERFACE_INCLUDE_DIRECTORIES "")
endif()
find_package(Boost 1.83 REQUIRED COMPONENTS system filesystem thread log locale regex chrono atomic date_time iostreams)
find_package(TBB REQUIRED CONFIG)
find_package(OpenSSL REQUIRED)
find_package(ZLIB REQUIRED)
find_package(PNG REQUIRED)
find_package(EXPAT REQUIRED)
find_package(cereal REQUIRED CONFIG)
find_package(NLopt 1.4 REQUIRED)
find_package(OpenVDB 5.0 REQUIRED COMPONENTS openvdb)
find_package(libnoise REQUIRED)
find_package(OpenMeshCraft REQUIRED CONFIG)
if(NOT TARGET OpenMeshCraftBoolean)
  message(FATAL_ERROR "The pinned OpenMeshCraftBoolean wrapper is required; no MCUT fallback")
endif()
set(SLIC3R_HAS_OPENMESHCRAFT_BOOLEAN TRUE CACHE INTERNAL "Required E0 backend" FORCE)

add_library(boost_headeronly INTERFACE)
target_link_libraries(boost_headeronly INTERFACE Boost::boost)
target_compile_definitions(boost_headeronly INTERFACE BOOST_ASIO_DISABLE_KQUEUE)
add_library(boost_libs INTERFACE)
target_link_libraries(boost_libs INTERFACE boost_headeronly Boost::system Boost::filesystem
  Boost::thread Boost::log Boost::locale Boost::regex Boost::chrono Boost::atomic
  Boost::date_time Boost::iostreams)
function(slic3r_remap_configs)
  # No MSVC configuration remapping is needed in this Apple-only experiment.
endfunction()

include_directories("${LIBDIR}" "${LIBDIR_BIN}/platform" "${LIBDIR}/libigl")
include_directories(BEFORE SYSTEM "${LIBDIR}/eigen")
add_compile_options("$<$<COMPILE_LANGUAGE:CXX>:-fsigned-char>"
  "$<$<COMPILE_LANGUAGE:OBJCXX>:-fsigned-char>"
  "$<$<COMPILE_LANGUAGE:CXX>:-fexceptions>"
  "$<$<COMPILE_LANGUAGE:CXX>:-frtti>")
add_compile_definitions(E0_DISABLE_REMOTE_LOG_KEY=1)
add_compile_definitions(STUDIO_UPSTREAM_COMPACT_ARC_VECTORS=1)
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  add_compile_definitions(E0_IPADOS=1)
endif()

foreach(_bundled build-utils admesh boost clipper clipper2 miniz minilzo glu-libtess qhull Shiny semver libigl mcut libnest2d)
  add_subdirectory("${LIBDIR}/${_bundled}" "${LIBDIR_BIN}/${_bundled}")
endforeach()
add_subdirectory("${LIBDIR}/libslic3r" "${LIBDIR_BIN}/libslic3r")
# LogSink's optional remote key lookup is explicitly disabled for E0; its local
# AES helper and bbs_3mf crypto remain real retained implementations.
target_sources(libslic3r PRIVATE "${LIBDIR}/slic3r/Utils/BBLUtil.cpp"
  "${LIBDIR}/slic3r/Utils/ColorSpaceConvert.cpp")
set_source_files_properties("${LIBDIR}/slic3r/Utils/ColorSpaceConvert.cpp"
  TARGET_DIRECTORY libslic3r
  PROPERTIES COMPILE_DEFINITIONS E0_HEADLESS_COLOR_MATH=1)
target_link_libraries(libslic3r OpenSSL::Crypto Iconv::Iconv)
target_include_directories(libslic3r PUBLIC "${LIBDIR}" "${LIBDIR}/eigen")

set(_harness "${CMAKE_CURRENT_LIST_DIR}/../harness-291")
foreach(_source CoreSliceHarness.cpp CoreSliceHarness.hpp NanoSVGImplementation.cpp)
  if(NOT EXISTS "${_harness}/${_source}")
    message(FATAL_ERROR "Harness source not yet ready: ${_harness}/${_source}")
  endif()
endforeach()
add_library(E0CoreHarness STATIC "${_harness}/CoreSliceHarness.cpp" "${_harness}/NanoSVGImplementation.cpp")
target_include_directories(E0CoreHarness PUBLIC "${_harness}")
target_compile_definitions(E0CoreHarness PRIVATE E0_SOURCE_COMMIT="${E0_SOURCE_COMMIT}")
target_link_libraries(E0CoreHarness PUBLIC libslic3r OpenSSL::Crypto)

add_executable(E0LinkProbe "${CMAKE_CURRENT_LIST_DIR}/LinkProbe.cpp")
target_link_libraries(E0LinkProbe PRIVATE E0CoreHarness)
if(APPLE)
  # Force retained core members into the probe so a tiny smoke fixture cannot
  # conceal unlinked STEP/SVG/Boolean/3MF paths through archive dead stripping.
  target_link_options(E0LinkProbe PRIVATE
    "LINKER:-force_load,$<TARGET_FILE:libslic3r>"
    "LINKER:-force_load,$<TARGET_FILE:libslic3r_cgal>")
endif()
if(E0_BUILD_HOST_HARNESS)
  if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
    message(FATAL_ERROR "Host CLI must not be built for the iOS target")
  endif()
  add_executable(E0HostSlice "${_harness}/E0HostSlice.cpp")
  target_link_libraries(E0HostSlice PRIVATE E0CoreHarness)
endif()

file(WRITE "${CMAKE_BINARY_DIR}/core-configure-manifest.txt"
  "source_commit=${E0_SOURCE_COMMIT}\nversion=${SLIC3R_VERSION}\nsystem=${CMAKE_SYSTEM_NAME}\narch=${CMAKE_OSX_ARCHITECTURES}\nsysroot=${CMAKE_OSX_SYSROOT}\ndeployment=${CMAKE_OSX_DEPLOYMENT_TARGET}\nprefix=${E0_PREFIX}\nupstream=${E0_UPSTREAM}\nharness=${_harness}\nbuild_type=${CMAKE_BUILD_TYPE}\ncxx_standard=${CMAKE_CXX_STANDARD}\nlto=${CMAKE_INTERPROCEDURAL_OPTIMIZATION}\nremote_log_key=disabled\nOpenMeshCraft=required\nGUI=excluded\n")
message(STATUS "E0 retains the computational source list; GUI and desktop entrypoints excluded")
