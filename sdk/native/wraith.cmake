# Copied by `wraith sdk`, each time it runs, beside project.cmake, which it writes. A plugin's CMakeLists.txt includes
# it and calls wraith_add_plugin.

include(${CMAKE_CURRENT_LIST_DIR}/project.cmake)

# Where `wraith build` takes the library from. One built by hand goes in the build folder.
if(NOT WRAITH_OUT)
  set(WRAITH_OUT ${CMAKE_BINARY_DIR})
endif()

# Keeps the C++ library's `new` and `delete`, not the plugin's heap's.
option(WRAITH_KEEP_NEW "Keep the C++ library's new and delete" OFF)

# A library named as plugin.skry's `native` has it for the architecture being built, with its symbols.
function(wraith_add_plugin target)
  set(sdk ${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../src)
  add_library(${target} SHARED ${ARGN} ${sdk}/wraith_sdk.c)
  get_property(languages GLOBAL PROPERTY ENABLED_LANGUAGES)
  # Valid C++ too, for a project without C
  if(NOT "C" IN_LIST languages)
    set_source_files_properties(${sdk}/wraith_sdk.c TARGET_DIRECTORY ${target} PROPERTIES LANGUAGE CXX)
  endif()
  if("CXX" IN_LIST languages AND NOT WRAITH_KEEP_NEW)
    target_sources(${target} PRIVATE ${sdk}/wraith_sdk_new.cpp)
  endif()
  target_include_directories(${target} PRIVATE ${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../include)
  if(CMAKE_SIZEOF_VOID_P EQUAL 8)
    set(name ${WRAITH_NATIVE_X64})
  else()
    set(name ${WRAITH_NATIVE_X86})
  endif()
  if(NOT name)
    message(FATAL_ERROR "plugin.skry's native names no library for this architecture")
  endif()
  # $<0:> keeps a configuration's folder off the end
  set_target_properties(${target} PROPERTIES
    OUTPUT_NAME ${name}
    PREFIX ""
    C_STANDARD 11
    CXX_STANDARD 23
    CXX_STANDARD_REQUIRED ON
    RUNTIME_OUTPUT_DIRECTORY ${WRAITH_OUT}/bin$<0:>
    PDB_OUTPUT_DIRECTORY ${WRAITH_OUT}/bin$<0:>)
  if(MSVC)
    target_compile_options(${target} PRIVATE /Zi /utf-8)
    target_link_options(${target} PRIVATE /DEBUG /OPT:REF /OPT:ICF)
  endif()
endfunction()
