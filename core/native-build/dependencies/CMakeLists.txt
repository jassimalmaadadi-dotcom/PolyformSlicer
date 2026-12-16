cmake_minimum_required(VERSION 3.24)
project(E0CPUDependencies LANGUAGES C CXX)

# This is an experiment driver, not a modification of the preserved checkout.
include(ExternalProject)
find_package(Git REQUIRED)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
find_program(E0_MAKE_EXECUTABLE NAMES make REQUIRED)
set(E0_PINNED_COMMIT "47a13eeb1d9af65ef2371e361c856e21d4f6ca72")
get_filename_component(_e0_root "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
set(E0_UPSTREAM "${_e0_root}/upstream" CACHE PATH "Isolated pinned BambuStudio checkout")
set(E0_PREFIX "" CACHE PATH "Direct target install prefix; unique for host/device/simulator")
set(E0_HOST_TOOLS_PREFIX "" CACHE PATH "Optional host executables, never target libraries")
set(E0_DOWNLOAD_DIR "${_e0_root}/downloads" CACHE PATH "Reusable source archives only")
set(E0_INNER_JOBS 4 CACHE STRING "Per-dependency workers (1..4)")
if(NOT E0_INNER_JOBS MATCHES "^[1-4]$")
  message(FATAL_ERROR "E0_INNER_JOBS must be 1..4; build this superbuild with --parallel 1")
endif()
if(NOT IS_ABSOLUTE "${E0_PREFIX}")
  message(FATAL_ERROR "Set E0_PREFIX to an absolute, platform-specific install path")
endif()
execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${E0_UPSTREAM}" rev-parse HEAD
  OUTPUT_VARIABLE _revision OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE _rev_rc)
if(NOT _rev_rc EQUAL 0 OR NOT _revision STREQUAL E0_PINNED_COMMIT)
  message(FATAL_ERROR "E0_UPSTREAM must be the pinned E0 commit ${E0_PINNED_COMMIT}")
endif()
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()
if(CMAKE_CONFIGURATION_TYPES)
  message(FATAL_ERROR "Use Ninja or Unix Makefiles; E0 logs one explicit build configuration")
endif()
set(_deps "${E0_UPSTREAM}/deps")
set(BUILD_SHARED_LIBS OFF)
set(NPROC "${E0_INNER_JOBS}")
set(IS_CROSS_COMPILE FALSE) # Stock Apple recipes infer CPU, not platform; adapted below.
set(DEP_BUILD_OPENSSL ON)
set(DEP_BUILD_FREETYPE OFF) # FreeType is explicitly registered below.
set(DEP_PLATFORM ARM64)
set(DEP_DOWNLOAD_DIR "${E0_DOWNLOAD_DIR}")
set(DESTDIR "${CMAKE_BINARY_DIR}/unused-stock-destdir")
set(PATCH_CMD "${GIT_EXECUTABLE}" apply --verbose --ignore-space-change --whitespace=fix)
set(library_build_type Static)
set(_e0_common_args
  "-DCMAKE_INSTALL_PREFIX:PATH=${E0_PREFIX}"
  "-DCMAKE_INSTALL_LIBDIR:STRING=lib"
  "-DCMAKE_PREFIX_PATH:PATH=${E0_PREFIX}"
  "-DE0_PREFIX:PATH=${E0_PREFIX}"
  "-DE0_TARGET_PREFIX:PATH=${E0_PREFIX}"
  "-DE0_HOST_TOOLS_PREFIX:PATH=${E0_HOST_TOOLS_PREFIX}"
  "-DCMAKE_C_COMPILER:FILEPATH=${CMAKE_C_COMPILER}"
  "-DCMAKE_CXX_COMPILER:FILEPATH=${CMAKE_CXX_COMPILER}"
  "-DCMAKE_MAKE_PROGRAM:FILEPATH=${CMAKE_MAKE_PROGRAM}"
  "-DCMAKE_BUILD_TYPE:STRING=${CMAKE_BUILD_TYPE}"
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5
  -DCMAKE_DEBUG_POSTFIX:STRING=d
  -DBUILD_SHARED_LIBS:BOOL=OFF
  -DBUILD_TESTING:BOOL=OFF
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION:BOOL=OFF
  -DCMAKE_POSITION_INDEPENDENT_CODE:BOOL=ON
  -DCMAKE_FIND_USE_PACKAGE_REGISTRY:BOOL=OFF
  -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY:BOOL=OFF
  "-DCMAKE_IGNORE_PREFIX_PATH:STRING=/opt/homebrew|/usr/local"
  "-DCMAKE_MODULE_PATH:PATH=${E0_UPSTREAM}/cmake/modules")
