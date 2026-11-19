import 'package:glass/glass.dart';

import '../core/experimental_preferences.dart';
import 'native_widgets.dart';
import 'settings_form.dart';

class ExperimentalContent extends StatelessWidget {
  const ExperimentalContent({
    super.key,
    required this.preferences,
    required this.onChanged,
  });

  final ExperimentalPreferences preferences;
  final ValueChanged<ExperimentalPreferences>? onChanged;

  @override
  Widget build(BuildContext context) => BloatSettingsGroup(
    title: 'Experimental features',
    footer: const Text(
      'These features are still being developed and may change. '
      'They are off by default and apply to all accounts in Bloat.',
    ),
    children: [
      BloatSettingsRow(
        label: 'Thread names',
        subtitle: const Text(
          'Name threads you start, or moderate. Names are shared with clients '
          'that support this experiment and stay encrypted in encrypted rooms. '
          'Other clients may show the original message or notify on a rename.',
        ),
        controlWidth: 50,
        control: GlassSwitch(
          key: const ValueKey('experimental-thread-names'),
          semanticLabel: 'Thread names',
          value: preferences.threadNames,
          onChanged: onChanged == null
              ? null
              : (value) =>
                    onChanged!(ExperimentalPreferences(threadNames: value)),
        ),
      ),
    ],
  );
}
