cmake_minimum_required(VERSION 3.25)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()
set(CMAKE_OSX_DEPLOYMENT_TARGET 14.0 CACHE STRING "Minimum macOS version")

project(Rova VERSION 0.2.0 LANGUAGES C CXX OBJCXX)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

set(CMAKE_C_STANDARD 23)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_EXTENSIONS OFF)

set(CMAKE_C_FLAGS_RELEASE "-O3 -DNDEBUG")
set(CMAKE_CXX_FLAGS_RELEASE "-O3 -DNDEBUG")
set(CMAKE_OBJCXX_FLAGS_RELEASE "-O3 -DNDEBUG")

option(ROVA_WERROR "Treat compiler warnings as errors" OFF)
option(ROVA_WITH_LIBPQ "PostgreSQL streaming through libpq, loaded at runtime" ON)
option(ROVA_WITH_MYSQL "MySQL streaming through libmysqlclient, loaded at runtime" ON)
option(ROVA_EMBED_CLIENT_LIBS "Copy libpq and libmysqlclient with their dependencies into Rova.app" OFF)
option(ROVA_AUDIT "Run scripts/audit_zerocopy.sh before compiling the engine" ON)
option(ROVA_BUILD_TESTS "Build the engine test executables" ON)

set(ROVA_WARNINGS -Wall -Wextra)
if(ROVA_WERROR)
  list(APPEND ROVA_WARNINGS -Werror)
endif()
set(ROVA_HOT_PATH_FLAGS $<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fno-exceptions -fno-rtti>)

find_package(SQLite3 REQUIRED)
if(TARGET SQLite3::SQLite3)
  set(ROVA_SQLITE_TARGET SQLite3::SQLite3)
else()
  set(ROVA_SQLITE_TARGET SQLite::SQLite3)
endif()

# libpq is only dlopen'ed on first use, so the bundle stays standalone and idle memory stays free of OpenSSL/Kerberos.
set(ROVA_HAVE_LIBPQ 0)
if(ROVA_WITH_LIBPQ)
  set(ROVA_PQ_PREFIX "" CACHE PATH "Prefix with include/libpq-fe.h and lib/libpq.dylib, empty for Homebrew's libpq")
  if(ROVA_PQ_PREFIX)
    if(NOT EXISTS ${ROVA_PQ_PREFIX}/include/libpq-fe.h OR NOT EXISTS ${ROVA_PQ_PREFIX}/lib/libpq.dylib)
      message(FATAL_ERROR "ROVA_PQ_PREFIX ${ROVA_PQ_PREFIX} has no include/libpq-fe.h and lib/libpq.dylib")
    endif()
    set(ROVA_PQ_INCLUDE_DIR ${ROVA_PQ_PREFIX}/include)
    set(ROVA_PQ_LIBRARY ${ROVA_PQ_PREFIX}/lib/libpq.dylib)
  else()
    find_path(ROVA_PQ_INCLUDE_DIR libpq-fe.h
      HINTS /opt/homebrew/opt/libpq/include /usr/local/opt/libpq/include
      NO_DEFAULT_PATH)
    find_library(ROVA_PQ_LIBRARY NAMES pq
      HINTS /opt/homebrew/opt/libpq/lib /usr/local/opt/libpq/lib
      NO_DEFAULT_PATH)
  endif()
  if(ROVA_PQ_INCLUDE_DIR AND ROVA_PQ_LIBRARY)
    set(ROVA_HAVE_LIBPQ 1)
    message(STATUS "libpq: ${ROVA_PQ_LIBRARY} (dlopen on first PostgreSQL query)")
  else()
    message(STATUS "libpq: not found, PostgreSQL streaming disabled")
  endif()
endif()

