import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../platform/desktop_services.dart';

Future<void> showLicensesPanel(BuildContext context) => showBloatDialog<void>(
  context: context,
  builder: (_) => const LicensesPanel(),
);

class _Notice {
  _Notice(this.packages, String text) : _text = text, _framework = null;
  _Notice.framework(LicenseEntry entry)
    : packages = entry.packages.toList(),
      _framework = entry;

  final List<String> packages;
  final LicenseEntry? _framework;
  String? _text;

  // Flutter's paragraph parsing is deferred until this notice is opened.
  String get text => _text ??= _framework!.paragraphs
      .map((paragraph) => paragraph.text)
      .join('\n\n');
}

class LicensesPanel extends StatefulWidget {
  const LicensesPanel({
    super.key,
    this.bundle,
    this.frameworkLicenses,
    this.saveSource,
    this.standalone = false,
    this.onDismiss,
    this.viewId,
  });

  final AssetBundle? bundle;
  final Stream<LicenseEntry> Function()? frameworkLicenses;
  final Future<bool> Function(String name, Uint8List bytes)? saveSource;
  final bool standalone;
  final VoidCallback? onDismiss;
  final int? viewId;

  @override
  State<LicensesPanel> createState() => _LicensesPanelState();
}

class _LicensesPanelState extends State<LicensesPanel> {
  late AssetBundle _bundle;
  final _search = TextEditingController();
  final _details = ScrollController();
  Map<String, List<_Notice>>? _packages;
  String? _selected;
  String? _error;
  String? _saveMessage;
  bool _saveFailed = false;
  bool _saving = false;
  bool _started = false;

