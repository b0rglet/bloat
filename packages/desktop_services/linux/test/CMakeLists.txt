cmake_minimum_required(VERSION 3.14)
project(desktop_services_linux_notifications_tests LANGUAGES CXX)
enable_testing()
find_package(PkgConfig REQUIRED)
pkg_check_modules(GIO REQUIRED IMPORTED_TARGET gio-2.0)
pkg_check_modules(GIO_UNIX REQUIRED IMPORTED_TARGET gio-unix-2.0)
pkg_check_modules(GTK REQUIRED IMPORTED_TARGET gtk+-3.0)
pkg_check_modules(LIBSECRET REQUIRED IMPORTED_TARGET libsecret-1>=0.18.6)
set(DESKTOP_SERVICES_STORE_SOURCES ../secret_store.cpp ../../windows/protected_store.cpp
  ../../windows/desktop_codec.cpp ../../windows/startup_router.cpp)
# Notification text is shortened with the UTF-8 helper shared with Windows.
add_executable(linux_notifications_test notifications_test.cpp ../notifications.cpp ../../common/notification_gate.cpp
  ../../windows/desktop_codec.cpp ../../windows/protected_store.cpp ../../windows/startup_router.cpp)
target_compile_features(linux_notifications_test PRIVATE cxx_std_20)
target_compile_options(linux_notifications_test PRIVATE -Wall -Wextra -Werror -pedantic)
target_include_directories(linux_notifications_test PRIVATE ../../windows)
target_link_libraries(linux_notifications_test PRIVATE PkgConfig::GIO)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # A recording notification server that a private bus starts on demand; the
  # protocol test and the real application's notification acceptance use it.
  add_executable(linux_notification_daemon_fixture notification_daemon_fixture.cpp)
  target_compile_features(linux_notification_daemon_fixture PRIVATE cxx_std_20)
  target_compile_options(linux_notification_daemon_fixture PRIVATE -Wall -Wextra -Werror -pedantic)
  target_link_libraries(linux_notification_daemon_fixture PRIVATE PkgConfig::GIO)
  add_dependencies(linux_notifications_test linux_notification_daemon_fixture)
  target_compile_definitions(linux_notifications_test PRIVATE
    NOTIFICATION_DAEMON_FIXTURE="$<TARGET_FILE:linux_notification_daemon_fixture>")
endif()
add_test(NAME linux_notifications_test COMMAND linux_notifications_test)
set_tests_properties(linux_notifications_test PROPERTIES TIMEOUT 45)
# Runs a disposable gnome-keyring-daemon on a private bus without activation.
add_executable(linux_secret_store_test secret_store_test.cpp ${DESKTOP_SERVICES_STORE_SOURCES}
  ../../common/notification_gate.cpp)
target_compile_features(linux_secret_store_test PRIVATE cxx_std_20)
target_compile_options(linux_secret_store_test PRIVATE -Wall -Wextra -Werror -pedantic)
target_include_directories(linux_secret_store_test PRIVATE ../../windows)
target_link_libraries(linux_secret_store_test PRIVATE PkgConfig::GIO PkgConfig::LIBSECRET)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_test(NAME linux_secret_store_test COMMAND linux_secret_store_test)
else()
  add_test(NAME linux_secret_store_test COMMAND linux_secret_store_test --worker-only)
endif()
set_tests_properties(linux_secret_store_test PROPERTIES TIMEOUT 90)
# Headless file service checks. `linux_files_test --desktop` adds the real
# clipboard and drag and drop on a disposable X11 display.
add_executable(linux_files_test linux_files_test.cpp ../linux_files.cpp)
target_compile_features(linux_files_test PRIVATE cxx_std_20)
target_compile_options(linux_files_test PRIVATE -Wall -Wextra -Werror -pedantic)
target_include_directories(linux_files_test PRIVATE ../../windows)
target_link_libraries(linux_files_test PRIVATE PkgConfig::GTK)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(RUNNER "${CMAKE_CURRENT_SOURCE_DIR}/../../../../apps/bloat/linux/runner")
  target_sources(linux_files_test PRIVATE "${RUNNER}/app_quit_deadline.cc")
  target_include_directories(linux_files_test PRIVATE "${RUNNER}")
  target_link_options(linux_files_test PRIVATE "-Wl,--wrap=open")
