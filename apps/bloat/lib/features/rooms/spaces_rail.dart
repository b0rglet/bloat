import 'package:glass/glass.dart';

import '../../app/native_widgets.dart';
import '../../core/chat_controller.dart';

/// Joined Matrix Spaces are organizational groups, not separate accounts.
class SpacesRail extends StatelessWidget {
  const SpacesRail({super.key, required this.controller});
  final ChatController controller;
  static const width = 58.0;

  @override
  Widget build(BuildContext context) => SizedBox(
    key: const ValueKey('spaces-rail'),
    width: width,
    child: GlassSurface(
      borderRadius: BorderRadius.zero,
      showBorder: false,
      shadow: false,
      child: ListenableBuilder(
        listenable: Listenable.merge([
          controller.rooms,
          controller.selectedSpace,
        ]),
        builder: (context, _) {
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
            final selected = controller.selectedSpace.value == id;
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
                        borderRadius: BorderRadius.circular(12),
                        padding: EdgeInsets.zero,
                        onPressed: () => controller.selectSpace(id),
                        child: SizedBox.square(
                          dimension: 40,
                          child: Center(child: icon),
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
                    final name = space.name.trim();
                    return item(
                      space.id,
                      space.name,
                      Text(
                        name.isEmpty
                            ? '#'
                            : name.characters.first.toUpperCase(),
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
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
}
