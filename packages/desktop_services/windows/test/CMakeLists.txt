cmake_minimum_required(VERSION 3.14)
project(desktop_services_windows_state_tests LANGUAGES CXX)
enable_testing()
function(state_test NAME)
  add_executable(${NAME} ${ARGN})
  target_compile_features(${NAME} PRIVATE cxx_std_20)
  target_include_directories(${NAME} PRIVATE ..)
  if(MSVC)
    target_compile_options(${NAME} PRIVATE /W4 /WX /EHsc)
    target_compile_definitions(${NAME} PRIVATE UNICODE _UNICODE)
  else()
    target_compile_options(${NAME} PRIVATE -Wall -Wextra -Werror -pedantic)
  endif()
  add_test(NAME ${NAME} COMMAND ${NAME})
endfunction()
state_test(notification_gate_test notification_gate_test.cpp ../../common/notification_gate.cpp)
state_test(protected_store_test protected_store_test.cpp ../protected_store.cpp)
state_test(startup_router_test startup_router_test.cpp ../startup_router.cpp ../../common/notification_gate.cpp)
state_test(startup_arguments_test startup_arguments_test.cpp
  ../../../../apps/bloat/windows/runner/startup_arguments.cpp ../startup_router.cpp ../../common/notification_gate.cpp)
state_test(desktop_codec_test desktop_codec_test.cpp ../desktop_codec.cpp ../protected_store.cpp ../startup_router.cpp ../../common/notification_gate.cpp)
state_test(file_operation_queue_test file_operation_queue_test.cpp)
state_test(notification_state_test notification_state_test.cpp ../notification_state.cpp ../protected_store.cpp)
if(WIN32)
  state_test(windows_store_native_test windows_store_native_test.cpp ../protected_store.cpp ../windows_store.cpp ../desktop_codec.cpp ../startup_router.cpp ../../common/notification_gate.cpp)
  target_link_libraries(windows_store_native_test PRIVATE crypt32 advapi32)
  state_test(windows_activation_native_test windows_activation_native_test.cpp
    ../windows_activation.cpp ../windows_store.cpp ../protected_store.cpp ../startup_router.cpp ../../common/notification_gate.cpp ../desktop_codec.cpp ../windows_shell.cpp
    ../notification_state.cpp ../../../../apps/bloat/windows/runner/startup_host.cpp)
  target_link_libraries(windows_activation_native_test PRIVATE crypt32 advapi32 shell32 ole32 oleaut32 uuid user32 gdi32 propsys runtimeobject)
  set_tests_properties(windows_activation_native_test PROPERTIES TIMEOUT 40)
  state_test(windows_services_native_test windows_services_native_test.cpp
    ../windows_files.cpp ../windows_data_transfer.cpp ../windows_shell.cpp ../desktop_codec.cpp ../protected_store.cpp ../startup_router.cpp ../../common/notification_gate.cpp)
  target_link_libraries(windows_services_native_test PRIVATE crypt32 advapi32 shell32 ole32 oleaut32 uuid user32 gdi32 propsys runtimeobject windowscodecs)
  set_tests_properties(windows_services_native_test PROPERTIES TIMEOUT 30)
  file(TO_CMAKE_PATH "${BLOAT_FLUTTER_SOURCE}" BLOAT_FLUTTER_SOURCE)
  set(FLUTTER_PLATFORM "${BLOAT_FLUTTER_SOURCE}/engine/src/flutter/shell/platform")
  if(NOT EXISTS "${FLUTTER_PLATFORM}/windows/public/flutter_windows.h")
    message(FATAL_ERROR "Runner fixtures require -DBLOAT_FLUTTER_SOURCE=<matching Flutter SDK checkout>")
  endif()
  state_test(windows_runner_native_test windows_runner_native_test.cpp
    ../../../../apps/bloat/windows/runner/win32_window.cpp
    ../desktop_services_windows.cpp ../windows_files.cpp ../windows_data_transfer.cpp
    ../windows_shell.cpp ../desktop_codec.cpp ../protected_store.cpp
    ../startup_router.cpp ../../common/notification_gate.cpp ../notification_state.cpp
    "${FLUTTER_PLATFORM}/common/client_wrapper/standard_codec.cc"
    "${FLUTTER_PLATFORM}/common/client_wrapper/core_implementations.cc"
    "${FLUTTER_PLATFORM}/common/client_wrapper/testing/stub_flutter_api.cc")
  target_include_directories(windows_runner_native_test SYSTEM PRIVATE
    "${FLUTTER_PLATFORM}/windows/public" "${FLUTTER_PLATFORM}/common/public"
    "${FLUTTER_PLATFORM}/common/client_wrapper/include"
    "${BLOAT_FLUTTER_SOURCE}/engine/src")
  # Use Flutter's test engine boundary and the fixture DPI query, without a DLL.
  target_compile_definitions(windows_runner_native_test PRIVATE FLUTTER_DESKTOP_LIBRARY NOMINMAX)
  if(MSVC)
    target_compile_options(windows_runner_native_test PRIVATE /wd4100)
    # Flutter's test stub initializes a uint64_t handle with the -1 sentinel.
    set_source_files_properties(
      "${FLUTTER_PLATFORM}/common/client_wrapper/testing/stub_flutter_api.cc"
      PROPERTIES COMPILE_OPTIONS /wd4245)
  endif()
  target_link_libraries(windows_runner_native_test PRIVATE crypt32 advapi32 shell32
    ole32 oleaut32 uuid user32 gdi32 propsys runtimeobject windowscodecs dwmapi)
  set_tests_properties(windows_runner_native_test PROPERTIES TIMEOUT 30)
endif()