foreach(_var CMAKE_TOOLCHAIN_FILE CMAKE_PROJECT_TOP_LEVEL_INCLUDES
    E0_RELEASE_SOURCE_ROOT E0_RELEASE_BUILD_ROOT CMAKE_SYSTEM_NAME CMAKE_SYSTEM_PROCESSOR
    CMAKE_OSX_SYSROOT CMAKE_OSX_ARCHITECTURES CMAKE_OSX_DEPLOYMENT_TARGET
    CMAKE_C_COMPILER_TARGET CMAKE_CXX_COMPILER_TARGET CMAKE_C_FLAGS CMAKE_CXX_FLAGS
    CMAKE_FIND_ROOT_PATH CMAKE_FIND_ROOT_PATH_MODE_PROGRAM
    CMAKE_FIND_ROOT_PATH_MODE_LIBRARY CMAKE_FIND_ROOT_PATH_MODE_INCLUDE
    CMAKE_FIND_ROOT_PATH_MODE_PACKAGE)
  # A native toolchain intentionally leaves the system name unset. Passing
  # its resolved Darwin name as a child cache input falsely marks that child
  # cross-compiling and disables native configuration tests.
  if(_var STREQUAL "CMAKE_SYSTEM_NAME" AND NOT CMAKE_CROSSCOMPILING)
    continue()
  endif()
  if(DEFINED ${_var} AND NOT "${${_var}}" STREQUAL "")
    string(REPLACE ";" "|" _value "${${_var}}")
    list(APPEND _e0_common_args "-D${_var}:STRING=${_value}")
  endif()
endforeach()

