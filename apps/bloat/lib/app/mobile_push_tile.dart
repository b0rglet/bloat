import '../core/mobile_push.dart';
import 'native_widgets.dart';

class MobilePushTile extends StatelessWidget {
  const MobilePushTile({super.key, required this.push});
  final MobilePushAccount push;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: push,
    builder: (context, _) => CupertinoListTile(
      title: const Text('Background notifications'),
      subtitle: Text(push.status),
      trailing: CupertinoSwitch(
        value: push.enabled && push.service.configured,
        onChanged: push.service.configured
            ? (v) => push.refresh(request: v, enable: v, interactive: v)
            : null,
      ),
      onTap: push.denied
          ? push.service.settings
          : push.service.configured
          ? () => push.refresh(request: true, interactive: true)
          : null,
    ),
  );
}
