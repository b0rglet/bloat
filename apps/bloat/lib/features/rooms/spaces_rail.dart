import 'dart:typed_data';

import 'package:glass/glass.dart';

import '../../core/models.dart';
import '../../core/room_features_backend.dart';

import '../../app/native_widgets.dart';
import '../../app/chrome.dart';
import '../../core/chat_controller.dart';
import '../../core/account_navigation.dart';

/// Joined Matrix Spaces are organizational groups, not separate accounts.
class SpacesRail extends StatelessWidget {
  const SpacesRail({super.key, required this.controller, this.navigation});
  final ChatController controller;
  final AccountNavigation? navigation;
  static const width = 58.0;

  @override
  Widget build(BuildContext context) => SizedBox(
    key: const ValueKey('spaces-rail'),
    width: width,
    child: _surface(
      context,
      child: ListenableBuilder(
        listenable:
            navigation ??
            Listenable.merge([controller.rooms, controller.selectedSpace]),
        builder: (context, _) {
          if (navigation?.multiple == true) return _accounts(context);
          final colors = BloatTheme.of(context).colors;
          final spaces = controller.rooms.value.where((r) => r.isSpace).toList()
            ..sort(
              (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
            );
          Widget item(
            String? id,
            String label,
            Widget icon, {
            bool unread = false,
          }) {
            final selected =
                (navigation == null
                    ? controller.selectedSpace.value
                    : navigation!.selectedSpace?.spaceId) ==
                id;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: GlassTooltip(
                message: label,
                child: Semantics(
                  label: label,
                  selected: selected,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      GlassButton(
                        key: ValueKey('space-${id ?? 'all'}'),
                        style: selected
                            ? GlassButtonStyle.tinted
                            : GlassButtonStyle.plain,
                        borderRadius: BorderRadius.circular(
                          BloatChromeScope.isMacOSOf(context) ? 10 : 12,
                        ),
                        padding: EdgeInsets.zero,
                        onPressed: () => navigation == null
                            ? controller.selectSpace(id)
                            : navigation!.selectSpace(
                                id == null
                                    ? null
                                    : (
                                        accountId:
                                            navigation!.accounts.single.id,
                                        spaceId: id,
                                      ),
                              ),
                        child: SizedBox.square(
                          dimension: 40,
                          child: Center(child: _ink(context, selected, icon)),
                        ),
                      ),
                      if (unread)
                        Positioned(
                          right: 0,
                          top: 1,
                          child: IgnorePointer(
                            child: Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: colors.text,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          }

          return Column(
            children: [
              const SizedBox(height: 4),
              item(
                null,
                'All conversations',
                const Icon(CupertinoIcons.square_grid_2x2, size: 21),
              ),
              if (spaces.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  child: SizedBox(
                    height: 1,
                    child: ColoredBox(color: colors.border),
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.only(bottom: 8),
                  itemCount: spaces.length,
                  itemBuilder: (context, index) {
                    final space = spaces[index];
                    return item(
                      space.id,
                      space.name,
                      _spaceIcon(controller, space),
                      unread: controller
                          .roomsInSpace(space.id)
                          .any(
                            (r) =>
                                r.unreadCount > 0 ||
                                r.mentionCount > 0 ||
                                r.markedUnread,
                          ),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    ),
  );

  Widget _ink(BuildContext context, bool selected, Widget child) {
    if (!BloatChromeScope.isMacOSOf(context)) return child;
    final colors = BloatTheme.of(context).colors;
    final color = selected && BloatChromeScope.activeOf(context)
        ? colors.accent
        : colors.secondaryText;
    return IconTheme.merge(
      data: IconThemeData(color: color),
      child: DefaultTextStyle.merge(
        style: TextStyle(color: color),
        child: child,
      ),
    );
  }

  Widget _surface(BuildContext context, {required Widget child}) =>
      BloatChromeScope.isMacOSOf(context)
      ? BloatChromeSurface(role: BloatChromeRole.sidebar, child: child)
      : GlassSurface(
          borderRadius: BorderRadius.zero,
          showBorder: false,
          shadow: false,
          child: child,
        );

  Widget _accounts(BuildContext context) {
    final owner = navigation!;
    final names = {
      for (final account in owner.accounts)
        account.id: account.userId.split(':').first.replaceFirst('@', ''),
    };
    final repeatedNames = <String>{};
    final seenNames = <String>{};
    for (final name in names.values) {
      if (!seenNames.add(name)) repeatedNames.add(name);
    }
    final rows = <Object>[];
    for (final account in owner.accounts) {
      final spaces =
          account.controller?.rooms.value
              .where((room) => room.isSpace)
              .toList() ??
          [];
      spaces.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
      if (spaces.isEmpty) continue;
      rows.add(account);
      rows.addAll(spaces.map((space) => AccountRoomEntry(account, space)));
    }
    Widget spaceButton(AccountRoomEntry entry) {
      final ref = (accountId: entry.account.id, spaceId: entry.room.id);
      final selected = owner.selectedSpace == ref;
      final unread = entry.account.controller!
          .roomsInSpace(entry.room.id)
          .any(
            (room) =>
                room.unreadCount > 0 ||
                room.mentionCount > 0 ||
                room.markedUnread,
          );
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: GlassTooltip(
          message: '${entry.room.name} · ${entry.account.userId}',
          child: Semantics(
            label: '${entry.room.name}, ${entry.account.userId}',
            selected: selected,
            child: Stack(
              alignment: Alignment.center,
              children: [
                GlassButton(
                  key: ValueKey(('space', ref)),
                  style: selected
                      ? GlassButtonStyle.tinted
                      : GlassButtonStyle.plain,
                  borderRadius: BorderRadius.circular(
                    BloatChromeScope.isMacOSOf(context) ? 10 : 12,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: () => owner.selectSpace(ref),
                  child: SizedBox.square(
                    dimension: 40,
                    child: Center(
                      child: _ink(
                        context,
                        selected,
                        _spaceIcon(entry.account.controller!, entry.room),
                      ),
                    ),
                  ),
                ),
                if (unread)
                  Positioned(
                    right: 0,
                    top: 1,
                    child: IgnorePointer(
                      child: Container(
                        key: ValueKey(('space-unread', ref)),
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: BloatTheme.of(context).colors.text,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        const SizedBox(height: 4),
        GlassTooltip(
          message: 'All conversations',
          child: GlassButton(
            key: const ValueKey('space-all'),
            style: owner.selectedSpace == null
                ? GlassButtonStyle.tinted
                : GlassButtonStyle.plain,
            padding: EdgeInsets.zero,
            onPressed: () => owner.selectSpace(null),
            child: SizedBox.square(
              dimension: 40,
              child: _ink(
                context,
                owner.selectedSpace == null,
                const Icon(CupertinoIcons.square_grid_2x2, size: 21),
              ),
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: rows.length,
            itemBuilder: (context, index) => switch (rows[index]) {
              AccountRoomEntry entry => spaceButton(entry),
              AccountView account => Padding(
                padding: const EdgeInsets.fromLTRB(3, 12, 3, 2),
                child: GlassTooltip(
                  message: account.userId,
                  child: Column(
                    children: [
                      Text(
                        names[account.id]!,
                        key: ValueKey(('space-account', account.id)),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9,
                          color: BloatTheme.of(context).colors.secondaryText,
                        ),
                      ),
                      if (repeatedNames.contains(names[account.id]))
                        Text(
                          account.userId.substring(
                            account.userId.indexOf(':') + 1,
                          ),
                          key: ValueKey(('space-account-server', account.id)),
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 8,
                            color: BloatTheme.of(context).colors.secondaryText,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              _ => const SizedBox.shrink(),
            },
          ),
        ),
      ],
    );
  }
}

Widget _spaceIcon(ChatController owner, ChatRoom room) {
  final name = room.name.trim();
  final fallback = Text(
    name.isEmpty ? '#' : name.characters.first.toUpperCase(),
    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
  );
  final source = owner.accountBackend, avatar = room.spaceAvatar;
  if (source is! SpaceAvatarBackend || avatar == null) return fallback;
  return _SpaceAvatar(
    key: ValueKey((owner, room.id, avatar)),
    controller: owner,
    load: () => (source as SpaceAvatarBackend).spaceThumbnail(room.id, avatar),
    fallback: fallback,
  );
}

class _SpaceAvatar extends StatefulWidget {
  const _SpaceAvatar({
    super.key,
    required this.controller,
    required this.load,
    required this.fallback,
  });
  final ChatController controller;
  final Future<Uint8List?> Function() load;
  final Widget fallback;

  @override
  State<_SpaceAvatar> createState() => _SpaceAvatarState();
}

class _SpaceAvatarState extends State<_SpaceAvatar> {
  late Future<Uint8List?> _image;
  @override
  void initState() {
    super.initState();
    _image = widget.load();
    widget.controller.connection.addListener(_connectionChanged);
  }

  void _connectionChanged() {
    if (widget.controller.connection.value == ConnectionStatus.online) {
      setState(() => _image = widget.load());
    }
  }

  @override
  void dispose() {
    widget.controller.connection.removeListener(_connectionChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _image,
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      if (bytes == null || bytes.isEmpty) return widget.fallback;
      return ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: Image.memory(
          bytes,
          width: 32,
          height: 32,
          fit: BoxFit.cover,
          cacheWidth: 96,
          cacheHeight: 96,
          excludeFromSemantics: true,
          errorBuilder: (_, _, _) => widget.fallback,
        ),
      );
    },
  );
}
