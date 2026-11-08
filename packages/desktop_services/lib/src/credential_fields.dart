import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'models.dart';

/// An ephemeral pair of field values. Validation belongs to the application.
class DesktopCredentialValues {
  const DesktopCredentialValues({
    required this.username,
    required this.password,
  });

  final String username, password;

  @override
  String toString() => 'DesktopCredentialValues(<redacted>)';
}

/// Reads both native fields together before the application's explicit submit.
class DesktopCredentialFieldsController {
  _DesktopCredentialFieldsState? _state;
  bool _disposed = false;

  Future<DesktopCredentialValues> read() async {
    final state = _state;
    if (_disposed || state == null) throw _unavailable;
    return state._read();
  }

  void _attach(_DesktopCredentialFieldsState state) {
    if (_disposed || (_state != null && _state != state)) {
      throw StateError('The credential fields controller is already in use.');
    }
    _state = state;
  }

  void _detach(_DesktopCredentialFieldsState state) {
    if (_state == state) _state = null;
  }

  void dispose() {
    _disposed = true;
    _state = null;
  }
}

const _unavailable = DesktopException(
  DesktopErrorCode.notReady,
  'The native credential fields are not available.',
);
const _changedDuringRead = DesktopException(
  DesktopErrorCode.cancelled,
  'The credential fields changed while being read. Please try again.',
);
const _nativeFailure = DesktopException(
  DesktopErrorCode.failed,
  'The native credential fields could not be updated.',
);

/// Inline macOS username and secure password controls with system AutoFill.
///
/// The application owns the text controllers, validation, and sign-in action.
/// This widget neither saves credentials nor reads a password database. Native
/// events contain the entire pair; [onChanged] runs after both controllers have
/// been updated. Call [DesktopCredentialFieldsController.read] on submission to
/// include AutoFill edits that have not produced a text-change notification.
///
/// The fixed 132 point height contains two labelled 32 point fields, with a
/// 16 point gap between rows and four points of vertical outer padding.
class DesktopCredentialFields extends StatefulWidget {
  const DesktopCredentialFields({
    super.key,
    required this.controller,
    required this.usernameController,
    required this.passwordController,
    this.enabled = true,
    this.backgroundColor = const Color(0xffffffff),
    this.textColor = const Color(0xff1c1c1e),
    this.borderColor = const Color(0xffc6c6c8),
    this.accentColor = const Color(0xff007aff),
    this.dark = false,
    this.fontSize = 13,
    this.usernameLabel = 'Username',
    this.passwordLabel = 'Password',
    this.onChanged,
    this.onSubmitted,
    this.onError,
  }) : assert(fontSize > 0);

  static const height = 132.0;
  static const viewType = 'dev.slopbot.desktop_services/credentials';

  final DesktopCredentialFieldsController controller;
  final TextEditingController usernameController, passwordController;
  final bool enabled, dark;
  final Color backgroundColor, textColor, borderColor, accentColor;
  final double fontSize;
  final String usernameLabel, passwordLabel;
  final ValueChanged<DesktopCredentialValues>? onChanged;
  final VoidCallback? onSubmitted;
  final ValueChanged<DesktopException>? onError;

  @override
  State<DesktopCredentialFields> createState() =>
      _DesktopCredentialFieldsState();
}

