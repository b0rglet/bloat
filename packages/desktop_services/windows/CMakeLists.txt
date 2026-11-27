cmake_minimum_required(VERSION 3.14)
project(desktop_services_windows_startup LANGUAGES CXX)
# The app explicitly registers the adapter with its pre-engine primary owner.
add_library(desktop_services_windows_startup STATIC
  ../common/notification_gate.cpp protected_store.cpp windows_store.cpp
  startup_router.cpp windows_activation.cpp desktop_codec.cpp windows_shell.cpp
  windows_files.cpp windows_data_transfer.cpp notification_state.cpp)
target_compile_features(desktop_services_windows_startup PUBLIC cxx_std_20)
target_compile_options(desktop_services_windows_startup PRIVATE /W4 /WX /EHsc)
target_compile_definitions(desktop_services_windows_startup PUBLIC NOMINMAX)
target_include_directories(desktop_services_windows_startup PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(desktop_services_windows_startup PUBLIC crypt32 advapi32
  shell32 ole32 oleaut32 uuid user32 gdi32 propsys runtimeobject windowscodecs)
add_library(desktop_services_windows_adapter STATIC desktop_services_windows.cpp)
target_compile_features(desktop_services_windows_adapter PUBLIC cxx_std_20)
target_compile_options(desktop_services_windows_adapter PRIVATE /W4 /WX /EHsc /wd4100)
target_link_libraries(desktop_services_windows_adapter PUBLIC
  desktop_services_windows_startup flutter flutter_wrapper_app dwmapi)
