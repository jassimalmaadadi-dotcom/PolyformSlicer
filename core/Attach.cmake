# Pass as CMAKE_PROJECT_E0SlicerCore_INCLUDE or
# CMAKE_PROJECT_E0PristineDesktopOracle_INCLUDE. Targets are added after the
# parent has created its original computational graph; no source copy/fallback.
cmake_language(EVAL CODE "cmake_language(DEFER CALL include [[${CMAKE_CURRENT_LIST_DIR}/Targets.cmake]])")
