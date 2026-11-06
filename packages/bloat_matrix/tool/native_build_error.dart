class NativeBuildFailure implements Exception {
  const NativeBuildFailure(this.message);
  final String message;
  @override
  String toString() => message;
}
