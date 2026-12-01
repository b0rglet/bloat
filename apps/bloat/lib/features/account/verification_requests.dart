import 'package:flutter/widgets.dart';

import '../../core/account_navigation.dart';
import '../../core/chat_controller.dart';

/// An account with pending verification requests from its other sessions.
typedef VerificationRequestPrompt = ({
  String accountId,
  String label,
  int count,
});

/// The signed-in accounts of [navigation], or [controller] alone when there is
/// no navigation.
List<({String id, String userId, ChatController controller})>
verificationAccounts(
  AccountNavigation? navigation,
  ChatController controller,
) => navigation == null
    ? [(id: '', userId: controller.backend.userId, controller: controller)]
    : [
        for (final account in navigation.accounts)
          if (account.controller case final controller?)
            (id: account.id, userId: account.userId, controller: controller),
      ];

/// Builds one prompt per account in [accounts] with pending requests, and
/// rebuilds as requests arrive, are answered or expire. A request expires
/// after ten minutes, so each account's requests are shown wherever its
/// conversations are, not only in its settings. Labels name the account when
/// there are several.
class VerificationRequests extends StatelessWidget {
  const VerificationRequests({
    super.key,
    required this.accounts,
    required this.builder,
  });
  final List<({String id, String userId, ChatController controller})> accounts;
  final Widget Function(
    BuildContext context,
    List<VerificationRequestPrompt> prompts,
  )
  builder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      for (final account in accounts) account.controller.verificationOffers,
    ]),
    builder: (context, _) => builder(context, [
      for (final account in accounts)
        if (account.controller.verificationOffers.value.length case final count
            when count > 0)
          (
            accountId: account.id,
            count: count,
            label: accounts.length > 1
                ? 'Review verification requests for ${account.userId} ($count)'
                : 'Review verification requests ($count)',
          ),
    ]),
  );
}