# The same arm64 CPU may be host macOS, device iOS, or simulator iOS.
set(_e0_platform "host-${CMAKE_SYSTEM_NAME}-${CMAKE_SYSTEM_PROCESSOR}")
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  if(CMAKE_OSX_SYSROOT MATCHES "[Ss]imulator")
    set(_e0_platform ios-simulator-arm64)
    set(_e0_sdk iphonesimulator)
    set(_e0_triple "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}-simulator")
  else()
    set(_e0_platform ios-device-arm64)
    set(_e0_sdk iphoneos)
    set(_e0_triple "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}")
  endif()
  if(NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64" OR NOT CMAKE_TOOLCHAIN_FILE)
    message(FATAL_ERROR "E0 iOS builds require the explicit arm64 platform toolchain")
  endif()
endif()
file(MAKE_DIRECTORY "${E0_PREFIX}")
set(_platform_marker "${E0_PREFIX}/.e0-platform")
if(EXISTS "${_platform_marker}")
  file(READ "${_platform_marker}" _old_platform)
  string(STRIP "${_old_platform}" _old_platform)
  if(NOT _old_platform STREQUAL _e0_platform)
    message(FATAL_ERROR "Prefix is ${_old_platform}, requested ${_e0_platform}; use a separate prefix")
  endif()
endif()
file(WRITE "${_platform_marker}" "${_e0_platform}\n")
file(WRITE "${CMAKE_BINARY_DIR}/deps-source-manifest.tsv" "target\turl\thash\tpatch\tdepends\n")
file(WRITE "${CMAKE_BINARY_DIR}/deps-patch-manifest.tsv" "path\tsha256\n")
file(GLOB_RECURSE _recipe_files "${_deps}/*.cmake" "${_deps}/*.in" "${_deps}/*.patch")
# OpenMeshCraft alone comes from 2.9.2.65. Include the copied wrapper
# sources as well as the recipe, templates and patch files it actually uses.
list(FILTER _recipe_files EXCLUDE REGEX "/deps/OpenMeshCraft/")
set(_omc_dir "${E0_OMC_SOURCE}/deps/OpenMeshCraft")
file(GLOB_RECURSE _omc_inputs "${_omc_dir}/*.cmake" "${_omc_dir}/*.in"
  "${_omc_dir}/*.patch" "${_omc_dir}/wrapper/*.cpp" "${_omc_dir}/wrapper/*.h")
get_filename_component(_omc_auditor "${_e0_root}/../../scripts/native_inputs.py" ABSOLUTE)
list(APPEND _recipe_files ${_omc_inputs} "${_omc_auditor}")
file(GLOB _e0_patches "${_e0_root}/patches/dependencies/*.patch")
file(GLOB _driver_files "${CMAKE_CURRENT_LIST_DIR}/*.cmake" "${CMAKE_CURRENT_LIST_DIR}/*.py"
  "${CMAKE_CURRENT_LIST_DIR}/*.conf" "${CMAKE_CURRENT_LIST_DIR}/CMakeLists.txt")
foreach(_file IN LISTS _recipe_files _driver_files _e0_patches)
  file(SHA256 "${_file}" _sha)
  file(APPEND "${CMAKE_BINARY_DIR}/deps-patch-manifest.tsv" "${_file}\t${_sha}\n")
endforeach()

function(e0_register target url hash patches dependencies)
  set_property(GLOBAL APPEND PROPERTY E0_DEP_TARGETS "${target}")
  string(REPLACE ";" "," patches "${patches}")
  string(REPLACE ";" "," dependencies "${dependencies}")
  file(APPEND "${CMAKE_BINARY_DIR}/deps-source-manifest.tsv"
    "${target}\t${url}\t${hash}\t${patches}\t${dependencies}\n")
endfunction()

# Adapt the pinned upstream recipes through one common target-only contract.
function(bambustudio_add_cmake_project name)
  cmake_parse_arguments(P "" "INSTALL_DIR;BUILD_COMMAND;INSTALL_COMMAND;SOURCE_DIR;URL_HASH;LIST_SEPARATOR"
    "CMAKE_ARGS;PATCH_COMMAND;URL;DEPENDS" ${ARGN})
  set(_extra ${P_UNPARSED_ARGUMENTS})
  set(_source "")
  if(P_SOURCE_DIR)
    # Bundled Expat is built out of tree without mutating its source checkout.
    set(_source SOURCE_DIR "${P_SOURCE_DIR}" DOWNLOAD_COMMAND "")
  else()
    set(_source URL ${P_URL} URL_HASH "${P_URL_HASH}" DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
  endif()
  if(name STREQUAL "OpenCV")
    list(APPEND P_PATCH_COMMAND
      COMMAND "${Python3_EXECUTABLE}" -I -B
      "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/apply-patches.py" --source <SOURCE_DIR>
      "${_e0_root}/patches/dependencies/opencv-use-pinned-image-codecs.patch")
  endif()
  if(name STREQUAL "OpenCV" AND CMAKE_BUILD_TYPE STREQUAL "Release")
    list(APPEND P_PATCH_COMMAND
      COMMAND "${Python3_EXECUTABLE}" -I -B
      "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/apply-patches.py" --source <SOURCE_DIR>
      "${_e0_root}/patches/dependencies/opencv-portable-release-paths.patch")
  endif()
  if(name STREQUAL "OCCT")
    list(APPEND P_PATCH_COMMAND
      COMMAND "${Python3_EXECUTABLE}" -I -B
      "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/apply-patches.py" --source <SOURCE_DIR>
      "${_e0_root}/patches/dependencies/occt-validate-step-geometry.patch")
  endif()
  if(name STREQUAL "Assimp")
    list(APPEND P_PATCH_COMMAND
      COMMAND "${Python3_EXECUTABLE}" -I -B
      "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/apply-patches.py" --source <SOURCE_DIR>
      "${_e0_root}/patches/dependencies/assimp-gltf-reject-recursive-references.patch"
      "${_e0_root}/patches/dependencies/assimp-fbx-own-parser-nodes.patch"
      "${_e0_root}/patches/dependencies/assimp-gltf-read-only-data-uris.patch"
      "${_e0_root}/patches/dependencies/assimp-gltf-bound-embedded-image.patch"
      "${_e0_root}/patches/dependencies/assimp-fbx-skip-unrequested-rotation-samples.patch"
      "${_e0_root}/patches/dependencies/assimp-gltf-initialize-primitive-faces.patch"
      "${_e0_root}/patches/dependencies/assimp-gltf2-bound-animation-samplers.patch"
      "${_e0_root}/patches/dependencies/assimp-bound-string-set.patch")
  endif()
  set(_patch "")
  if(P_PATCH_COMMAND)
    # Initialize only the extracted dependency tree so git apply cannot silently
    # skip paths by discovering the surrounding experiment repository.
    set(_patch PATCH_COMMAND "${GIT_EXECUTABLE}" init --quiet <SOURCE_DIR>
      COMMAND ${P_PATCH_COMMAND})
  endif()
  set(_specific "")
  set(_jobs "${E0_INNER_JOBS}")
  if(name MATCHES "^(Boost|OpenVDB|OpenMeshCraft|OCCT|OpenCV|Assimp)$" AND _jobs GREATER 2)
    set(_jobs 2)
  endif()
  # Coordinated resource changes may affect only not-yet-built C++ packages.
  # Leave completed packages' command lines/stamps unchanged.
  if(DEFINED E0_JOBS_${name})
    if(NOT "${E0_JOBS_${name}}" MATCHES "^[1-2]$" OR
       NOT name MATCHES "^(Boost|OpenVDB|OpenMeshCraft|OCCT|OpenCV|Assimp)$")
      message(FATAL_ERROR "E0_JOBS_${name} supports retained heavy C++ packages at 1 or 2 workers")
    endif()
    set(_jobs "${E0_JOBS_${name}}")
  endif()
  if(name STREQUAL "Boost")
    set(_specific -DBOOST_INCLUDE_LIBRARIES:STRING=system|iostreams|filesystem|thread|log|locale|regex|date_time
      -DBOOST_IOSTREAMS_ENABLE_ZLIB:BOOL=ON -DBOOST_IOSTREAMS_ENABLE_BZIP2:BOOL=OFF
      -DBOOST_IOSTREAMS_ENABLE_LZMA:BOOL=OFF -DBOOST_IOSTREAMS_ENABLE_ZSTD:BOOL=OFF)
    list(APPEND P_DEPENDS dep_ZLIB)
  elseif(name STREQUAL "OpenVDB")
    set(_specific -DOPENVDB_BUILD_VDB_PRINT:BOOL=OFF -DOPENVDB_BUILD_VDB_VIEW:BOOL=OFF
      -DOPENVDB_BUILD_UNITTESTS:BOOL=OFF -DOPENVDB_BUILD_PYTHON_MODULE:BOOL=OFF
      -DOPENVDB_BUILD_BINARIES:BOOL=OFF -DOPENVDB_BUILD_NANOVDB:BOOL=OFF)
  elseif(name STREQUAL "Assimp")
    list(APPEND P_DEPENDS dep_ZLIB)
    # Bambu imports OBJ separately. Do not register a second parser as a fallback.
    set(_specific -DASSIMP_BUILD_ZLIB:BOOL=OFF -DASSIMP_BUILD_OBJ_IMPORTER:BOOL=OFF)
  elseif(name STREQUAL "OpenMeshCraft")
    if(CMAKE_BUILD_TYPE STREQUAL "Release")
      # The upstream option defaults to ON and propagates -g to the Boolean wrapper.
      set(_specific -DOMC_CMAKE_ENABLE_DEBUG_INFO:BOOL=OFF)
    endif()
  elseif(name STREQUAL "OpenCV")
    list(APPEND P_DEPENDS dep_ZLIB dep_PNG)
    set(_specific -DBUILD_PERF_TESTS:BOOL=OFF -DWITH_AVFOUNDATION:BOOL=OFF
      -DWITH_CAP_IOS:BOOL=OFF -DBUILD_opencv_videoio:BOOL=OFF
      -DWITH_PNG:BOOL=ON -DBUILD_PNG:BOOL=OFF
      "-DPNG_LIBRARY_RELEASE:FILEPATH=${E0_PREFIX}/lib/libpng16.a"
      "-DPNG_PNG_INCLUDE_DIR:PATH=${E0_PREFIX}/include")
    if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
      list(APPEND P_DEPENDS dep_TIFF)
      list(APPEND _specific -DWITH_TIFF:BOOL=ON -DBUILD_TIFF:BOOL=OFF)
    else()
      list(APPEND _specific -DWITH_TIFF:BOOL=OFF -DBUILD_TIFF:BOOL=OFF)
    endif()
  elseif(name STREQUAL "OCCT")
    set(_specific -DUSE_OPENGL:BOOL=OFF -DUSE_GLES2:BOOL=OFF -DUSE_FREETYPE:BOOL=OFF
      -DBUILD_MODULE_DataExchange:BOOL=ON -DBUILD_MODULE_Visualization:BOOL=OFF
      -DBUILD_MODULE_Draw:BOOL=OFF -DBUILD_DOC_Overview:BOOL=OFF
      -DINSTALL_DIR_LIB:STRING=lib -DINSTALL_DIR_INCLUDE:STRING=include/occt
      -DINSTALL_DIR_CMAKE:STRING=lib/cmake/occt)
  elseif(name STREQUAL "TBB")
    set(_specific -DTBB_DISABLE_HWLOC_AUTOMATIC_SEARCH:BOOL=ON)
  endif()
  # The pinned Boost recipe uses | as its list separator; use it everywhere so
  # prefix/toolchain list values reach child CMake without accidental splitting.
  set(_external_prefix "${CMAKE_BINARY_DIR}/dep_${name}-prefix")
  if(name STREQUAL "OpenMeshCraft")
    # Never reuse patch, build or install stamps from the old Boolean recipe.
    set(_external_prefix "${CMAKE_BINARY_DIR}/dep_OpenMeshCraft-29265-prefix")
  endif()
  ExternalProject_Add(dep_${name}
    EXCLUDE_FROM_ALL TRUE PREFIX "${_external_prefix}"
    ${_source} ${_patch} ${_extra}
    DOWNLOAD_DIR "${E0_DOWNLOAD_DIR}/${name}" INSTALL_DIR "${E0_PREFIX}"
    DEPENDS ${P_DEPENDS} LIST_SEPARATOR |
    CMAKE_ARGS ${P_CMAKE_ARGS} ${_specific} ${_e0_common_args}
    BUILD_COMMAND "${CMAKE_COMMAND}" --build <BINARY_DIR> --config "${CMAKE_BUILD_TYPE}" --parallel "${_jobs}" --verbose
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR> --config "${CMAKE_BUILD_TYPE}"
    STEP_TARGETS download patch configure
    LOG_DOWNLOAD TRUE LOG_CONFIGURE TRUE LOG_BUILD TRUE LOG_INSTALL TRUE
    LOG_OUTPUT_ON_FAILURE TRUE)
  if(name STREQUAL "OpenMeshCraft")
    ExternalProject_Add_Step(dep_OpenMeshCraft verify_install DEPENDEES install
      DEPENDS "${_omc_auditor}" ${_omc_inputs}
      COMMAND "${Python3_EXECUTABLE}" -I -B "${_omc_auditor}" --record-omc
        --platform "${_e0_platform}" --prefix "${E0_PREFIX}"
        --omc-source "${E0_OMC_SOURCE}" --omc-build <BINARY_DIR>)
  endif()
  if(name STREQUAL "Boost")
    ExternalProject_Add_Step(dep_Boost install_complete_headers DEPENDEES install
      DEPENDS "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/install-boost-headers.cmake"
      COMMAND "${CMAKE_COMMAND}" -DBOOST_SOURCE=<SOURCE_DIR> "-DE0_PREFIX=${E0_PREFIX}"
        -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/install-boost-headers.cmake")
  endif()
  e0_register(dep_${name} "${P_URL}${P_SOURCE_DIR}" "${P_URL_HASH}" "${P_PATCH_COMMAND}" "${P_DEPENDS}")
endfunction()

include("${CMAKE_CURRENT_LIST_DIR}/autotools.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/adapted-recipes.cmake")
set(ZLIB_PKG dep_ZLIB)
set(BOOST_PKG dep_Boost)
set(BLOSC_PKG dep_Blosc)
set(GMP_PKG dep_GMP)
set(MPFR_PKG dep_MPFR)
set(OPENSSL_PKG dep_OpenSSL)
foreach(_name Cereal Boost TBB Blosc OpenVDB CGAL NLopt libnoise OpenMeshCraft OCCT OpenCV Assimp)
  if(_name STREQUAL "OpenMeshCraft")
    # The second, independently pinned source also supplies Bambu's coplanar
    # fixes, winding-label patches and their matching Boolean wrapper.
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${E0_OMC_SOURCE}" rev-parse HEAD
      RESULT_VARIABLE _omc_rc OUTPUT_VARIABLE _omc_revision OUTPUT_STRIP_TRAILING_WHITESPACE)
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${E0_OMC_SOURCE}" status --porcelain --untracked-files=all -- deps/OpenMeshCraft
      RESULT_VARIABLE _status_rc OUTPUT_VARIABLE _omc_changes OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT _omc_rc EQUAL 0 OR NOT _status_rc EQUAL 0 OR _omc_changes OR
       NOT _omc_revision STREQUAL "7aff212e8ab491fb29065973e65de5e5fe0918b8" OR
       NOT EXISTS "${_omc_dir}/0001-OpenMeshCraft-coplanar-crash-fix.patch" OR
       NOT EXISTS "${_omc_dir}/0002-OpenMeshCraft-coincident-winding-labels-export.patch")
      message(FATAL_ERROR "Fetch the pinned, clean 2.9.2.65 OpenMeshCraft recipe before building dependencies")
    endif()
    include("${_omc_dir}/OpenMeshCraft.cmake")
  else()
    include("${_deps}/${_name}/${_name}.cmake")
  endif()
endforeach()
get_property(_targets GLOBAL PROPERTY E0_DEP_TARGETS)
add_custom_target(e0_deps DEPENDS ${_targets})
set(_downloads "")
foreach(_target IN LISTS _targets)
  list(APPEND _downloads "${_target}-download")
endforeach()
add_custom_target(e0_downloads DEPENDS ${_downloads})
set(_e0_effective_jobs "${E0_INNER_JOBS}")
foreach(_name Boost OpenVDB OpenMeshCraft OCCT OpenCV Assimp)
  if(DEFINED E0_JOBS_${_name} AND E0_JOBS_${_name} GREATER _e0_effective_jobs)
    set(_e0_effective_jobs "${E0_JOBS_${_name}}")
  endif()
endforeach()
file(WRITE "${CMAKE_BINARY_DIR}/deps-build-contract.txt"
  "upstream=${E0_PINNED_COMMIT}\nplatform=${_e0_platform}\nprefix=${E0_PREFIX}\ntoolchain=${CMAKE_TOOLCHAIN_FILE}\ncompiler_c=${CMAKE_C_COMPILER}\ncompiler_cxx=${CMAKE_CXX_COMPILER}\nsdk=${CMAKE_OSX_SYSROOT}\narch=${CMAKE_OSX_ARCHITECTURES}\ndeployment=${CMAKE_OSX_DEPLOYMENT_TARGET}\nouter_jobs=1\ndefault_inner_jobs=${E0_INNER_JOBS}\ninner_jobs_max=${_e0_effective_jobs}\nheavy_cxx_jobs_max=2\n")
foreach(_name Boost OpenVDB OpenMeshCraft OCCT OpenCV Assimp)
  if(DEFINED E0_JOBS_${_name})
    file(APPEND "${CMAKE_BINARY_DIR}/deps-build-contract.txt"
      "package_workers_${_name}=${E0_JOBS_${_name}}\n")
  endif()
endforeach()
message(STATUS "E0 dependency platform ${_e0_platform}; prefix ${E0_PREFIX}")
message(STATUS "Build e0_deps with --parallel 1 (inner maximum ${_e0_effective_jobs})")