# Loaded the same way. Header and library come from one prefix, because the worker reads net.fd from the MYSQL struct.
set(ROVA_HAVE_MYSQL 0)
if(ROVA_WITH_MYSQL)
  set(ROVA_MYSQL_PREFIX "" CACHE PATH "Prefix with include/mysql/mysql.h and lib/libmysqlclient.dylib, empty for Homebrew")
  set(ROVA_MYSQL_CANDIDATES ${ROVA_MYSQL_PREFIX})
  if(NOT ROVA_MYSQL_PREFIX)
    foreach(formula mysql-client mysql mysql-client@8.4 mysql@8.4 mysql-client@8.0 mysql@8.0)
      list(APPEND ROVA_MYSQL_CANDIDATES /opt/homebrew/opt/${formula} /usr/local/opt/${formula})
    endforeach()
  endif()
  foreach(prefix ${ROVA_MYSQL_CANDIDATES})
    if(EXISTS ${prefix}/include/mysql/mysql.h AND EXISTS ${prefix}/lib/libmysqlclient.dylib)
      set(ROVA_MYSQL_INCLUDE_DIR ${prefix}/include/mysql)
      set(ROVA_MYSQL_LIBRARY ${prefix}/lib/libmysqlclient.dylib)
      set(ROVA_HAVE_MYSQL 1)
      break()
    endif()
  endforeach()
  if(ROVA_MYSQL_PREFIX AND NOT ROVA_HAVE_MYSQL)
    message(FATAL_ERROR "ROVA_MYSQL_PREFIX ${ROVA_MYSQL_PREFIX} has no include/mysql/mysql.h and lib/libmysqlclient.dylib")
  endif()
  if(ROVA_HAVE_MYSQL)
    message(STATUS "libmysqlclient: ${ROVA_MYSQL_LIBRARY} (dlopen on first MySQL query)")
  else()
    message(STATUS "libmysqlclient: not found, MySQL streaming disabled")
  endif()
endif()

set(ROVA_SHADER_SOURCE ${CMAKE_CURRENT_SOURCE_DIR}/shaders/grid.metal)
set(ROVA_METALLIB "")
# Otherwise the metal compiler targets the SDK's macOS version instead of the deployment target.
set(ROVA_METAL_TARGET -mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET})
execute_process(
  COMMAND xcrun -sdk macosx metal ${ROVA_METAL_TARGET} -c ${ROVA_SHADER_SOURCE} -o ${CMAKE_BINARY_DIR}/metal_probe.air
  RESULT_VARIABLE ROVA_METAL_PROBE_RESULT
  OUTPUT_QUIET ERROR_QUIET)
if(ROVA_METAL_PROBE_RESULT EQUAL 0)
  set(ROVA_METALLIB ${CMAKE_BINARY_DIR}/default.metallib)
  add_custom_command(
    OUTPUT ${ROVA_METALLIB}
    COMMAND xcrun -sdk macosx metal ${ROVA_METAL_TARGET} -c ${ROVA_SHADER_SOURCE} -o ${CMAKE_BINARY_DIR}/grid.air
    COMMAND xcrun -sdk macosx metallib ${CMAKE_BINARY_DIR}/grid.air -o ${ROVA_METALLIB}
    DEPENDS ${ROVA_SHADER_SOURCE}
    COMMENT "Compiling shaders/grid.metal into default.metallib"
    VERBATIM)
  set_source_files_properties(${ROVA_METALLIB} PROPERTIES
    GENERATED TRUE
    MACOSX_PACKAGE_LOCATION Resources)
  message(STATUS "Shaders: precompiled into default.metallib")
else()
  message(STATUS "Shaders: Metal toolchain CLI unavailable, grid.metal is bundled and compiled at runtime")
endif()
set_source_files_properties(${ROVA_SHADER_SOURCE} PROPERTIES
  MACOSX_PACKAGE_LOCATION Resources
  HEADER_FILE_ONLY TRUE)

# Generated by scripts/make_icon.sh and committed, so the build needs no image tools.
set(ROVA_ICON ${CMAKE_CURRENT_SOURCE_DIR}/resources/Rova.icns)
set_source_files_properties(${ROVA_ICON} PROPERTIES MACOSX_PACKAGE_LOCATION Resources)

