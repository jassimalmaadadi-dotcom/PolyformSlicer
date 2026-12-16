if(NOT TARGET E0CoreHarness OR NOT TARGET libslic3r)
  message(FATAL_ERROR "Studio requires the complete qualified computational graph")
endif()
get_filename_component(STUDIO_ROOT "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
add_library(StudioCore STATIC
  "${STUDIO_ROOT}/core/ProfileCatalog.cpp"
  "${STUDIO_ROOT}/core/DocumentSession.cpp"
  "${STUDIO_ROOT}/core/PrintPackage.cpp"
  "${STUDIO_ROOT}/core/PackageVerifier.cpp"
  "${STUDIO_ROOT}/core/ThumbnailRenderer.cpp"
  "${STUDIO_ROOT}/core/ThumbnailRendererFull.cpp"
  "${STUDIO_ROOT}/core/ThumbnailRendererSparse.cpp"
  "${STUDIO_ROOT}/core/Engine.cpp")
target_include_directories(StudioCore PUBLIC "${STUDIO_ROOT}/core")
target_link_libraries(StudioCore PUBLIC E0CoreHarness)
target_compile_definitions(StudioCore PRIVATE STUDIO_SOURCE_COMMIT="${E0_SOURCE_COMMIT}")
add_executable(StudioLinkProbe "${STUDIO_ROOT}/core/LinkProbe.cpp")
target_link_libraries(StudioLinkProbe PRIVATE StudioCore)
target_link_options(StudioLinkProbe PRIVATE
  "LINKER:-force_load,$<TARGET_FILE:StudioCore>"
  "LINKER:-force_load,$<TARGET_FILE:libslic3r>"
  "LINKER:-force_load,$<TARGET_FILE:libslic3r_cgal>")
if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
  add_executable(StudioHost "${STUDIO_ROOT}/core/Host.cpp")
  target_link_libraries(StudioHost PRIVATE StudioCore)
  if(EXISTS "${STUDIO_ROOT}/tests/profile_catalog_tests.cpp")
    add_executable(StudioProfileTests "${STUDIO_ROOT}/tests/profile_catalog_tests.cpp")
    target_link_libraries(StudioProfileTests PRIVATE StudioCore)
  endif()
  if(EXISTS "${STUDIO_ROOT}/tests/engine_maintenance_tests.cpp")
    add_executable(StudioEngineMaintenanceTests "${STUDIO_ROOT}/tests/engine_maintenance_tests.cpp")
    target_link_libraries(StudioEngineMaintenanceTests PRIVATE StudioCore)
  endif()
  if(EXISTS "${STUDIO_ROOT}/tests/document_tests.cpp")
    add_executable(StudioDocumentTests "${STUDIO_ROOT}/tests/document_tests.cpp")
    target_link_libraries(StudioDocumentTests PRIVATE StudioCore)
  endif()
  add_executable(StudioSettingsSchemaTests "${STUDIO_ROOT}/tests/settings_schema_tests.cpp")
  target_link_libraries(StudioSettingsSchemaTests PRIVATE StudioCore)
  add_executable(StudioPackageTests "${STUDIO_ROOT}/tests/package_integration_tests.cpp")
  target_link_libraries(StudioPackageTests PRIVATE StudioCore)
  add_executable(StudioThumbnailTests "${STUDIO_ROOT}/tests/thumbnail_tests.cpp")
  target_link_libraries(StudioThumbnailTests PRIVATE StudioCore)
  add_executable(StudioThumbnailDispatchTests "${STUDIO_ROOT}/tests/thumbnail_dispatch_tests.cpp")
  target_link_libraries(StudioThumbnailDispatchTests PRIVATE StudioCore)
  add_executable(StudioThumbnailSparseSafetyTests "${STUDIO_ROOT}/tests/thumbnail_sparse_safety_tests.cpp")
  target_link_libraries(StudioThumbnailSparseSafetyTests PRIVATE StudioCore)
  add_executable(StudioThumbnailSparseRasterTests "${STUDIO_ROOT}/tests/thumbnail_sparse_raster_tests.cpp")
  target_link_libraries(StudioThumbnailSparseRasterTests PRIVATE StudioCore)
  # Focused retained-file and dependency-bound package regressions. Both
  # programs receive resources/output paths; large owner fixtures stay external.
  if(EXISTS "${STUDIO_ROOT}/tests/import_export_preservation_tests.cpp")
    add_executable(StudioImportExportPreservationTests "${STUDIO_ROOT}/tests/import_export_preservation_tests.cpp")
    target_link_libraries(StudioImportExportPreservationTests PRIVATE StudioCore)
  endif()
  if(EXISTS "${STUDIO_ROOT}/tests/retained_package_tests.cpp")
    add_executable(StudioRetainedPackageTests "${STUDIO_ROOT}/tests/retained_package_tests.cpp")
    target_link_libraries(StudioRetainedPackageTests PRIVATE StudioCore)
  endif()
  add_executable(StudioPaintPreflightTests "${STUDIO_ROOT}/tests/paint_preflight_tests.cpp")
  target_link_libraries(StudioPaintPreflightTests PRIVATE StudioCore)
endif()
