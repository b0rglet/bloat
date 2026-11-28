cmake_minimum_required(VERSION 3.16)
project(bloat_linux_policy_test LANGUAGES CXX)
enable_testing()
find_package(PkgConfig REQUIRED)
pkg_check_modules(GLIB REQUIRED IMPORTED_TARGET glib-2.0>=2.66)
find_package(Threads REQUIRED)
get_filename_component(ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../.." ABSOLUTE)
add_executable(bloat_linux_policy_test
  native_policy_test.cc
  ../app_quit_deadline.cc
  ../desktop_preferences.cc
  ../quit_signals.cc
  ../startup_refusal.cc
  "${ROOT}/packages/desktop_services/linux/instance_lease.cc")
target_compile_features(bloat_linux_policy_test PRIVATE cxx_std_14)
target_compile_options(bloat_linux_policy_test PRIVATE -Wall -Wextra -Werror -UNDEBUG)
target_include_directories(bloat_linux_policy_test PRIVATE
  .. "${ROOT}/packages/desktop_services/linux")
target_link_libraries(bloat_linux_policy_test PRIVATE PkgConfig::GLIB Threads::Threads)
add_test(NAME bloat_linux_policy COMMAND bloat_linux_policy_test)
