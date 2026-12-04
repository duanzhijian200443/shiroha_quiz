import 'dart:async';

/// Carries an invocation's live check through the existing F1 read ports.
/// Each owner checks immediately before it starts another read. The caller
/// retains the original future until its already-admitted I/O has settled.
abstract final class CurrentArtifactReadAdmission {
  static final Object _key = Object();

  static void Function()? get _current =>
      Zone.current[_key] as void Function()?;

  static bool get isScoped => _current != null;

  static void check() => _current?.call();

  static Future<T> run<T>(
    void Function() check,
    Future<T> Function() action,
  ) async {
    final parent = _current;
    void checkRead() {
      parent?.call();
      check();
    }

    checkRead();
    return runZoned(action, zoneValues: {_key: checkRead});
  }
}
