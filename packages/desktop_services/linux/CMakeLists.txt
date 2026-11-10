cmake_minimum_required(VERSION 3.14)
project(desktop_services LANGUAGES CXX)

set(PLUGIN_NAME "desktop_services_plugin")
find_package(PkgConfig REQUIRED)
pkg_check_modules(GIO REQUIRED IMPORTED_TARGET gio-2.0>=2.66)

add_library(${PLUGIN_NAME} SHARED
  desktop_services_plugin.cc
  notifications.cpp
  ../common/notification_gate.cpp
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
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter PkgConfig::GTK PkgConfig::GIO)
set(desktop_services_bundled_libraries "" PARENT_SCOPE)
