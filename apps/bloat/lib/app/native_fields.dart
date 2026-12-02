import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart' show SpellCheckResults, SuggestionSpan;

import 'system_spelling.dart';
import 'theme.dart';

import 'package:glass/glass.dart';

import '../platform/mobile_platform.dart';

export 'timestamps.dart';

class BloatCheckboxTile extends StatelessWidget {
  const BloatCheckboxTile({
    super.key,
    required this.value,
    required this.onChanged,
    required this.title,
    this.contentPadding = EdgeInsets.zero,
  });
  final bool value;
  final ValueChanged<bool?>? onChanged;
  final Widget title;
  final EdgeInsetsGeometry contentPadding;
  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: Padding(
        padding: contentPadding,
        child: Row(
          children: [
            CupertinoCheckbox(
              value: value,
              onChanged: onChanged,
              activeColor: BloatTheme.of(context).colors.accent,
              checkColor: BloatTheme.of(context).colors.accentText,
            ),
            const SizedBox(width: 6),
            Expanded(child: title),
          ],
        ),
      ),
    ),
  );
}

class BloatDisclosure extends StatefulWidget {
  const BloatDisclosure({
    super.key,
    required this.title,
    required this.children,
    this.tilePadding = EdgeInsets.zero,
  });
  final Widget title;
  final List<Widget> children;
  final EdgeInsetsGeometry tilePadding;
  @override
  State<BloatDisclosure> createState() => _BloatDisclosureState();
}

class _BloatDisclosureState extends State<BloatDisclosure> {
  bool _expanded = false;
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      CupertinoButton(
        padding: widget.tilePadding,
        minimumSize: const Size(0, 28),
        onPressed: () => setState(() => _expanded = !_expanded),
        child: Row(
          children: [
            Icon(
              _expanded
                  ? CupertinoIcons.chevron_down
                  : CupertinoIcons.chevron_right,
              size: 10,
              color: BloatTheme.of(context).colors.secondaryText,
            ),
            const SizedBox(width: 7),
            DefaultTextStyle.merge(
              style: BloatTheme.of(context).text.small,
              child: widget.title,
            ),
          ],
        ),
      ),
      if (_expanded) ...widget.children,
    ],
  );
}

/// Desktop text entry retains Cupertino's editing, IME, clipboard and selection.
class BloatTextField extends StatefulWidget {
  const BloatTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.label,
    this.showLabel = true,
    this.helper,
    this.error,
    this.leading,
    this.trailing,
    this.onChanged,
    this.onSubmitted,
    this.enabled = true,
    this.readOnly = false,
    this.autofocus = false,
    this.obscureText = false,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.spellCheck = false,
    this.minLines,
    this.maxLines = 1,
    this.maxLength,
    this.style,
    this.placeholderStyle,
    this.keyboardType,
    this.textInputAction,
    this.autofillHints,
    this.textCapitalization = TextCapitalization.none,
    this.padding = const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
    this.chrome = true,
  });
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? placeholder, label, helper, error;
  final Widget? leading, trailing;
  final ValueChanged<String>? onChanged, onSubmitted;
  final bool enabled,
      showLabel,
      readOnly,
      autofocus,
      obscureText,
      autocorrect,
      enableSuggestions,
      chrome;

  /// Underlines misspelled words and offers corrections from the system spell
  /// checker: through Flutter on iOS and Android, and through the desktop
  /// services on macOS. Windows and Linux fields are not checked.
  final bool spellCheck;
  final int? minLines, maxLines, maxLength;
  final TextStyle? style, placeholderStyle;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final Iterable<String>? autofillHints;
  final TextCapitalization textCapitalization;
  final EdgeInsetsGeometry padding;
  @override
  State<BloatTextField> createState() => _BloatTextFieldState();
}

class _BloatTextFieldState extends State<BloatTextField> {
  final _localFocus = FocusNode();
  FocusNode get _focus => widget.focusNode ?? _localFocus;
  // One configuration for the field's life: a new one would check it again.
  SystemSpellCheckService? _systemSpelling;
  SpellCheckConfiguration? _systemSpellCheck;

