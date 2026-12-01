# CPU identity is insufficient: these are two independent Apple platforms.
if(NOT E0_APPLE_PLATFORM MATCHES "^(iphoneos|iphonesimulator)$")
  message(FATAL_ERROR "Use ios-device.cmake or ios-simulator.cmake")
endif()
if(DEFINED E0_CONFIGURED_APPLE_PLATFORM AND
   NOT E0_CONFIGURED_APPLE_PLATFORM STREQUAL E0_APPLE_PLATFORM)
  message(FATAL_ERROR "Never reuse one E0 build directory for device and simulator")
endif()
set(E0_CONFIGURED_APPLE_PLATFORM "${E0_APPLE_PLATFORM}" CACHE STRING "E0 platform identity")
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "E0 CPU architecture" FORCE)
set(CMAKE_OSX_DEPLOYMENT_TARGET "26.0" CACHE STRING "Initial iPadOS lifecycle cohort" FORCE)

execute_process(COMMAND /usr/bin/xcrun --sdk "${E0_APPLE_PLATFORM}" --show-sdk-path
  OUTPUT_VARIABLE E0_SDK_PATH OUTPUT_STRIP_TRAILING_WHITESPACE
  RESULT_VARIABLE E0_SDK_RESULT ERROR_VARIABLE E0_SDK_ERROR)
if(NOT E0_SDK_RESULT EQUAL 0 OR NOT IS_DIRECTORY "${E0_SDK_PATH}")
  message(FATAL_ERROR "Cannot locate ${E0_APPLE_PLATFORM} SDK: ${E0_SDK_ERROR}")
endif()
set(CMAKE_OSX_SYSROOT "${E0_SDK_PATH}" CACHE PATH "Verified target SDK" FORCE)
foreach(E0_LANGUAGE C CXX OBJC OBJCXX)
  if(E0_LANGUAGE MATCHES "^(CXX|OBJCXX)$")
    set(E0_CLANG_NAME clang++)
  else()
    set(E0_CLANG_NAME clang)
  endif()
  execute_process(COMMAND /usr/bin/xcrun --sdk "${E0_APPLE_PLATFORM}" --find "${E0_CLANG_NAME}"
    OUTPUT_VARIABLE E0_CLANG_PATH OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE E0_CLANG_RESULT)
  if(NOT E0_CLANG_RESULT EQUAL 0)
    message(FATAL_ERROR "Cannot locate target compiler ${E0_CLANG_NAME}")
  endif()
  set(CMAKE_${E0_LANGUAGE}_COMPILER "${E0_CLANG_PATH}" CACHE FILEPATH "Selected Xcode compiler" FORCE)
endforeach()

if(E0_TARGET_PREFIX)
  set(E0_RESOLVED_TARGET_PREFIX "${E0_TARGET_PREFIX}")
elseif(E0_PREFIX)
  set(E0_RESOLVED_TARGET_PREFIX "${E0_PREFIX}")
else()
  get_filename_component(E0_RESOLVED_TARGET_PREFIX
    "${CMAKE_CURRENT_LIST_DIR}/../prefix/${E0_APPLE_PLATFORM}" ABSOLUTE)
endif()
set(E0_TARGET_PREFIX "${E0_RESOLVED_TARGET_PREFIX}" CACHE PATH "Only target dependency prefix")
set(CMAKE_FIND_ROOT_PATH "${E0_TARGET_PREFIX};${E0_SDK_PATH}")
set(CMAKE_PREFIX_PATH "${E0_TARGET_PREFIX}" CACHE STRING "Target packages only" FORCE)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_FIND_USE_PACKAGE_REGISTRY FALSE)
set(CMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY FALSE)
set(CMAKE_FIND_USE_SYSTEM_ENVIRONMENT_PATH FALSE)
# iOS changes CMake's system paths; keep actual host build tools explicitly visible.
# No Homebrew target library search is introduced by these program-only paths.
get_filename_component(E0_CLANG_BIN "${E0_CLANG_PATH}" DIRECTORY)
list(PREPEND CMAKE_PROGRAM_PATH "${E0_CLANG_BIN}" /usr/bin /bin)
if(E0_HOST_TOOLS_PREFIX)
  list(PREPEND CMAKE_PROGRAM_PATH "${E0_HOST_TOOLS_PREFIX}/bin")
