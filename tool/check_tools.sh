#!/usr/bin/env bash
# Headless Dart tooling regressions; no app builds, GUI or Matrix accounts.
set -euo pipefail
cd "$(dirname "$0")/.."
exec dart test --reporter expanded \
  tool/test_alpha_install.dart \
  tool/test_fixture_credentials.dart \
  tool/test_native_fixture.dart \
  tool/test_tool_runtime.dart \
  tool/test_build_tools.dart \
  tool/test_process_ownership.dart \
  tool/test_macos_artifact.dart \
  tool/test_macos_signing.dart \
  tool/test_setup_macos_signing.dart \
  tool/test_native_windows.dart \
  tool/test_profile_macos.dart \
  tool/test_desktop_command.dart \
  tool/test_campaign.dart \
  tool/test_oauth_browser.dart \
  tool/test_tuwunel_build.dart \
  tool/test_setup_keycloak.dart \
  tool/test_dart_tooling.dart \
  tool/test_oauth_probe.dart \
  tool/test_native_browser_policy.dart \
  tool/test_oauth_tls_proxy.dart \
  tool/test_oauth_fixture.dart \
  tool/test_quit_auth_fixture.dart \
  tool/test_security_probe.dart \
  tool/test_worker_deadlines.dart \
  tool/test_security_proxy.dart \
  tool/test_federation_fixture.dart \
  tool/test_matrix_fixture.dart \
  tool/test_run_launcher.dart \
  tool/test_launcher_arguments.dart \
  tool/test_release_signing.dart \
  tool/test_native_licenses.dart \
  tool/test_webrtc_apple.dart \
  tool/test_sdk_patches.dart \
  tool/test_desktop_acceptance.dart \
  tool/test_windows_package.dart \
  tool/test_linux_package.dart \
  tool/test_windows_validation.dart \
  tool/test_android_integration_test.dart \
  tool/test_audit_android_apk.dart \
  packages/bloat_matrix/tool/test_audit_bundle.dart
