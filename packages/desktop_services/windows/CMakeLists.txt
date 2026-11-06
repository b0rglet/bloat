cmake_minimum_required(VERSION 3.14)
project(desktop_services_windows_startup LANGUAGES CXX)
# Native support library only. This does not register a Flutter plugin or
# advertise capabilities. Keep exceptions enabled for the safe failure paths.
add_library(desktop_services_windows_startup STATIC
  notification_gate.cpp protected_store.cpp windows_store.cpp
  startup_router.cpp windows_activation.cpp)
target_compile_features(desktop_services_windows_startup PUBLIC cxx_std_17)
target_compile_options(desktop_services_windows_startup PRIVATE /W4 /WX /EHsc)
target_compile_definitions(desktop_services_windows_startup PUBLIC NOMINMAX)
target_include_directories(desktop_services_windows_startup PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(desktop_services_windows_startup PUBLIC crypt32 advapi32)
