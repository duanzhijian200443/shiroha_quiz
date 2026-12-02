import 'package:flutter/widgets.dart';

import '../../application/import/snapshot_import.dart';

final class SnapshotImportScope extends InheritedWidget {
  const SnapshotImportScope(
      {super.key, required this.service, required super.child});
  final SnapshotImport service;

  static SnapshotImport? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SnapshotImportScope>()
      ?.service;

  @override
  bool updateShouldNotify(SnapshotImportScope oldWidget) =>
      service != oldWidget.service;
}