endif()

if(CMAKE_GENERATOR STREQUAL "Unix Makefiles")
  # /usr/bin/make forwards to Xcode's make. With Xcode on "Codex SSD", GNU
  # make's automatic recursive $(MAKE) contains unescaped whitespace. A
  # symlink to the real host executable preserves argv[0] without spaces.
  execute_process(COMMAND /usr/bin/xcrun --find make OUTPUT_VARIABLE E0_REAL_MAKE
    OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE E0_MAKE_RESULT)
  if(NOT E0_MAKE_RESULT EQUAL 0)
    message(FATAL_ERROR "Cannot locate host make")
  endif()
  if(E0_REAL_MAKE MATCHES "[ \t]")
    execute_process(COMMAND /usr/bin/id -u OUTPUT_VARIABLE E0_HOST_UID OUTPUT_STRIP_TRAILING_WHITESPACE)
    set(E0_HOST_MAKE_ALIAS "/tmp/e0-host-tools-${E0_HOST_UID}/bin/make")
    get_filename_component(E0_HOST_MAKE_ALIAS_BIN "${E0_HOST_MAKE_ALIAS}" DIRECTORY)
    file(MAKE_DIRECTORY "${E0_HOST_MAKE_ALIAS_BIN}")
    if(IS_SYMLINK "${E0_HOST_MAKE_ALIAS}")
      file(READ_SYMLINK "${E0_HOST_MAKE_ALIAS}" E0_EXISTING_MAKE_LINK)
      if(NOT E0_EXISTING_MAKE_LINK STREQUAL E0_REAL_MAKE)
        message(FATAL_ERROR "Existing E0 host make alias targets another Xcode; choose a fresh host-tools directory")
      endif()
    elseif(EXISTS "${E0_HOST_MAKE_ALIAS}")
      message(FATAL_ERROR "Refusing to replace existing host-tool file ${E0_HOST_MAKE_ALIAS}")
    else()
      file(CREATE_LINK "${E0_REAL_MAKE}" "${E0_HOST_MAKE_ALIAS}" SYMBOLIC RESULT E0_MAKE_LINK_RESULT)
      if(NOT E0_MAKE_LINK_RESULT STREQUAL "0")
        message(FATAL_ERROR "Cannot create host make alias: ${E0_MAKE_LINK_RESULT}")
      endif()
    endif()
    set(CMAKE_MAKE_PROGRAM "${E0_HOST_MAKE_ALIAS}" CACHE FILEPATH "No-space host make entrypoint" FORCE)
  else()
    set(CMAKE_MAKE_PROGRAM "${E0_REAL_MAKE}" CACHE FILEPATH "Selected Xcode host make" FORCE)
  endif()
endif()

# Try-compile only checks compilation; a static archive is never device signing evidence.
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_INTERPROCEDURAL_OPTIMIZATION OFF CACHE BOOL "Inspectable E0 objects" FORCE)
set(CMAKE_C_FLAGS_INIT "-fsigned-char")
set(CMAKE_CXX_FLAGS_INIT "-fsigned-char -fexceptions -frtti")
set(CMAKE_OBJC_FLAGS_INIT "-fsigned-char")
set(CMAKE_OBJCXX_FLAGS_INIT "-fsigned-char -fexceptions -frtti")
set(CMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO)
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES
  E0_PREFIX E0_TARGET_PREFIX E0_HOST_TOOLS_PREFIX E0_CONFIGURED_APPLE_PLATFORM)

# Do not force C++17 here: retained OpenMeshCraft targets require C++20.
# Each ExternalProject must explicitly forward this toolchain, target prefix and
# host-tools prefix. Configure/Make recipes additionally need a target compiler,
# SDK and deployment flags; this outer CMake file cannot retarget them alone.
