/// Real SDK -> Tuwunel -> Keycloak, with legacy SSO and OAuth issuer paths.
library;

import 'package:test/test.dart';

import 'matrix_oauth_fixture.dart';
import 'test_delegated_auth.dart';

void main() {
  for (final legacySso in [true, false]) {
    group(legacySso ? 'real Keycloak legacy SSO' : 'real Keycloak OAuth', () {
      oauthAuthChecks(
        tls: false,
        identityProvider: FixtureIdentityProvider.keycloak,
        checkDynamicState: false,
        legacySso: legacySso,
      );
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
