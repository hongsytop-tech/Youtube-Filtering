/// Upload date for result lists: absolute date plus how long ago, e.g.
/// `2026.12.03 · 11일 전`. Ranking/search results span up to years, so the
/// year is always shown (unlike the feed's short relative label).
String fmtUploadDate(DateTime? t) {
  if (t == null) return '';
  final local = t.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final date = '${local.year}.${two(local.month)}.${two(local.day)}';
  return '$date · ${_ago(local)}';
}

String _ago(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.isNegative || d.inMinutes < 1) return '방금';
  if (d.inMinutes < 60) return '${d.inMinutes}분 전';
  if (d.inHours < 24) return '${d.inHours}시간 전';
  if (d.inDays < 30) return '${d.inDays}일 전';
  if (d.inDays < 365) return '${d.inDays ~/ 30}개월 전';
  return '${d.inDays ~/ 365}년 전';
}
