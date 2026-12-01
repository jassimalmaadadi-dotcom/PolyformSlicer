# Explicit deviations from the pinned recipes are platform/build plumbing.
bambustudio_add_cmake_project(ZLIB
  URL https://github.com/madler/zlib/archive/refs/tags/v1.2.13.zip
  URL_HASH SHA256=c2856951bbf30e30861ace3765595d86ba13f2cf01279d901f6c62258c57f4ff
  PATCH_COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/apply-patches.py" --source <SOURCE_DIR>
    "${_deps}/ZLIB/0001-Respect-BUILD_SHARED_LIBS.patch"
    "${_e0_root}/patches/dependencies/zlib-modern-apple.patch"
    "${_e0_root}/patches/dependencies/zlib-no-examples.patch"
  CMAKE_ARGS -DSKIP_INSTALL_FILES=ON)
bambustudio_add_cmake_project(PNG
  URL https://github.com/pnggroup/libpng/archive/refs/tags/v1.6.59.tar.gz
  URL_HASH SHA256=2540302a1844ad2b2b501977abecfa850f265f97b78f065a712ab4074a89f5b5
  DEPENDS dep_ZLIB
  PATCH_COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_LIST_DIR}/apply-patches.py" --source <SOURCE_DIR>
    "${_e0_root}/patches/dependencies/png-keep-adler32.patch"
  CMAKE_ARGS -DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_FRAMEWORK=OFF -DPNG_PREFIX=prusaslicer_
    -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_ARM_NEON=off)
# Match the host's existing TIFF codec set without pulling in Apple SDK or
# workstation libraries. Device and simulator do not compile a TIFF decoder.
if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
  bambustudio_add_cmake_project(TIFF
    URL https://download.osgeo.org/libtiff/tiff-4.7.2.tar.gz
    URL_HASH SHA256=672bd7d10aee4606171afb864f3570b83340f6a33e2c186dc0512f7145ffdf6a
    DEPENDS dep_ZLIB
    CMAKE_ARGS -Dtiff-framework=OFF -Dtiff-cxx=OFF -Dtiff-tools=OFF -Dtiff-tests=OFF
      -Dtiff-contrib=OFF -Dtiff-docs=OFF -Dzlib=ON -Dlibdeflate=OFF
      -Djpeg=OFF -Dold-jpeg=OFF -Djbig=OFF -Dlerc=OFF -Dlzma=OFF -Dzstd=OFF
      -Dwebp=OFF -Dpixarlog=OFF
      "-DZLIB_LIBRARY_RELEASE:FILEPATH=${E0_PREFIX}/lib/libz.a"
      "-DZLIB_INCLUDE_DIR:PATH=${E0_PREFIX}/include")
endif()
bambustudio_add_cmake_project(EXPAT SOURCE_DIR "${_deps}/EXPAT/expat")
bambustudio_add_cmake_project(FREETYPE
  URL https://github.com/freetype/freetype/archive/refs/tags/VER-2-15-0.tar.gz
  URL_HASH SHA256=87c7f1f8699b91e89f773f7dcfa505b044e1dae67f62a55d4e29c3afdcac4fb8
  DEPENDS dep_ZLIB
  CMAKE_ARGS -DFT_DISABLE_ZLIB=OFF -DFT_REQUIRE_ZLIB=ON
    -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
    -DFT_DISABLE_HVF=ON)
# FreeType uses the exact target zlib instead of bundled-zlib global stripping.
bambustudio_add_cmake_project(OpenEXR
  URL https://github.com/AcademySoftwareFoundation/openexr/archive/refs/tags/v2.5.5.zip
  URL_HASH SHA256=0307a3d7e1fa1e77e9d84d7e9a8694583fbbbfd50bdc6884e2c96b8ef6b902de
  DEPENDS dep_ZLIB
  CMAKE_ARGS -DBUILD_TESTING=OFF -DPYILMBASE_ENABLE=OFF
    -DOPENEXR_VIEWERS_ENABLE=OFF -DOPENEXR_BUILD_UTILS=OFF -DINSTALL_OPENEXR_EXAMPLES=OFF)
