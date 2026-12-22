import 'dart:convert';

import '../core/appearance.dart';
import '../core/experimental_preferences.dart';
import '../core/models.dart';
import '../core/workspace.dart';
import 'secure_app_storage.dart';

const _unchanged = Object();

class AppPreferences {
  const AppPreferences({
    this.appearance = const AppearancePreferences(),
    this.experimental = const ExperimentalPreferences(),
    this.usernameWidth = 144,
    this.sidebarWidth = 280,
    this.grouped = true,
    this.recentRoomsFirst = false,
    this.hideBetaNotice = false,
    this.selectedAccountId,
    this.selectedSpaceAccountId,
    this.selectedSpaceId,
    this.timeZoneShares = const {},
  });

  final AppearancePreferences appearance;
  final ExperimentalPreferences experimental;
  final double usernameWidth, sidebarWidth;
  final bool grouped, recentRoomsFirst, hideBetaNotice;
  final String? selectedAccountId, selectedSpaceAccountId, selectedSpaceId;

  /// The zone Share my time zone put on each account's profile, by account
  /// ID, until it is removed.
  final Map<String, String> timeZoneShares;

  factory AppPreferences.fromWorkspace(WorkspaceSnapshot value) =>
      AppPreferences(
        appearance: value.appearance,
        usernameWidth: value.usernameWidth,
        sidebarWidth: value.sidebarWidth,
      );

  AppPreferences copyWith({
    AppearancePreferences? appearance,
    ExperimentalPreferences? experimental,
    double? usernameWidth,
    double? sidebarWidth,
    bool? grouped,
    bool? recentRoomsFirst,
    bool? hideBetaNotice,
    Object? selectedAccountId = _unchanged,
    Object? selectedSpaceAccountId = _unchanged,
    Object? selectedSpaceId = _unchanged,
    Map<String, String>? timeZoneShares,
  }) => AppPreferences(
    appearance: appearance ?? this.appearance,
    experimental: experimental ?? this.experimental,
    usernameWidth: usernameWidth ?? this.usernameWidth,
    sidebarWidth: sidebarWidth ?? this.sidebarWidth,
    grouped: grouped ?? this.grouped,
    recentRoomsFirst: recentRoomsFirst ?? this.recentRoomsFirst,
    hideBetaNotice: hideBetaNotice ?? this.hideBetaNotice,
    selectedAccountId: identical(selectedAccountId, _unchanged)
        ? this.selectedAccountId
        : selectedAccountId as String?,
    selectedSpaceAccountId: identical(selectedSpaceAccountId, _unchanged)
        ? this.selectedSpaceAccountId
        : selectedSpaceAccountId as String?,
    selectedSpaceId: identical(selectedSpaceId, _unchanged)
        ? this.selectedSpaceId
        : selectedSpaceId as String?,
    timeZoneShares: timeZoneShares ?? this.timeZoneShares,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'appearance': appearance.toJson(),
    'experimental': experimental.toJson(),
    'usernameWidth': usernameWidth,
    'sidebarWidth': sidebarWidth,
    'grouped': grouped,
    'recentRoomsFirst': recentRoomsFirst,
    'hideBetaNotice': hideBetaNotice,
    'selectedAccountId': selectedAccountId,
    'selectedSpaceAccountId': selectedSpaceAccountId,
    'selectedSpaceId': selectedSpaceId,
    'timeZoneShares': timeZoneShares,
  };

  factory AppPreferences.fromJson(Map<String, dynamic> value) {
    if (value['version'] != 1) throw const FormatException();
    final usernameWidth = (value['usernameWidth'] as num).toDouble();
    final sidebarWidth = (value['sidebarWidth'] as num).toDouble();
    final account = value['selectedAccountId'] as String?;
    final spaceAccount = value['selectedSpaceAccountId'] as String?;
    final space = value['selectedSpaceId'] as String?;
    final shares = Map<String, String>.from(
      value['timeZoneShares'] as Map? ?? const {},
    );
    if (!usernameWidth.isFinite ||
        usernameWidth < 72 ||
        usernameWidth > 320 ||
        !sidebarWidth.isFinite ||
        sidebarWidth < 220 ||
        sidebarWidth > 380 ||
        (spaceAccount == null) != (space == null) ||
        [account, spaceAccount].whereType<String>().any(
          (id) => !RegExp(r'^[a-f0-9]{32}$').hasMatch(id),
        ) ||
        space != null && (space.isEmpty || space.length > 4096) ||
        shares.length > 256 ||
        shares.entries.any(
          (share) =>
              !RegExp(r'^[a-f0-9]{32}$').hasMatch(share.key) ||
              share.value.isEmpty ||
              share.value.length > 255,
        )) {
      throw const FormatException();
    }
    return AppPreferences(
      experimental: ExperimentalPreferences.fromJson(
        Map<String, dynamic>.from(value['experimental'] as Map? ?? const {}),
      ),
      appearance: AppearancePreferences.fromJson(
        Map<String, dynamic>.from(value['appearance'] as Map),
      ),
      usernameWidth: usernameWidth,
      sidebarWidth: sidebarWidth,
      grouped: value['grouped'] as bool,
      recentRoomsFirst: value['recentRoomsFirst'] as bool? ?? false,
      hideBetaNotice: value['hideBetaNotice'] as bool? ?? false,
      selectedAccountId: account,
      selectedSpaceAccountId: spaceAccount,
      selectedSpaceId: space,
      timeZoneShares: Map.unmodifiable(shares),
    );
  }
}

class AppPreferencesStore {
  const AppPreferencesStore({
    this.namespace = 'bloat',
    SecureAppStorage? storage,
  }) : _providedStorage = storage;
  final String namespace;
  final SecureAppStorage? _providedStorage;
  SecureAppStorage get _storage =>
      _providedStorage ?? SecureAppStorage.forNamespace(namespace);
  String get _key => '$namespace.preferences.v1';

  /// Null means the app should migrate appearance/layout from its old workspace.
  /// Corrupt or inaccessible saved preferences must not be replaced with defaults.
  Future<AppPreferences?> read() async {
    try {
      final encoded = await _storage.read(_key);
      if (encoded == null) return null;
      return AppPreferences.fromJson(
        jsonDecode(encoded) as Map<String, dynamic>,
      );
    } catch (_) {
      throw const ChatFailure(
        'Could not read saved app preferences. Existing preferences have been preserved; check secure storage and retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> write(AppPreferences value) async {
    try {
      AppPreferences.fromJson(value.toJson());
      await _storage.write(_key, jsonEncode(value.toJson()));
    } catch (_) {
      throw const ChatFailure(
        'Could not save app preferences securely. Check secure storage and retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }
}
