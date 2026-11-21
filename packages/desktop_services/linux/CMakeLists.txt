cmake_minimum_required(VERSION 3.14)
project(desktop_services LANGUAGES CXX)

set(PLUGIN_NAME "desktop_services_plugin")
find_package(PkgConfig REQUIRED)
pkg_check_modules(GIO REQUIRED IMPORTED_TARGET gio-2.0>=2.66)
pkg_check_modules(GIO_UNIX REQUIRED IMPORTED_TARGET gio-unix-2.0>=2.66)
pkg_check_modules(LIBSECRET REQUIRED IMPORTED_TARGET libsecret-1>=0.18.6)

# The protected record format and legacy JSON import are shared with Windows.
add_library(${PLUGIN_NAME} SHARED
  desktop_services_plugin.cc
  desktop_shell.cpp
  linux_browser.cpp
  linux_files.cpp
  notifications.cpp
  secret_store.cpp
  ../common/notification_gate.cpp
  ../windows/protected_store.cpp
  ../windows/desktop_codec.cpp
  ../windows/startup_router.cpp
)
apply_standard_settings(${PLUGIN_NAME})
target_compile_features(${PLUGIN_NAME} PRIVATE cxx_std_20)
target_compile_options(${PLUGIN_NAME} PRIVATE -Wall -Wextra -Werror)
set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN YES
)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)
target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_include_directories(${PLUGIN_NAME} PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/../windows")
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter PkgConfig::GTK PkgConfig::GIO
  PkgConfig::GIO_UNIX PkgConfig::LIBSECRET)
set(desktop_services_bundled_libraries "" PARENT_SCOPE)
