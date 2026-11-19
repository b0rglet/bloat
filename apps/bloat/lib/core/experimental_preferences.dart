/// Opt-in app features whose Matrix proposals may still change.
class ExperimentalPreferences {
  const ExperimentalPreferences({this.threadNames = false});

  final bool threadNames;

  Map<String, Object> toJson() => {'threadNames': threadNames};

  factory ExperimentalPreferences.fromJson(Map<String, dynamic> value) =>
      ExperimentalPreferences(
        threadNames: value['threadNames'] as bool? ?? false,
      );
}
