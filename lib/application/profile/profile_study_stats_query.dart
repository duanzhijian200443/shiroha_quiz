/// All review records grouped by local calendar day, including dates outside
/// the visible heatmap.
final class ProfileStudyStats {
  ProfileStudyStats._(this.dailyCounts, this.totalReviews, this.learningDays);

  final Map<DateTime, int> dailyCounts;
  final int totalReviews;
  final int learningDays;
}

final class ProfileStudyStatsQuery {
  const ProfileStudyStatsQuery(this._readDailyCounts);

  final Future<Map<DateTime, int>> Function() _readDailyCounts;

  Future<ProfileStudyStats> read() async {
    final dailyCounts =
        Map<DateTime, int>.unmodifiable(await _readDailyCounts());
    var totalReviews = 0;
    var learningDays = 0;
    for (final count in dailyCounts.values) {
      totalReviews += count;
      if (count > 0) learningDays++;
    }
    return ProfileStudyStats._(dailyCounts, totalReviews, learningDays);
  }
}