endif()
add_test(NAME linux_files_test COMMAND linux_files_test)
set_tests_properties(linux_files_test PROPERTIES TIMEOUT 60)
# GLib only provides the freedesktop application database on Linux.
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # Launcher badges on a private bus; settings entries from private directories.
  add_executable(linux_desktop_shell_test desktop_shell_test.cpp ../desktop_shell.cpp)
  target_compile_features(linux_desktop_shell_test PRIVATE cxx_std_20)
  target_compile_options(linux_desktop_shell_test PRIVATE -Wall -Wextra -Werror -pedantic)
  target_link_libraries(linux_desktop_shell_test PRIVATE PkgConfig::GIO PkgConfig::GIO_UNIX)
  add_test(NAME linux_desktop_shell_test COMMAND linux_desktop_shell_test)
  set_tests_properties(linux_desktop_shell_test PROPERTIES TIMEOUT 45)
  # Browser sign-in against private desktop entries and a fake browser.
  add_executable(linux_browser_test linux_browser_test.cpp ../linux_browser.cpp
    ../../windows/startup_router.cpp ../../windows/protected_store.cpp ../../windows/desktop_codec.cpp
    ../../common/notification_gate.cpp)
  target_compile_features(linux_browser_test PRIVATE cxx_std_20)
  target_compile_options(linux_browser_test PRIVATE -Wall -Wextra -Werror -pedantic)
  target_include_directories(linux_browser_test PRIVATE ../../windows)
  target_link_libraries(linux_browser_test PRIVATE PkgConfig::GIO_UNIX)
  add_test(NAME linux_browser_test COMMAND linux_browser_test)
  set_tests_properties(linux_browser_test PROPERTIES TIMEOUT 45)
endif()
add_executable(notification_gate_test ../../windows/test/notification_gate_test.cpp ../../common/notification_gate.cpp)
target_compile_features(notification_gate_test PRIVATE cxx_std_20)
target_compile_options(notification_gate_test PRIVATE -Wall -Wextra -Werror -pedantic)
add_test(NAME notification_gate_test COMMAND notification_gate_test)

# Compile real Flutter channel/codec implementations without the engine. Supply
# the pinned Flutter source root (the directory containing engine/src/flutter).
set(BLOAT_FLUTTER_SOURCE "" CACHE PATH "Pinned Flutter source checkout")
if(BLOAT_FLUTTER_SOURCE AND CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(FLUTTER_ENGINE "${BLOAT_FLUTTER_SOURCE}/engine/src")
  set(FLUTTER_LINUX "${FLUTTER_ENGINE}/flutter/shell/platform/linux")
  # The engine is built with Clang upstream. Compile its test support without
  # applying Bloat's -Werror policy to GCC-only diagnostics in third-party code.
  add_library(flutter_channel_test_support STATIC
    "${FLUTTER_LINUX}/fl_value.cc"
    "${FLUTTER_LINUX}/fl_message_codec.cc"
    "${FLUTTER_LINUX}/fl_standard_message_codec.cc"
    "${FLUTTER_LINUX}/fl_method_codec.cc"
    "${FLUTTER_LINUX}/fl_standard_method_codec.cc"
    "${FLUTTER_LINUX}/fl_method_response.cc"
    "${FLUTTER_LINUX}/fl_method_call.cc"
    "${FLUTTER_LINUX}/fl_method_channel.cc"
    "${FLUTTER_LINUX}/fl_event_channel.cc")
  target_compile_features(flutter_channel_test_support PRIVATE cxx_std_20)
  target_compile_definitions(flutter_channel_test_support PRIVATE FLUTTER_LINUX_COMPILATION)
  target_compile_options(flutter_channel_test_support PRIVATE -Wall -Wextra -Wno-unused-parameter)
  target_include_directories(flutter_channel_test_support PUBLIC "${FLUTTER_ENGINE}" "${FLUTTER_LINUX}/public")
  target_link_libraries(flutter_channel_test_support PUBLIC PkgConfig::GIO PkgConfig::GTK)
  add_executable(plugin_channel_test plugin_channel_test.cc ../desktop_services_plugin.cc
    ../desktop_shell.cpp ../linux_browser.cpp ../linux_files.cpp ../notifications.cpp ../../common/notification_gate.cpp ${DESKTOP_SERVICES_STORE_SOURCES})
  target_compile_features(plugin_channel_test PRIVATE cxx_std_20)
  target_compile_definitions(plugin_channel_test PRIVATE FLUTTER_LINUX_COMPILATION)
  target_compile_options(plugin_channel_test PRIVATE -Wall -Wextra -Werror -UNDEBUG -Wno-unused-parameter)
  target_include_directories(plugin_channel_test PRIVATE "${FLUTTER_ENGINE}" "${FLUTTER_LINUX}/public"
    ../../windows)
  target_link_libraries(plugin_channel_test PRIVATE flutter_channel_test_support PkgConfig::LIBSECRET
    PkgConfig::GIO_UNIX)
  add_test(NAME plugin_channel_test COMMAND plugin_channel_test)
  set_tests_properties(plugin_channel_test PROPERTIES TIMEOUT 30)
endif()
