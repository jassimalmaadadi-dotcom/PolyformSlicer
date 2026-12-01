# Autotools does not consume a CMake toolchain; pass a separate compiler/SDK
# environment and a genuinely distinct host triplet even on an arm64 Mac.
string(SHA256 _e0_alias_id "${CMAKE_BINARY_DIR}")
string(SUBSTRING "${_e0_alias_id}" 0 16 _e0_alias_id)
set(E0_ALIAS_ROOT "/private/tmp/e0-deps-${_e0_alias_id}")
set(_e0_autotools_prefix "${E0_ALIAS_ROOT}/prefix")
function(e0_alias_args name output)
  set(_source "${CMAKE_BINARY_DIR}/dep_${name}-prefix/src/dep_${name}")
  set(_args "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/run-in-alias.py"
    --alias-root "${E0_ALIAS_ROOT}" --source "${_source}" --prefix "${E0_PREFIX}"
    --name "${name}" --manifest "${CMAKE_BINARY_DIR}/deps-path-aliases.tsv")
  if(name STREQUAL "OpenSSL")
    list(APPEND _args --openssl-config "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/openssl-ios.conf")
  endif()
  execute_process(COMMAND ${_args} --prepare COMMAND_ERROR_IS_FATAL ANY)
  set(${output} "${_args}" PARENT_SCOPE)
