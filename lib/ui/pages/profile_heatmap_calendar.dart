const profileHeatmapWeeks = 12;

/// Looks up a cell by the local calendar date used in review history.
int profileHeatmapCellCount(
  Map<DateTime, int> dailyCounts,
  DateTime today,
  int cellIndex,
) {
  const lastIndex = profileHeatmapWeeks * DateTime.daysPerWeek - 1;
  final day =
      DateTime(today.year, today.month, today.day + cellIndex - lastIndex);
  return dailyCounts[day] ?? 0;
}