  SpellCheckConfiguration? get _spellCheck {
    if (!widget.spellCheck) return null;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
      return _systemSpellCheck ??= SpellCheckConfiguration(
        spellCheckService: _systemSpelling = SystemSpellCheckService(),
      );
    }
    return WidgetsBinding
            .instance
            .platformDispatcher
            .nativeSpellCheckServiceDefined
        ? const SpellCheckConfiguration()
        : null;
  }

  /// After a word is learned or ignored, checks the field again so its
  /// underline goes.
  Future<void> _recheckSpelling(EditableTextState field) async {
    final service = _systemSpelling;
    final text = field.textEditingValue.text;
    if (service == null || text.isEmpty) return;
    final List<SuggestionSpan>? spans;
    try {
      spans = await service.fetchSpellCheckSuggestions(
        const Locale('und'),
        text,
      );
    } on Object catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(exception: error, stack: stack, library: 'bloat'),
      );
      return;
    }
    if (spans == null ||
        !mounted ||
        !field.mounted ||
        field.textEditingValue.text != text) {
      return;
    }
    final results = SpellCheckResults(text, spans);
    setState(() => field.spellCheckResults = results);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _focus.addListener(_changed);
  }

  @override
  void didUpdateWidget(BloatTextField old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _localFocus).removeListener(_changed);
      _focus.addListener(_changed);
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_changed);
    _localFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context),
        colors = BloatTheme.of(context).colors;
    final spellCheck = _spellCheck;
    final input = Semantics(
      label: widget.label,
      child: CupertinoTextField(
        controller: widget.controller,
        focusNode: _focus,
        placeholder: widget.placeholder,
        enabled: widget.enabled,
        readOnly: widget.readOnly,
        autofocus: widget.autofocus,
        obscureText: widget.obscureText,
        autocorrect: widget.autocorrect,
        enableSuggestions: widget.enableSuggestions,
        spellCheckConfiguration: spellCheck,
        contextMenuBuilder:
            spellCheck?.spellCheckService is SystemSpellCheckService
            ? (context, field) => spellingContextMenu(
                context,
                field,
                service: _systemSpelling!,
                onDictionaryChanged: () => _recheckSpelling(field),
              )
            : fieldContextMenu,
        minLines: widget.minLines,
        maxLines: widget.maxLines,
        maxLength: widget.maxLength,
        onChanged: widget.onChanged,
        onSubmitted: widget.onSubmitted,
        textInputAction: widget.textInputAction,
        autofillHints: widget.autofillHints,
        textCapitalization: widget.textCapitalization,
        keyboardType: widget.keyboardType,
        padding: widget.padding,
        prefix: widget.leading == null
            ? null
            : Padding(
                padding: const EdgeInsets.only(left: 8),
                child: widget.leading,
              ),
        suffix: widget.trailing == null
            ? null
            : Semantics(container: true, child: widget.trailing),
        cursorColor: colors.accent,
        cursorOpacityAnimates: false,
        style:
            widget.style ??
            theme.text.body.copyWith(
              color: widget.enabled ? colors.text : colors.secondaryText,
            ),
        placeholderStyle:
            widget.placeholderStyle ??
            theme.text.body.copyWith(color: colors.secondaryText),
        decoration: widget.chrome
            ? BoxDecoration(
                color: colors.background,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: widget.error != null
                      ? colors.error
                      : _focus.hasFocus
                      ? colors.accent
                      : colors.border,
                ),
              )
            : null,
      ),
    );
    if (widget.label == null && widget.helper == null && widget.error == null) {
      return input;
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.label != null && widget.showLabel)
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: ExcludeSemantics(
              child: Text(widget.label!, style: theme.text.small),
            ),
          ),
        input,
        if (widget.error != null || widget.helper != null)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Semantics(
              liveRegion: widget.error != null,
              child: Text(
                widget.error ?? widget.helper!,
                style: theme.text.small.copyWith(
                  color: widget.error != null
                      ? colors.error
                      : colors.secondaryText,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class BloatTextFormField extends FormField<String> {
  BloatTextFormField({
    super.key,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.label,
    this.leading,
    this.trailing,
    this.onChanged,
    this.onFieldSubmitted,
    super.enabled = true,
    this.autofocus = false,
    this.obscureText = false,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.keyboardType,
    this.textInputAction,
    this.autofillHints,
    super.validator,
  }) : super(
         initialValue: controller?.text ?? '',
         builder: (state) {
           final field = state.widget as BloatTextFormField;
           return BloatTextField(
             controller: field.controller,
             focusNode: field.focusNode,
             placeholder: field.placeholder,
             label: field.label,
             error: state.errorText,
             leading: field.leading,
             trailing: field.trailing,
             enabled: field.enabled,
             autofocus: field.autofocus,
             obscureText: field.obscureText,
             autocorrect: field.autocorrect,
             enableSuggestions: field.enableSuggestions,
             keyboardType: field.keyboardType,
             textInputAction: field.textInputAction,
             autofillHints: field.autofillHints,
             onSubmitted: field.onFieldSubmitted,
             onChanged: (value) {
               state.didChange(value);
               field.onChanged?.call(value);
             },
           );
         },
       );
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? placeholder, label;
  final Widget? leading, trailing;
  final ValueChanged<String>? onChanged, onFieldSubmitted;
  final bool autofocus, obscureText, autocorrect, enableSuggestions;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final Iterable<String>? autofillHints;
}

class BloatSelectionArea extends StatefulWidget {
  const BloatSelectionArea({super.key, required this.child});
  final Widget child;
  @override
  State<BloatSelectionArea> createState() => _BloatSelectionAreaState();
}

class _BloatSelectionAreaState extends State<BloatSelectionArea> {
  final _focus = FocusNode();
  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectableRegion(
    focusNode: _focus,
    selectionControls: mobilePlatform
        ? cupertinoTextSelectionHandleControls
        : cupertinoDesktopTextSelectionControls,
    contextMenuBuilder: (context, state) =>
        CupertinoAdaptiveTextSelectionToolbar.buttonItems(
          anchors: state.contextMenuAnchors,
          buttonItems: state.contextMenuButtonItems,
        ),
    child: widget.child,
  );
}

class BloatSelectableText extends StatelessWidget {
  const BloatSelectableText(
    this.data, {
    super.key,
    this.style,
    this.textAlign,
    this.maxLines,
  });
  final String data;
  final TextStyle? style;
  final TextAlign? textAlign;
  final int? maxLines;
  @override
  Widget build(BuildContext context) => BloatSelectionArea(
    child: Text(data, style: style, textAlign: textAlign, maxLines: maxLines),
  );
}

class BloatDivider extends StatelessWidget {
  const BloatDivider({super.key, this.height = 16});
  final double height;
  @override
  Widget build(BuildContext context) => SizedBox(
    height: height,
    child: Center(
      child: Container(
        height: .5,
        color: BloatTheme.of(context).colors.border.withValues(alpha: .5),
      ),
    ),
  );
}

/// Indeterminate work uses the native activity indicator; values use a quiet bar.
class BloatActivityIndicator extends StatelessWidget {
  const BloatActivityIndicator({super.key, this.radius = 8, this.color});
  final double radius;
  final Color? color;
  @override
  Widget build(BuildContext context) => CupertinoActivityIndicator(
    radius: radius,
    color:
        color ??
        BloatControlInk.maybeOf(context) ??
        BloatTheme.of(context).colors.secondaryText,
    animating: !MediaQuery.disableAnimationsOf(context),
  );
}

class BloatProgress extends StatelessWidget {
  const BloatProgress({super.key, this.value, this.semanticsLabel});
  final double? value;
  final String? semanticsLabel;
  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    if (value == null) {
      return Semantics(
        label: semanticsLabel,
        child: const Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: CupertinoActivityIndicator(radius: 6),
          ),
        ),
      );
    }
    return Semantics(
      label: semanticsLabel,
      value: '${(value!.clamp(0, 1) * 100).round()}%',
      child: SizedBox(
        height: 3,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: Stack(
            children: [
              Positioned.fill(
                child: ColoredBox(color: colors.border.withValues(alpha: .3)),
              ),
              FractionallySizedBox(
                widthFactor: value!.clamp(0, 1),
                heightFactor: 1,
                child: ColoredBox(color: colors.secondaryText),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class BloatListRow extends StatelessWidget {
  const BloatListRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
  });
  final Widget title;
  final Widget? subtitle, leading, trailing;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;
  @override
  Widget build(BuildContext context) {
    final body = DefaultTextStyle.merge(
      textAlign: TextAlign.start,
      style: BloatTheme.of(context).text.body
          .copyWith(fontWeight: FontWeight.w400),
      child: Row(
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: 8)],
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                title,
                if (subtitle != null)
                  DefaultTextStyle.merge(
                    style: BloatTheme.of(context).text.small,
                    child: subtitle!,
                  ),
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
        ],
      ),
    );
    if (onTap == null) return Padding(padding: padding, child: body);
    return GlassButton(
      style: GlassButtonStyle.plain,
      onPressed: onTap,
      padding: padding,
      borderRadius: BorderRadius.circular(5),
      child: body,
    );
  }
}