class _DesktopCredentialFieldsState extends State<DesktopCredentialFields>
    with WidgetsBindingObserver {
  final _usernameFocus = FocusNode(debugLabel: 'Native username');
  final _passwordFocus = FocusNode(debugLabel: 'Native password');
  MethodChannel? _channel;
  late final Map<String, Object> _creationParams;
  late String _username, _password;
  int _revision = 0;
  bool _applyingNative = false;
  bool _valuesDirty = false;
  bool _disposed = false;
  bool _focusSyncScheduled = false;
  bool _restoreNativeFocus = false;
  int _focusEntry = 0;
  String? _nativeFocusedField;
  String? _logicalFocusedField;
  Future<void> _valueUpdate = Future<void>.value();
  DesktopException? _valueFailure;

  Map<String, Object> get _configuration => {
    'enabled': widget.enabled,
    'backgroundColor': widget.backgroundColor.toARGB32(),
    'textColor': widget.textColor.toARGB32(),
    'borderColor': widget.borderColor.toARGB32(),
    'accentColor': widget.accentColor.toARGB32(),
    'dark': widget.dark,
    'fontSize': widget.fontSize,
    'usernameLabel': widget.usernameLabel,
    'passwordLabel': widget.passwordLabel,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller._attach(this);
    _username = widget.usernameController.text;
    _password = widget.passwordController.text;
    _creationParams = {
      ..._configuration,
      'username': _username,
      'password': _password,
      'revision': _revision,
    };
    _listenToControllers();
    _usernameFocus.addListener(_focusChanged);
    _passwordFocus.addListener(_focusChanged);
  }

  void _listenToControllers() {
    widget.usernameController.addListener(_controllersChanged);
    widget.passwordController.addListener(_controllersChanged);
  }

  @override
  void didUpdateWidget(DesktopCredentialFields oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller._detach(this);
      widget.controller._attach(this);
    }
    if (oldWidget.usernameController != widget.usernameController ||
        oldWidget.passwordController != widget.passwordController) {
      oldWidget.usernameController.removeListener(_controllersChanged);
      oldWidget.passwordController.removeListener(_controllersChanged);
      _listenToControllers();
      _controllersChanged();
    }
    if (oldWidget.enabled != widget.enabled ||
        oldWidget.backgroundColor != widget.backgroundColor ||
        oldWidget.textColor != widget.textColor ||
        oldWidget.borderColor != widget.borderColor ||
        oldWidget.accentColor != widget.accentColor ||
        oldWidget.dark != widget.dark ||
        oldWidget.fontSize != widget.fontSize ||
        oldWidget.usernameLabel != widget.usernameLabel ||
        oldWidget.passwordLabel != widget.passwordLabel) {
      _send('configure', _configuration);
    }
  }

  void _controllersChanged() {
    if (_applyingNative || _disposed) return;
    final username = widget.usernameController.text;
    final password = widget.passwordController.text;
    if (username == _username && password == _password) return;
    _username = username;
    _password = password;
    _revision++;
    if (_valuesDirty) return;
    _valuesDirty = true;
    // Coalesce application writes to the pair into a single native update.
    scheduleMicrotask(_flushValues);
  }

  void _flushValues() {
    final channel = _channel;
    if (_disposed || channel == null || !_valuesDirty) return;
    _valuesDirty = false;
    final values = {
      'username': _username,
      'password': _password,
      'revision': _revision,
    };
    _valueUpdate = _valueUpdate.then((_) async {
      if (_disposed || channel != _channel) return;
      try {
        await channel.invokeMethod<void>('setValues', values);
        _valueFailure = null;
      } catch (_) {
        _valueFailure = _nativeFailure;
        _reportError(_nativeFailure);
      }
    });
  }

  void _created(int id) {
    if (_disposed) return;
    final channel = MethodChannel('${DesktopCredentialFields.viewType}/$id');
    _channel = channel;
    channel.setMethodCallHandler((call) => _handleCall(channel, call));
    // Configuring appearance never sends text back over newer native typing.
    _send('configure', _configuration);
    _flushValues();
    _focusChanged();
  }

  Future<void> _handleCall(MethodChannel channel, MethodCall call) async {
    if (_disposed || channel != _channel) return;
    switch (call.method) {
      case 'changed':
        final arguments = call.arguments;
        if (arguments is! Map || arguments['revision'] != _revision) return;
        final values = _decodeValues(arguments);
        if (values != null) _applyNative(values);
      case 'focusChanged':
        final arguments = call.arguments;
        if (arguments is! Map) return;
        final field = arguments['field'];
        if (field == null) {
          _nativeFocusedField = null;
        } else if (widget.enabled &&
            (field == 'username' || field == 'password')) {
          _nativeFocusedField = field as String;
          final focus = field == 'username' ? _usernameFocus : _passwordFocus;
          final reveal = !focus.hasFocus;
          focus.requestFocus();
          // Native Tab moves within AppKit directly, bypassing Flutter's
          // traversal callback that normally reveals the focused control.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // Reattachment and OS focus restoration retain logical focus;
            // neither should undo the user's intervening scroll position.
            if (!reveal || _disposed || !widget.enabled || !focus.hasFocus) {
              return;
            }
            final focusContext = focus.context;
            if (focusContext == null || !focusContext.mounted) return;
            unawaited(
              Scrollable.ensureVisible(
                focusContext,
                duration: Duration.zero,
                alignmentPolicy: field == 'password'
                    ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
                    : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
              ),
            );
          });
        }
      case 'traverse':
        if (!widget.enabled || call.arguments is! Map) return;
        _nativeFocusedField = null;
        final direction = (call.arguments as Map)['direction'];
        if (direction == 'next') {
          _passwordFocus.nextFocus();
        } else if (direction == 'previous') {
          _usernameFocus.previousFocus();
        }
      case 'submit':
        if (widget.enabled) widget.onSubmitted?.call();
      case 'attached':
        // A temporary native detach can end AppKit editing while the Flutter
        // proxy retains focus. Reconcile after pending Flutter focus changes.
        _restoreNativeFocus = true;
        _focusChanged();
    }
  }

  DesktopCredentialValues? _decodeValues(Map arguments) {
    final username = arguments['username'], password = arguments['password'];
    if (username is! String || password is! String) {
      _reportError(_nativeFailure);
      return null;
    }
    return DesktopCredentialValues(username: username, password: password);
  }

  void _applyNative(DesktopCredentialValues values) {
    _username = values.username;
    _password = values.password;
    _applyingNative = true;
    try {
      if (widget.usernameController.text != values.username) {
        widget.usernameController.value = TextEditingValue(
          text: values.username,
          selection: TextSelection.collapsed(offset: values.username.length),
        );
      }
      if (widget.passwordController.text != values.password) {
        widget.passwordController.value = TextEditingValue(
          text: values.password,
          selection: TextSelection.collapsed(offset: values.password.length),
        );
      }
    } finally {
      _applyingNative = false;
    }
    widget.onChanged?.call(values);
  }

  Future<DesktopCredentialValues> _read() async {
    final channel = _channel;
    if (_disposed || channel == null) throw _unavailable;
    _flushValues();
    final revision = _revision;
    await _valueUpdate;
    if (_disposed || channel != _channel) throw _unavailable;
    if (revision != _revision) throw _changedDuringRead;
    if (_valueFailure != null) throw _valueFailure!;
    Object? result;
    try {
      result = await channel.invokeMethod<Object?>('read');
    } catch (_) {
      throw _nativeFailure;
    }
    if (_disposed || channel != _channel) throw _unavailable;
    if (revision != _revision ||
        result is! Map ||
        result['revision'] != revision) {
      throw _changedDuringRead;
    }
    final values = _decodeValues(result);
    if (values == null) throw _nativeFailure;
    _applyNative(values);
    return values;
  }

  void _focusChanged() {
    if (_disposed || _focusSyncScheduled) return;
    _focusSyncScheduled = true;
    // Focus listeners and EditableText's deferred hide must finish first. In
    // particular, switching between the pair must never send an interim blur.
    scheduleMicrotask(() {
      scheduleMicrotask(() {
        _focusSyncScheduled = false;
        unawaited(_syncFocus());
      });
    });
  }

  String? get _focusedField => !widget.enabled
      ? null
      : _usernameFocus.hasFocus
      ? 'username'
      : _passwordFocus.hasFocus
      ? 'password'
      : null;

  bool get _canSyncNativeFocus {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Desktop FocusManager temporarily moves focus to its root while macOS
    // owns an authentication panel. Reconcile only after it restores focus.
    if (state == AppLifecycleState.resumed) _focusChanged();
  }

  Future<void> _syncFocus() async {
    if (_disposed || _channel == null || !_canSyncNativeFocus) return;
    final field = _focusedField;
    final restore = _restoreNativeFocus;
    _restoreNativeFocus = false;
    if (field == _logicalFocusedField && (!restore || field == null)) return;
    final entering = _logicalFocusedField == null && field != null;
    _logicalFocusedField = field;
    if (entering) {
      final entry = ++_focusEntry;
      final channel = _channel;
      // macOS does not implement TextInput.setPlatformViewClient. Its ordinary
      // clear/hide can return first responder to Flutter after a native click.
      // Finish that supported text-input handoff before focusing AppKit. This
      // runs only on entry, never when an AutoFill/Touch ID window gains focus.
      try {
        await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      } catch (_) {
        _reportError(_nativeFailure);
        return;
      }
      if (_disposed || channel != _channel || entry != _focusEntry) return;
      if (!_canSyncNativeFocus) {
        // Flutter's old text-client cleanup may already have resigned AppKit's
        // editor. Finish that interrupted handoff after the system panel yields,
        // using the then-current proxy without another TextInput.hide.
        _restoreNativeFocus = true;
        return;
      }
      // The user can switch between native fields while the handoff is in
      // flight. Restore its current target after hide, not the original one.
      final current = _focusedField;
      if (current == null) return;
      _logicalFocusedField = current;
      _nativeFocusedField = current;
      _send('focus', {'field': current});
      return;
    } else if (!restore && field == _nativeFocusedField) {
      return;
    }
    _nativeFocusedField = field;
    _send(field == null ? 'blur' : 'focus', {'field': field});
  }

  void _send(String method, [Object? arguments]) {
    final channel = _channel;
    if (channel == null || _disposed) return;
    unawaited(
      channel.invokeMethod<void>(method, arguments).catchError((Object _) {
        _reportError(_nativeFailure);
      }),
    );
  }

  void _reportError(DesktopException error) {
    if (!_disposed) widget.onError?.call(error);
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    widget.controller._detach(this);
    widget.usernameController.removeListener(_controllersChanged);
    widget.passwordController.removeListener(_controllersChanged);
    _usernameFocus.dispose();
    _passwordFocus.dispose();
    final channel = _channel;
    _channel = null;
    channel?.setMethodCallHandler(null);
    if (channel != null) {
      unawaited(
        channel.invokeMethod<void>('dispose').catchError((Object _) {}),
      );
    }
    _username = '';
    _password = '';
    _creationParams.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Native credential fields are only available on macOS.',
      );
    }
    return SizedBox(
      height: DesktopCredentialFields.height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ExcludeFocus(
            child: AppKitView(
              viewType: DesktopCredentialFields.viewType,
              creationParams: _creationParams,
              creationParamsCodec: const StandardMessageCodec(),
              onPlatformViewCreated: _created,
            ),
          ),
          // Native accessibility owns the fields; these nodes only bridge the
          // Flutter traversal order and never intercept pointer input.
          IgnorePointer(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                children: [
                  Focus(
                    focusNode: _usernameFocus,
                    canRequestFocus: widget.enabled,
                    includeSemantics: false,
                    child: const SizedBox(height: 54, width: double.infinity),
                  ),
                  const SizedBox(height: 16),
                  Focus(
                    focusNode: _passwordFocus,
                    canRequestFocus: widget.enabled,
                    includeSemantics: false,
                    child: const SizedBox(height: 54, width: double.infinity),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