if(ROVA_AUDIT)
  add_custom_target(rova_audit
    COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/scripts/audit_zerocopy.sh ${CMAKE_CURRENT_SOURCE_DIR}
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    COMMENT "Zero-copy audit of src/core, src/db, src/render"
    VERBATIM)
endif()

file(GLOB ROVA_CORE_SOURCES CONFIGURE_DEPENDS
  src/core/*.c src/core/*.cpp
  src/db/*.c src/db/*.cpp)
add_library(rova_core STATIC ${ROVA_CORE_SOURCES})
target_include_directories(rova_core PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_compile_options(rova_core PRIVATE ${ROVA_WARNINGS} ${ROVA_HOT_PATH_FLAGS})
target_compile_definitions(rova_core PUBLIC ROVA_HAVE_LIBPQ=${ROVA_HAVE_LIBPQ} ROVA_HAVE_MYSQL=${ROVA_HAVE_MYSQL})
target_link_libraries(rova_core PUBLIC ${ROVA_SQLITE_TARGET})
if(ROVA_HAVE_LIBPQ)
  target_include_directories(rova_core PRIVATE ${ROVA_PQ_INCLUDE_DIR})
  target_compile_definitions(rova_core PRIVATE ROVA_LIBPQ_DYLIB="${ROVA_PQ_LIBRARY}")
endif()
if(ROVA_HAVE_MYSQL)
  target_include_directories(rova_core SYSTEM PRIVATE ${ROVA_MYSQL_INCLUDE_DIR})
  target_compile_definitions(rova_core PRIVATE ROVA_MYSQL_DYLIB="${ROVA_MYSQL_LIBRARY}")
endif()
if(ROVA_AUDIT)
  add_dependencies(rova_core rova_audit)
endif()

file(GLOB ROVA_RENDER_SOURCES CONFIGURE_DEPENDS
  src/render/*.cpp src/render/*.mm)
add_library(rova_render STATIC ${ROVA_RENDER_SOURCES})
target_compile_options(rova_render PRIVATE
  ${ROVA_WARNINGS} ${ROVA_HOT_PATH_FLAGS}
  $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
target_link_libraries(rova_render PUBLIC
  rova_core
  "-framework Foundation"
  "-framework Metal"
  "-framework QuartzCore"
  "-framework CoreText"
  "-framework CoreGraphics")

file(GLOB ROVA_PLATFORM_SOURCES CONFIGURE_DEPENDS
  src/platform/macos/*.mm src/platform/macos/*.cpp)
add_executable(Rova MACOSX_BUNDLE
  ${ROVA_PLATFORM_SOURCES}
  ${ROVA_SHADER_SOURCE}
  ${ROVA_METALLIB}
  ${ROVA_ICON})
set_target_properties(Rova PROPERTIES
  OUTPUT_NAME Rova
  MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/resources/Info.plist.in
  MACOSX_BUNDLE_ICON_FILE Rova.icns
  MACOSX_BUNDLE_BUNDLE_NAME Rova
  MACOSX_BUNDLE_GUI_IDENTIFIER dev.rova.Rova
  MACOSX_BUNDLE_SHORT_VERSION_STRING ${PROJECT_VERSION}
  MACOSX_BUNDLE_BUNDLE_VERSION ${PROJECT_VERSION}
  MACOSX_BUNDLE_COPYRIGHT "Rova")
# Bundle inputs relink the app, otherwise the POST_BUILD signature would not cover an edited resource.
set_property(TARGET Rova APPEND PROPERTY LINK_DEPENDS
  ${CMAKE_CURRENT_SOURCE_DIR}/resources/Info.plist.in ${ROVA_ICON} ${ROVA_SHADER_SOURCE} ${ROVA_METALLIB})
target_compile_options(Rova PRIVATE ${ROVA_WARNINGS} -fobjc-arc)
target_link_libraries(Rova PRIVATE
  rova_render
  rova_core
  "-framework Cocoa"
  "-framework Metal"
  "-framework QuartzCore"
  "-framework CoreText"
  "-framework CoreGraphics"
  "-framework Security"
  "-framework ImageIO"
  "-framework UniformTypeIdentifiers")
if(ROVA_EMBED_CLIENT_LIBS)
  # The loader asks for the copy by its install name, the file name embed_client_libs.sh gives it.
  function(rova_dylib_name library out_var)
    execute_process(COMMAND otool -D ${library} OUTPUT_VARIABLE id OUTPUT_STRIP_TRAILING_WHITESPACE)
    string(REGEX REPLACE "^.*\n" "" id "${id}")
    get_filename_component(name "${id}" NAME)
    set(${out_var} ${name} PARENT_SCOPE)
  endfunction()
  set(ROVA_EMBED_LIBRARIES "")
  if(ROVA_HAVE_LIBPQ)
    rova_dylib_name(${ROVA_PQ_LIBRARY} ROVA_PQ_EMBEDDED)
    target_compile_definitions(rova_core PRIVATE ROVA_LIBPQ_EMBEDDED="${ROVA_PQ_EMBEDDED}")
    list(APPEND ROVA_EMBED_LIBRARIES ${ROVA_PQ_LIBRARY})
  endif()
  if(ROVA_HAVE_MYSQL)
    rova_dylib_name(${ROVA_MYSQL_LIBRARY} ROVA_MYSQL_EMBEDDED)
    target_compile_definitions(rova_core PRIVATE ROVA_MYSQL_EMBEDDED="${ROVA_MYSQL_EMBEDDED}")
    list(APPEND ROVA_EMBED_LIBRARIES ${ROVA_MYSQL_LIBRARY})
  endif()
  if(NOT ROVA_EMBED_LIBRARIES)
    message(FATAL_ERROR "ROVA_EMBED_CLIENT_LIBS needs libpq or libmysqlclient")
  endif()
  message(STATUS "Client libraries: embedded into Rova.app/Contents/Frameworks")
  set_property(TARGET Rova APPEND PROPERTY LINK_DEPENDS ${ROVA_EMBED_LIBRARIES})
  add_custom_command(TARGET Rova POST_BUILD
    COMMAND ${CMAKE_CURRENT_SOURCE_DIR}/scripts/embed_client_libs.sh $<TARGET_BUNDLE_DIR:Rova> ${ROVA_EMBED_LIBRARIES}
    COMMENT "Embedding the client libraries into Rova.app"
    VERBATIM)
endif()
add_custom_command(TARGET Rova POST_BUILD
  COMMAND codesign --force --sign - --timestamp=none $<TARGET_BUNDLE_DIR:Rova>
  COMMENT "Ad-hoc signing Rova.app"
  VERBATIM)

if(ROVA_BUILD_TESTS)
  enable_testing()
  file(GLOB ROVA_TEST_SOURCES CONFIGURE_DEPENDS tests/*.cpp tests/*.mm)
  foreach(test_source ${ROVA_TEST_SOURCES})
    get_filename_component(test_name ${test_source} NAME_WE)
    add_executable(${test_name} ${test_source})
    target_compile_options(${test_name} PRIVATE ${ROVA_WARNINGS} ${ROVA_HOT_PATH_FLAGS}
      $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
    target_link_libraries(${test_name} PRIVATE rova_render rova_core)
    add_test(NAME ${test_name} COMMAND ${test_name})
  endforeach()

  # scripts/ui_harness.sh injects this into Rova.app. It takes the app's symbols at load time instead of linking its
  # own engine copy, and it needs a GUI session, so CTest does not run it.
  add_library(rova_ui_harness SHARED tests/ui/harness.mm)
  target_include_directories(rova_ui_harness PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src
    ${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos)
  target_compile_definitions(rova_ui_harness PRIVATE $<TARGET_PROPERTY:rova_core,INTERFACE_COMPILE_DEFINITIONS>)
  target_compile_options(rova_ui_harness PRIVATE ${ROVA_WARNINGS} -fobjc-arc)
  target_link_options(rova_ui_harness PRIVATE "LINKER:-undefined,dynamic_lookup")
  target_link_libraries(rova_ui_harness PRIVATE "-framework Cocoa" "-framework Security")
endif()
