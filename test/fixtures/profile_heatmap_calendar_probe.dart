import 'dart:convert';
import 'dart:io';

import 'package:shiroha_quiz/ui/pages/profile_heatmap_calendar.dart';

final profileCalendarWindows = [
  (DateTime.utc(2025, 12, 17), DateTime(2026, 3, 10, 15)),
  (DateTime.utc(2026, 8, 12), DateTime(2026, 11, 3, 15)),
];

// Step through civil dates in UTC, then build local keys as the history does.
List<DateTime> expectedProfileDays(DateTime firstUtc) => List.generate(84, (i) {
      final date = firstUtc.add(Duration(days: i));
      return DateTime(date.year, date.month, date.day);
    });

Map<String, Object> profileCalendarProbe() {
  final windows = <List<int>>[];
  for (final (firstUtc, today) in profileCalendarWindows) {
    final counts = {
      for (final (i, day) in expectedProfileDays(firstUtc).indexed) day: i + 1,
    };
    windows.add(
        List.generate(84, (i) => profileHeatmapCellCount(counts, today, i)));
  }
  return {
    'offsets': [
      DateTime(2026, 3, 8).timeZoneOffset.inMinutes,
      DateTime(2026, 3, 9).timeZoneOffset.inMinutes,
      DateTime(2026, 11, 1).timeZoneOffset.inMinutes,
      DateTime(2026, 11, 2).timeZoneOffset.inMinutes,
    ],
    'windows': windows,
  };
}

void main() => stdout.writeln(jsonEncode(profileCalendarProbe()));
