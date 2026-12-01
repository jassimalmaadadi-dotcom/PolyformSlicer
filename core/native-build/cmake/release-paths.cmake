# Real include, SDK, and dependency prefixes stay unchanged. Only compiler
# diagnostic and debug provenance below production source/build roots is mapped.
function(e0_release_path_options result)
  set(flags
    "-ffile-prefix-map=${E0_RELEASE_SOURCE_ROOT}=/polyform/source"
    "-ffile-prefix-map=${E0_RELEASE_BUILD_ROOT}=/polyform/build"
    "-fdebug-compilation-dir=/polyform/build")
  set(${result} "${flags}" PARENT_SCOPE)
endfunction()

if(E0_RELEASE_SOURCE_ROOT AND E0_RELEASE_BUILD_ROOT)
  e0_release_path_options(privacy_flags)
  # Source-relative __FILE__ fixture lookups belong to the native tests. Keep
  # their executable source path real even when linking a mapped static core.
  set(production "$<OR:$<STREQUAL:$<TARGET_PROPERTY:TYPE>,STATIC_LIBRARY>,$<STREQUAL:$<TARGET_PROPERTY:TYPE>,OBJECT_LIBRARY>,$<STREQUAL:$<TARGET_PROPERTY:NAME>,StudioHost>>")
  foreach(flag IN LISTS privacy_flags)
    add_compile_options("$<$<AND:$<CONFIG:Release>,$<COMPILE_LANGUAGE:C,CXX,OBJC,OBJCXX>,${production}>:${flag}>")
  endforeach()
endif()