  bool get _canSave =>
      widget.saveSource != null || const DesktopServices().filesAvailable;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _bundle = widget.bundle ?? DefaultAssetBundle.of(context);
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final data = jsonDecode(
        await _bundle.loadString('assets/licenses/notices.json', cache: false),
      ) as Map<String, dynamic>;
      if (!mounted) return;
      final notices = <_Notice>[];
      for (final value in data['licenses'] as List) {
        final record = value as Map;
        final packages = (record['packages'] as List).cast<String>();
        final text = record['text'] as String;
        if (packages.isEmpty ||
            packages.any((p) => p.trim().isEmpty) ||
            text.trim().isEmpty) {
          throw const FormatException('Incomplete license notice.');
        }
        notices.add(_Notice(packages, text));
      }
      if (notices.isEmpty) throw const FormatException('No license notices.');
      await for (final entry
          in (widget.frameworkLicenses?.call() ?? LicenseRegistry.licenses)) {
        if (!mounted) return;
        notices.add(_Notice.framework(entry));
      }
      final byPackage = <String, List<_Notice>>{};
      for (final notice in notices) {
        for (final package in notice.packages.toSet()) {
          byPackage.putIfAbsent(package, () => []).add(notice);
        }
      }
      final names = byPackage.keys.toList()
        ..sort((a, b) {
          if (a == 'Bloat') return b == 'Bloat' ? 0 : -1;
          if (b == 'Bloat') return 1;
          return a.toLowerCase().compareTo(b.toLowerCase());
        });
      if (mounted) {
        setState(
          () => _packages = {for (final name in names) name: byPackage[name]!},
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Could not load the license notices.');
      }
    }
  }

  Future<void> _saveSource() async {
    if (_saving || !_canSave) return;
    setState(() {
      _saving = true;
      _saveMessage = null;
      _saveFailed = false;
    });
    try {
      final data = await _bundle.load('assets/licenses/mpl-sources.zip');
      if (!mounted) return;
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final saved = await (widget.saveSource != null
          ? widget.saveSource!('Bloat-MPL-source.zip', bytes)
          : const DesktopServices().saveAttachment(
              'Bloat-MPL-source.zip',
              bytes,
              viewId: widget.viewId,
            ));
      if (mounted && saved) {
        setState(() => _saveMessage = 'Source archive saved.');
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _saveFailed = true;
          _saveMessage =
              error is PlatformException && error.code == 'unsupported'
              ? 'Saving the source archive is unavailable on this platform.'
              : 'Could not save the source archive. Please try again.';
        });
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _details.dispose();
    super.dispose();
  }

  Widget _contents(BuildContext context) {
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!),
            const SizedBox(height: 12),
            BloatButton(onPressed: _load, child: const Text('Retry')),
          ],
        ),
      );
    }
    if (_packages == null) return const Center(child: BloatActivityIndicator());
    if (_selected case final String name) {
      final notices = _packages![name]!;
      return CupertinoScrollbar(
        controller: _details,
        child: ListView.separated(
          key: ValueKey('license-details-$name'),
          controller: _details,
          padding: const EdgeInsets.all(14),
          itemCount: notices.length + (widget.standalone ? 1 : 0),
          separatorBuilder: (_, _) => const BloatDivider(height: 28),
          itemBuilder: (_, index) => index == notices.length
              ? _sourceInformation(context)
              : BloatSelectableText(
                  notices[index].text,
                  style: const TextStyle(fontSize: 12, height: 1.5),
                ),
        ),
      );
    }
    final query = _search.text.trim().toLowerCase();
    final matches = _packages!.keys
        .where((name) => name.toLowerCase().contains(query))
        .toList();
    return CustomScrollView(
      key: const PageStorageKey('license-components'),
      slivers: [
        if (widget.standalone)
          SliverToBoxAdapter(
            child: Padding(padding: const EdgeInsets.all(14), child: _intro()),
          ),
        SliverToBoxAdapter(
          child: BloatTextField(
            key: const ValueKey('license-search'),
            controller: _search,
            placeholder: 'Search components…',
            leading: const Icon(CupertinoIcons.search, size: 16),
            onChanged: (_) => setState(() {}),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 8)),
        if (matches.isEmpty)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(14),
              child: Center(child: Text('No matching components')),
            ),
          )
        else
          SliverList.builder(
            itemCount: matches.length,
            itemBuilder: (_, index) {
              final name = matches[index];
              return BloatListRow(
                key: ValueKey('license-component-$name'),
                title: Text(name),
                trailing: const Icon(CupertinoIcons.chevron_right, size: 13),
                onTap: () => setState(() => _selected = name),
              );
            },
          ),
        if (widget.standalone)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: _sourceInformation(context),
            ),
          ),
      ],
    );
  }

  Widget _intro() => const Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        'Bloat is licensed under MIT. Third-party software and artwork retain their own licenses.',
      ),
      SizedBox(height: 16),
      Text('Licenses', style: TextStyle(fontWeight: FontWeight.w600)),
      SizedBox(height: 10),
    ],
  );

  Widget _sourceInformation(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        'Source for MPL-licensed dependencies, including our changes, is bundled with this app.',
        style: TextStyle(
          fontSize: 12,
          color: BloatTheme.of(context).colors.secondaryText,
        ),
      ),
      if (!_canSave) ...[
        const SizedBox(height: 8),
        const Text(
          'Saving the source archive is unavailable on this platform.',
          style: TextStyle(fontSize: 12),
        ),
      ],
    ],
  );

  void _dismiss() {
    if (widget.standalone) {
      widget.onDismiss?.call();
    } else {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final title = Row(
      children: [
        if (_selected != null) ...[
          BloatIconButton(
            tooltip: 'Back to licenses',
            onPressed: () => setState(() => _selected = null),
            icon: const Icon(CupertinoIcons.chevron_left, size: 17),
          ),
          const SizedBox(width: 8),
        ],
        Expanded(
          child: Text(
            _selected ?? 'About Bloat',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: widget.standalone
                ? BloatTheme.of(context).text.heading
                : null,
          ),
        ),
      ],
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.standalone && _selected == null) _intro(),
        Expanded(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surface,
              border: Border.all(color: colors.border, width: .5),
              borderRadius: BorderRadius.circular(6),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: _contents(context),
            ),
          ),
        ),
        if (!widget.standalone) ...[
          const SizedBox(height: 12),
          _sourceInformation(context),
        ],
        if (_saveMessage != null) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Text(
              _saveMessage!,
              style: TextStyle(
                fontSize: 12,
                color: _saveFailed ? colors.error : colors.secondaryText,
              ),
            ),
          ),
        ],
      ],
    );
    final actions = [
      BloatTextButton(
        onPressed: _saving || !_canSave ? null : _saveSource,
        child: Text(_saving ? 'Saving…' : 'Save MPL source…'),
      ),
      BloatButton(onPressed: _dismiss, child: const Text('Done')),
    ];
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _dismiss},
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: widget.standalone
            ? CupertinoPageScaffold(
                backgroundColor: colors.surface,
                child: SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        title,
                        const SizedBox(height: 20),
                        Expanded(child: content),
                        const SizedBox(height: 16),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 12,
                          runSpacing: 8,
                          children: actions,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : BloatDialog(
                title: title,
                content: SizedBox(width: 580, height: 430, child: content),
                actions: actions,
              ),
      ),
    );
  }
}