endfunction()
set(_e0_cflags "${CMAKE_C_FLAGS} -O2 -fPIC")
set(_e0_cxxflags "${CMAKE_CXX_FLAGS} -O2 -fPIC")
set(_e0_cross_args "")
set(_e0_sdk_path "")
if(APPLE)
  if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
    execute_process(COMMAND xcrun --sdk "${_e0_sdk}" --show-sdk-path
      OUTPUT_VARIABLE _e0_sdk_path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    string(APPEND _e0_cflags " -target ${_e0_triple}")
    string(APPEND _e0_cxxflags " -target ${_e0_triple}")
    set(_e0_cross_args --host=aarch64-apple-darwin)
  else()
    execute_process(COMMAND xcrun --sdk macosx --show-sdk-path
      OUTPUT_VARIABLE _e0_sdk_path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    set(_e0_sdk macosx)
    if(CMAKE_OSX_ARCHITECTURES)
      string(APPEND _e0_cflags " -arch ${CMAKE_OSX_ARCHITECTURES}")
      string(APPEND _e0_cxxflags " -arch ${CMAKE_OSX_ARCHITECTURES}")
    endif()
    if(CMAKE_OSX_DEPLOYMENT_TARGET)
      string(APPEND _e0_cflags " -mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}")
      string(APPEND _e0_cxxflags " -mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}")
    endif()
  endif()
endif()
# Old configure scripts split absolute compiler/SDK paths at spaces. xcrun is
# a host tool with a stable path; its explicit SDK sets the correct SDKROOT.
set(_e0_privacy_config_arg "")
if(CMAKE_BUILD_TYPE STREQUAL "Release" AND E0_RELEASE_SOURCE_ROOT AND E0_RELEASE_BUILD_ROOT)
  if(IS_SYMLINK "${E0_ALIAS_ROOT}")
    message(FATAL_ERROR "Refusing a linked native dependency alias root")
  endif()
  file(MAKE_DIRECTORY "${E0_ALIAS_ROOT}")
  set(_config "${E0_ALIAS_ROOT}/release-paths.cfg")
  if(IS_SYMLINK "${_config}")
    message(FATAL_ERROR "Refusing a linked compiler path-map configuration")
  endif()
  e0_release_path_options(_e0_privacy_flags)
  list(APPEND _e0_privacy_flags "-ffile-prefix-map=${E0_ALIAS_ROOT}=/polyform/autotools")
  set(_config_contents "")
  foreach(_flag IN LISTS _e0_privacy_flags)
    string(REPLACE "\\" "\\\\" _flag "${_flag}")
    string(REPLACE "\"" "\\\"" _flag "${_flag}")
    string(APPEND _config_contents "\"${_flag}\"\n")
  endforeach()
  file(WRITE "${_config}" "${_config_contents}")
  set(_e0_privacy_config_arg " --config=${_config}")
endif()
set(_e0_autotools_env "CC=/usr/bin/xcrun --sdk ${_e0_sdk} clang${_e0_privacy_config_arg}"
  "CXX=/usr/bin/xcrun --sdk ${_e0_sdk} clang++${_e0_privacy_config_arg}"
  "CC_FOR_BUILD=/usr/bin/xcrun --sdk macosx clang" "CFLAGS=${_e0_cflags}" "CXXFLAGS=${_e0_cxxflags}"
  "AR=/usr/bin/xcrun ar" "RANLIB=/usr/bin/xcrun ranlib" "SDKROOT=${_e0_sdk_path}"
  "PKG_CONFIG_LIBDIR=${E0_PREFIX}/lib/pkgconfig" "PKG_CONFIG_PATH=${E0_PREFIX}/lib/pkgconfig")

function(e0_autotools name url hash)
  cmake_parse_arguments(A "" "" "DEPENDS;CONFIGURE_ARGS;PATCHES" ${ARGN})
  e0_alias_args("${name}" _alias_command)
  set(_patch "")
  if(A_PATCHES)
    set(_patch PATCH_COMMAND "${GIT_EXECUTABLE}" init --quiet <SOURCE_DIR>
      COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/apply-patches.py"
        --source <SOURCE_DIR> ${A_PATCHES})
  endif()
  ExternalProject_Add(dep_${name}
    EXCLUDE_FROM_ALL TRUE PREFIX "${CMAKE_BINARY_DIR}/dep_${name}-prefix"
    URL "${url}" URL_HASH "${hash}" DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    DOWNLOAD_DIR "${E0_DOWNLOAD_DIR}/${name}" ${_patch}
    BUILD_IN_SOURCE TRUE DEPENDS ${A_DEPENDS}
    CONFIGURE_COMMAND ${_alias_command} --
      "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/configure-autotools.py"
      --source "${E0_ALIAS_ROOT}/${name}" --cross "${CMAKE_CROSSCOMPILING}" --
      "${CMAKE_COMMAND}" -E env ${_e0_autotools_env}
      <SOURCE_DIR>/configure ${_e0_cross_args} "--prefix=${_e0_autotools_prefix}"
      --disable-shared --enable-static --disable-maintainer-mode ${A_CONFIGURE_ARGS}
    BUILD_COMMAND ${_alias_command} -- "${E0_MAKE_EXECUTABLE}" "-j${E0_INNER_JOBS}" MAKE=/usr/bin/make
    INSTALL_COMMAND ${_alias_command} -- "${E0_MAKE_EXECUTABLE}" -j1 MAKE=/usr/bin/make install
    STEP_TARGETS download patch configure
    LOG_DOWNLOAD TRUE LOG_CONFIGURE TRUE LOG_BUILD TRUE LOG_INSTALL TRUE LOG_OUTPUT_ON_FAILURE TRUE)
  e0_register(dep_${name} "${url}" "${hash}" "${A_PATCHES}" "${A_DEPENDS}")
endfunction()

e0_autotools(GMP
  https://github.com/bambulab/gmp/archive/refs/tags/6.2.1.tar.gz
  SHA256=705ae57ee2014b2c6fc0f572c85ee43276b99b6b256ee16c1a9d3a8c4e3609d5
  CONFIGURE_ARGS --enable-cxx
  PATCHES "${_deps}/GMP/0001-GMP_GCC15.patch" "${_deps}/GMP/0002-GMP_arm64_avoid_x18_reserved_on_darwin.patch")
e0_autotools(MPFR
  https://www.mpfr.org/mpfr-3.1.6/mpfr-3.1.6.tar.bz2
  SHA256=cf4f4b2d80abb79e820e78c8077b6725bbbb4e8f41896783c899087be0e94068
  DEPENDS dep_GMP CONFIGURE_ARGS "--with-gmp=${_e0_autotools_prefix}"
  PATCHES "${_e0_root}/patches/dependencies/mpfr-logical-prefix.patch")

# Use the same pinned OpenSSL source as the transport framework. Keep the
# base graph static with no assembly and preserve its explicit SDK selection.
set(_e0_openssl_arch darwin64-arm64)
set(_e0_openssl_config "")
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  # ios64-cross injects CROSS_TOP/CROSS_SDK and a hardcoded iOS7 minimum;
  # retain ios-common policy with the explicit E0 SDK/triple instead.
  set(_e0_openssl_arch e0-ios-arm64)
  set(_e0_openssl_config "--config=${E0_ALIAS_ROOT}/openssl-ios.conf")
elseif(NOT APPLE)
  message(FATAL_ERROR "Initial E0 dependency driver supports Apple host/device/simulator only")
endif()
e0_alias_args(OpenSSL _e0_openssl_alias_command)
set(_e0_openssl_prefix "/polyform/openssl")
set(_e0_openssl_install "${CMAKE_BINARY_DIR}/openssl-install")
set(_e0_openssl_url https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz)
set(_e0_openssl_hash SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a)
ExternalProject_Add(dep_OpenSSL
  EXCLUDE_FROM_ALL TRUE PREFIX "${CMAKE_BINARY_DIR}/dep_OpenSSL-prefix"
  URL "${_e0_openssl_url}"
  URL_HASH "${_e0_openssl_hash}"
  DOWNLOAD_EXTRACT_TIMESTAMP TRUE DOWNLOAD_DIR "${E0_DOWNLOAD_DIR}/OpenSSL"
  BUILD_IN_SOURCE TRUE
  CONFIGURE_COMMAND ${_e0_openssl_alias_command} -- "${CMAKE_COMMAND}" -E env ${_e0_autotools_env}
    <SOURCE_DIR>/Configure ${_e0_openssl_config} ${_e0_openssl_arch} "--prefix=${_e0_openssl_prefix}"
    "--openssldir=${_e0_openssl_prefix}/ssl" --libdir=lib
    no-shared no-asm no-tests no-ssl3-method no-dynamic-engine
  BUILD_COMMAND ${_e0_openssl_alias_command} -- "${E0_MAKE_EXECUTABLE}" "-j${E0_INNER_JOBS}" MAKE=/usr/bin/make build_libs
  INSTALL_COMMAND ${_e0_openssl_alias_command} -- "${E0_MAKE_EXECUTABLE}" -j1 MAKE=/usr/bin/make
    "DESTDIR=${_e0_openssl_install}" install_dev
    COMMAND "${CMAKE_COMMAND}" "-DSTAGED=${_e0_openssl_install}${_e0_openssl_prefix}"
      "-DPREFIX=${E0_PREFIX}" -P "${CMAKE_CURRENT_LIST_DIR}/install-openssl.cmake"
  STEP_TARGETS download patch configure
  LOG_DOWNLOAD TRUE LOG_CONFIGURE TRUE LOG_BUILD TRUE LOG_INSTALL TRUE LOG_OUTPUT_ON_FAILURE TRUE)
e0_register(dep_OpenSSL "${_e0_openssl_url}" "${_e0_openssl_hash}" "" "")
