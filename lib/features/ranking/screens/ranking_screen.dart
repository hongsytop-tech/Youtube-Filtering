import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;
import 'package:url_launcher/url_launcher.dart';

import '../../../core/supabase/supabase_service.dart';
import '../../../core/utils/upload_date.dart';
import '../../favorites/models/saved_video.dart';
import '../../favorites/providers/favorites_providers.dart';
import '../../feed/providers/video_states_providers.dart';
import '../../feed/widgets/hide_with_undo.dart';
import '../data/regions.dart';

String fmtCount(int n) {
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}억';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}만';
  return '$n';
}

String fmtDur(int s) {
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = s % 60;
  final ss = sec.toString().padLeft(2, '0');
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
  return '$m:$ss';
}

Future<void> _open(String url) =>
    launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);

/// One ranking fetch: the videos, an optional `warning` (why the list may be
/// short, e.g. the view-count backfill hit the API quota) and an `error` when
/// nothing could be shown.
typedef RankResult = ({List<RankVideo> videos, String? warning, String? error});

/// Fetch ranked videos. [max] = 최대 수집 (인기차트 + 조회수 검색 보강, 쇼츠 제외);
/// otherwise the plain 인기차트, which YouTube curates down to a handful of
/// videos for narrow categories (e.g. 과학기술).
Future<RankResult> fetchRanking({
  required bool max,
  required String region,
  required String categoryId,
  required int count,
  int? withinDays, // max only; null = 기간 제한 없음
  bool localOnly = true, // max only; drop foreign videos from the backfill
}) async {
  try {
    final res = await SupabaseService.client.functions.invoke('ranking',
        body: <String, dynamic>{
          'mode': max ? 'popularMax' : 'popular',
          'regionCode': region,
          'categoryId': categoryId,
          'max': count,
          if (max) 'publishedWithinDays': withinDays,
          if (max) 'localOnly': localOnly,
        });
    final data = res.data as Map?;
    final list = (data?['videos'] as List?) ?? const [];
    final videos =
        list.map((e) => RankVideo(Map<String, dynamic>.from(e))).toList();
    return (
      videos: videos,
      warning: data?['warning'] as String?,
      error: videos.isEmpty
          ? ((data?['detail'] as String?) ?? '결과가 없습니다.')
          : null,
    );
  } on FunctionException catch (e) {
    // Surface the server's own explanation (quota, bad_mode = 함수 미배포 등).
    final d = e.details;
    var msg = d is Map ? '${d['detail'] ?? d['error'] ?? ''}' : '${d ?? ''}';
    if (d is Map && d['error'] == 'bad_mode') {
      msg = 'ranking 함수가 최신 버전이 아닙니다. Edge Functions에서 재배포해주세요.';
    }
    return (
      videos: <RankVideo>[],
      warning: null,
      error: '가져오기 실패 (${e.status}): ${msg.isEmpty ? e : msg}',
    );
  } catch (e) {
    return (videos: <RankVideo>[], warning: null, error: '가져오기 실패: $e');
  }
}

/// 국내 영상만 — max-collect only. regionCode alone just means "viewable in
/// that region", so the view-count backfill is full of global hits.
Widget _localOnlyChip(bool value, ValueChanged<bool> onChanged) {
  return FilterChip(
    label: const Text('국내 영상만'),
    avatar: const Icon(Icons.flag_outlined, size: 18),
    selected: value,
    showCheckmark: false,
    visualDensity: VisualDensity.compact,
    onSelected: onChanged,
  );
}

/// Amber notice for a partial result (shown above the list).
Widget _warningBanner(BuildContext context, String text) {
  final cs = Theme.of(context).colorScheme;
  return Container(
    width: double.infinity,
    margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: cs.tertiaryContainer,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline, size: 16, color: cs.onTertiaryContainer),
        const SizedBox(width: 6),
        Expanded(
          child: Text(text,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: cs.onTertiaryContainer)),
        ),
      ],
    ),
  );
}

class RankVideo {
  RankVideo(this.j);
  final Map<String, dynamic> j;
  String get videoId => '${j['videoId'] ?? ''}';
  String get title => '${j['title'] ?? ''}';
  String get channelTitle => '${j['channelTitle'] ?? ''}';
  String get categoryId => '${j['categoryId'] ?? ''}';
  String get thumbnailUrl => '${j['thumbnailUrl'] ?? ''}';
  int get views => (j['viewCount'] as num?)?.toInt() ?? 0;
  int get likes => (j['likeCount'] as num?)?.toInt() ?? 0;
  int get comments => (j['commentCount'] as num?)?.toInt() ?? 0;
  int get duration => (j['durationSeconds'] as num?)?.toInt() ?? 0;
  // Short-form = 4분 미만(<240s). 일반 = 4분 이상. No official Shorts flag
  // exists, so we classify by duration, computed client-side.
  bool get isShort => duration > 0 && duration < 240;
  DateTime? get published => DateTime.tryParse('${j['publishedAt'] ?? ''}');
  String get watchUrl => 'https://www.youtube.com/watch?v=$videoId';

  SavedVideo toSaved() => SavedVideo(
        videoId: videoId,
        title: title,
        channelTitle: channelTitle,
        thumbnailUrl: thumbnailUrl,
        publishedAt: published,
        createdAt: DateTime.now(),
      );
}

class RankingScreen extends StatelessWidget {
  const RankingScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('랭킹'),
          bottom: const TabBar(tabs: [
            Tab(text: '영상 순위'),
            Tab(text: '카테고리 순위'),
          ]),
        ),
        body: const TabBarView(
          children: [_VideoRankingTab(), _CategoryRankingTab()],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
class _VideoRankingTab extends ConsumerStatefulWidget {
  const _VideoRankingTab();
  @override
  ConsumerState<_VideoRankingTab> createState() => _VideoRankingTabState();
}

class _VideoRankingTabState extends ConsumerState<_VideoRankingTab>
    with AutomaticKeepAliveClientMixin {
  // Keep results when switching to the 카테고리 순위 tab and back.
  @override
  bool get wantKeepAlive => true;

  String _region = 'KR';
  // 수집 소스. 기본은 '최대 수집(쇼츠 제외)' — 인기차트가 좁은 카테고리에서 5~15개만
  // 주기 때문에 search.list(order=viewCount)로 보강해 더 많이 모은다.
  // 'popular'는 기존 인기차트 한 방(쇼츠 포함).
  String _source = 'max'; // max | popular
  // 최대 수집 모드의 검색 기간. null = 전체(기간 제한 없음).
  int? _withinDays = 90; // 30 | 90 | 365 | null
  // 최대 수집: 조회수 검색 보강분에서 해외 영상 제외 (기본 켜짐).
  bool _localOnly = true;
  // 인기차트(mostPopular)를 한 번 받아와 길이로 나눠서 보여준다.
  // 전체(모든 인기 영상) / 일반(4분 이상) / 쇼츠(4분 미만) — 순수 화면 필터.
  String _mode = 'all'; // all | regular | shorts
  String _category = ''; // '' = 전체
  int _count = 50;
  List<Map<String, String>> _categories = [];
  List<RankVideo> _videos = [];
  // Results per fetch condition, so going back to a category (or region /
  // period / count) already fetched shows its results again without another
  // API call. Lives as long as this tab does (kept alive across tabs).
  final Map<String, RankResult> _cache = {};
  String? _warning;
  String _sort = 'views';
  bool _desc = true;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadCategories());
  }

  Future<void> _loadCategories() async {
    if (!SupabaseService.isSignedIn) return;
    try {
      final res = await SupabaseService.client.functions.invoke('ranking',
          body: {'mode': 'categories', 'regionCode': _region});
      final list = (res.data as Map?)?['categories'] as List? ?? const [];
      setState(() {
        _categories = list
            .map((e) => {
                  'id': '${e['id']}',
                  'title': '${e['title']}',
                })
            .toList();
        if (!_categories.any((c) => c['id'] == _category)) {
          _category = '';
          _videos = _cache[_cacheKey]?.videos ?? [];
          _warning = _cache[_cacheKey]?.warning;
        }
      });
    } catch (_) {/* categories are optional */}
  }

  String get _cacheKey => _source == 'max'
      ? 'max|$_region|$_category|${_withinDays ?? 'all'}|$_count|$_localOnly'
      : 'popular|$_region|$_category|$_count';

  /// Change a fetch condition, then show the results already fetched for the
  /// new condition (or nothing, so stale results of another condition never
  /// masquerade as this one).
  void _setCondition(VoidCallback change) {
    setState(() {
      change();
      final hit = _cache[_cacheKey];
      _videos = hit?.videos ?? [];
      _warning = hit?.warning;
      _error = null;
    });
  }

  Future<void> _fetch() async {
    if (!SupabaseService.isSignedIn) {
      setState(() => _error = '먼저 마이 탭에서 로그인/YouTube 연결을 해주세요.');
      return;
    }
    final key = _cacheKey;
    setState(() {
      _loading = true;
      _error = null;
      _warning = null;
      _videos = [];
    });
    final r = await fetchRanking(
      max: _source == 'max',
      region: _region,
      categoryId: _category,
      count: _count,
      withinDays: _withinDays,
      localOnly: _localOnly,
    );
    if (r.videos.isNotEmpty) _cache[key] = r;
    if (!mounted) return;
    setState(() {
      _loading = false;
      // The user may have switched condition while this was loading — keep
      // the result cached for later but don't show it under the wrong one.
      if (key != _cacheKey) return;
      _videos = r.videos;
      _warning = r.warning;
      _error = r.error;
    });
  }

  List<RankVideo> get _sorted {
    int cmp(RankVideo a, RankVideo b) {
      switch (_sort) {
        case 'likes':
          return a.likes.compareTo(b.likes);
        case 'comments':
          return a.comments.compareTo(b.comments);
        case 'duration':
          return a.duration.compareTo(b.duration);
        case 'published':
          return (a.published ?? DateTime(0))
              .compareTo(b.published ?? DateTime(0));
        default:
          return a.views.compareTo(b.views);
      }
    }

    // 제외한 영상(피드와 같은 숨김 목록)은 빼고, 선택한 모드(전체/일반/쇼츠)로 거른다.
    final hidden = ref.read(hiddenVideosProvider);
    var pool = _videos.where((v) => !hidden.contains(v.videoId)).toList();
    if (_mode == 'shorts') {
      pool = pool.where((v) => v.isShort).toList();
    } else if (_mode == 'regular') {
      pool = pool.where((v) => !v.isShort).toList();
    }
    final list = [...pool]..sort(cmp);
    if (_desc) return list.reversed.toList();
    return list;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin
    ref.watch(hiddenVideosProvider); // rebuild on 제외 / 실행취소
    final favIds = ref.watch(favoriteIdsProvider);
    final catName = {
      for (final c in _categories) c['id'] ?? '': c['title'] ?? '',
    };
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SegmentedButton<String>(
                style: const ButtonStyle(
                    visualDensity: VisualDensity.compact),
                segments: const [
                  ButtonSegment(
                      value: 'max', label: Text('🚀 최대 수집 (쇼츠 제외)')),
                  ButtonSegment(value: 'popular', label: Text('인기차트')),
                ],
                selected: {_source},
                onSelectionChanged: (s) => _setCondition(() {
                  _source = s.first;
                  // 최대 수집은 쇼츠를 제외하므로 길이 필터를 '전체'로 되돌린다.
                  if (_source == 'max') _mode = 'all';
                }),
              ),
              _regionDropdown(_region, (v) {
                _setCondition(() => _region = v);
                _loadCategories();
              }),
              // 길이 필터(전체/일반/쇼츠)는 쇼츠가 섞이는 인기차트 모드에서만.
              if (_source == 'popular')
                SegmentedButton<String>(
                  style: const ButtonStyle(
                      visualDensity: VisualDensity.compact),
                  segments: const [
                    ButtonSegment(value: 'all', label: Text('전체')),
                    ButtonSegment(value: 'regular', label: Text('일반')),
                    ButtonSegment(value: 'shorts', label: Text('쇼츠')),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (s) => setState(() => _mode = s.first),
                ),
              _categoryDropdown(),
              // 검색 기간은 최대 수집 모드에서만 의미가 있다.
              if (_source == 'max')
                _withinDaysDropdown(
                    _withinDays, (v) => _setCondition(() => _withinDays = v)),
              if (_source == 'max')
                _localOnlyChip(
                    _localOnly, (v) => _setCondition(() => _localOnly = v)),
              _countDropdown(_count, (v) => _setCondition(() => _count = v)),
              FilledButton(
                onPressed: _loading ? null : _fetch,
                child: _loading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('가져오기'),
              ),
            ],
          ),
        ),
        if (_sorted.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                const Text('정렬'),
                const SizedBox(width: 6),
                DropdownButton<String>(
                  value: _sort,
                  onChanged: (v) => setState(() => _sort = v ?? 'views'),
                  items: const [
                    DropdownMenuItem(value: 'views', child: Text('조회수')),
                    DropdownMenuItem(value: 'likes', child: Text('좋아요')),
                    DropdownMenuItem(value: 'comments', child: Text('댓글')),
                    DropdownMenuItem(value: 'published', child: Text('업로드일')),
                    DropdownMenuItem(value: 'duration', child: Text('길이')),
                  ],
                ),
                IconButton(
                  tooltip: _desc ? '내림차순' : '오름차순',
                  icon: Icon(
                      _desc ? Icons.arrow_downward : Icons.arrow_upward,
                      size: 18),
                  onPressed: () => setState(() => _desc = !_desc),
                ),
                const Spacer(),
                Text('${_sorted.length}개',
                    style: Theme.of(context).textTheme.labelSmall),
              ],
            ),
          ),
        if (_warning != null && _videos.isNotEmpty)
          _warningBanner(context, _warning!),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        if (!_loading &&
            _error == null &&
            _videos.isNotEmpty &&
            _sorted.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              _mode == 'shorts'
                  ? '이 인기차트에는 쇼츠(4분 미만)가 없습니다. 인기차트에는 쇼츠가 거의 오르지 않아요.'
                  : '이 조건에 맞는 영상이 없습니다.',
              style: TextStyle(color: Theme.of(context).hintColor),
            ),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: _sorted.length,
            itemBuilder: (_, i) {
              final v = _sorted[i];
              final fav = favIds.contains(v.videoId);
              return _VideoRow(
                rank: i + 1,
                v: v,
                fav: fav,
                category: catName[v.categoryId],
                onFav: () => ref
                    .read(favoritesProvider.notifier)
                    .toggle(v.toSaved()),
                onHide: () => hideVideoWithUndo(context, ref, v.videoId),
              );
            },
          ),
        ),
        if (_sorted.isNotEmpty) _LinkCopyBar(videos: _sorted),
      ],
    );
  }

  Widget _categoryDropdown() {
    return DropdownButton<String>(
      value: _category,
      hint: const Text('카테고리'),
      onChanged: (v) => _setCondition(() => _category = v ?? ''),
      items: [
        const DropdownMenuItem(value: '', child: Text('전체 카테고리')),
        for (final c in _categories)
          DropdownMenuItem(value: c['id'], child: Text(c['title'] ?? '')),
      ],
    );
  }
}

class _VideoRow extends StatelessWidget {
  const _VideoRow(
      {required this.rank,
      required this.v,
      required this.fav,
      required this.onFav,
      this.onHide,
      this.category});
  final int rank;
  final RankVideo v;
  final bool fav;
  final VoidCallback onFav;
  final VoidCallback? onHide;
  final String? category;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      child: InkWell(
        onTap: () => _open(v.watchUrl),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 22,
                child: Text('$rank',
                    style: const TextStyle(fontWeight: FontWeight.bold)),
              ),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: CachedNetworkImage(
                  imageUrl: v.thumbnailUrl,
                  width: 108,
                  height: 61,
                  fit: BoxFit.cover,
                  placeholder: (_, __) =>
                      const ColoredBox(color: Colors.black12),
                  errorWidget: (_, __, ___) =>
                      const ColoredBox(color: Colors.black12),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(v.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    Row(
                      children: [
                        Text(v.isShort ? '🩳 ' : '',
                            style:
                                Theme.of(context).textTheme.bodySmall),
                        Expanded(
                          child: Text(v.channelTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall),
                        ),
                        if (category != null && category!.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color:
                                  Theme.of(context).colorScheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(category!,
                                style: Theme.of(context)
                                    .textTheme
                                    .labelSmall
                                    ?.copyWith(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onSecondaryContainer)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '👁 ${fmtCount(v.views)}  👍 ${fmtCount(v.likes)}  '
                      '💬 ${fmtCount(v.comments)}  ⏱ ${fmtDur(v.duration)}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    if (v.published != null)
                      Text(
                        '📅 ${fmtUploadDate(v.published)}',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                  ],
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (onHide != null)
                    IconButton(
                      iconSize: 20,
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 32, minHeight: 28),
                      tooltip: '이 영상 제외',
                      icon: const Icon(Icons.close),
                      onPressed: onHide,
                    ),
                  IconButton(
                    iconSize: 20,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 28),
                    tooltip: '링크 복사',
                    icon: const Icon(Icons.link),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: v.watchUrl));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('링크를 복사했습니다.')),
                      );
                    },
                  ),
                  IconButton(
                    iconSize: 20,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 28),
                    tooltip: '즐겨찾기',
                    icon: Icon(fav ? Icons.star : Icons.star_border,
                        color: fav ? Colors.amber : null),
                    onPressed: onFav,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
class _CategoryRankingTab extends ConsumerStatefulWidget {
  const _CategoryRankingTab();
  @override
  ConsumerState<_CategoryRankingTab> createState() =>
      _CategoryRankingTabState();
}

class _CategoryRankingTabState extends ConsumerState<_CategoryRankingTab>
    with AutomaticKeepAliveClientMixin {
  // Keep the 집계 result when switching to the 영상 순위 tab and back.
  @override
  bool get wantKeepAlive => true;

  String _region = 'KR';
  int _perCat = 15;
  List<Map<String, dynamic>> _rankings = [];
  bool _loading = false;
  String? _error;

  Future<void> _fetch() async {
    if (!SupabaseService.isSignedIn) {
      setState(() => _error = '먼저 마이 탭에서 로그인/YouTube 연결을 해주세요.');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _rankings = [];
    });
    try {
      final res = await SupabaseService.client.functions.invoke('ranking',
          body: {
            'mode': 'categoryRankings',
            'regionCode': _region,
            'perCategory': _perCat,
          });
      final list = (res.data as Map?)?['rankings'] as List? ?? const [];
      setState(() {
        _rankings =
            list.map((e) => Map<String, dynamic>.from(e)).toList();
        if (_rankings.isEmpty) _error = '결과가 없습니다.';
      });
    } catch (e) {
      setState(() => _error = '가져오기 실패: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _regionDropdown(_region, (v) => setState(() => _region = v)),
              DropdownButton<int>(
                value: _perCat,
                onChanged: (v) => setState(() => _perCat = v ?? 15),
                items: const [
                  DropdownMenuItem(value: 10, child: Text('카테고리당 10')),
                  DropdownMenuItem(value: 15, child: Text('카테고리당 15')),
                  DropdownMenuItem(value: 20, child: Text('카테고리당 20')),
                ],
              ),
              FilledButton(
                onPressed: _loading ? null : _fetch,
                child: _loading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('집계'),
              ),
            ],
          ),
        ),
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('전 카테고리를 조회 중… (10~20초)'),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: _rankings.length,
            itemBuilder: (_, i) {
              final r = _rankings[i];
              final eng =
                  ((r['avgEngagement'] as num?)?.toDouble() ?? 0) * 100;
              return Card(
                margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                child: ListTile(
                  leading: CircleAvatar(child: Text('${i + 1}')),
                  title: Text('${r['categoryName'] ?? ''}',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    '총 조회수 ${fmtCount((r['totalViews'] as num?)?.toInt() ?? 0)} · '
                    '평균 ${fmtCount((r['avgViews'] as num?)?.toInt() ?? 0)} · '
                    '참여율 ${eng.toStringAsFixed(1)}%\n'
                    '1위: ${r['topTitle'] ?? ''}',
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  isThreeLine: true,
                  onTap: () => showModalBottomSheet(
                    context: context,
                    isScrollControlled: true,
                    showDragHandle: true,
                    builder: (_) => _CategoryVideosSheet(
                      region: _region,
                      categoryId: '${r['categoryId'] ?? ''}',
                      categoryName: '${r['categoryName'] ?? ''}',
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
Widget _regionDropdown(String value, ValueChanged<String> onChanged) {
  return DropdownButton<String>(
    value: value,
    onChanged: (v) => v == null ? null : onChanged(v),
    items: [
      for (final e in kRankingRegions.entries)
        DropdownMenuItem(value: e.key, child: Text(e.value)),
    ],
  );
}

Widget _countDropdown(int value, ValueChanged<int> onChanged) {
  return DropdownButton<int>(
    value: value,
    onChanged: (v) => v == null ? null : onChanged(v),
    items: const [
      DropdownMenuItem(value: 50, child: Text('50개')),
      DropdownMenuItem(value: 100, child: Text('100개')),
      DropdownMenuItem(value: 150, child: Text('150개')),
      DropdownMenuItem(value: 200, child: Text('200개')),
    ],
  );
}

/// 검색 기간(최대 수집 모드 전용). null = 전체(기간 제한 없음).
Widget _withinDaysDropdown(int? value, ValueChanged<int?> onChanged) {
  return DropdownButton<int?>(
    value: value,
    hint: const Text('검색 기간'),
    onChanged: onChanged,
    items: const [
      DropdownMenuItem(value: 30, child: Text('최근 30일')),
      DropdownMenuItem(value: 90, child: Text('최근 90일')),
      DropdownMenuItem(value: 365, child: Text('최근 1년')),
      DropdownMenuItem(value: null, child: Text('전체 기간')),
    ],
  );
}

/// 결과 아래에 붙는 링크 복사 바. 전체 링크를 한 번에 복사하거나, 모달에서
/// 개별 영상을 골라 복사한다.
class _LinkCopyBar extends StatelessWidget {
  const _LinkCopyBar({required this.videos});
  final List<RankVideo> videos;

  void _copyAll(BuildContext context) {
    final text = videos.map((v) => v.watchUrl).join('\n');
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${videos.length}개 링크를 복사했습니다.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Row(
            children: [
              const Text('📋 링크 복사',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              const Spacer(),
              OutlinedButton.icon(
                icon: const Icon(Icons.checklist, size: 18),
                label: const Text('선택 복사'),
                onPressed: () => showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  showDragHandle: true,
                  builder: (_) => _LinkPickerSheet(videos: videos),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.copy_all, size: 18),
                label: Text('전체 복사 (${videos.length})'),
                onPressed: () => _copyAll(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 개별 영상을 선택해 링크를 복사하는 모달. 라벨은 '순번. 제목 — 채널 (조회수)'.
class _LinkPickerSheet extends StatefulWidget {
  const _LinkPickerSheet({required this.videos});
  final List<RankVideo> videos;
  @override
  State<_LinkPickerSheet> createState() => _LinkPickerSheetState();
}

class _LinkPickerSheetState extends State<_LinkPickerSheet> {
  final Set<String> _sel = {};

  void _copySelected() {
    final text = widget.videos
        .where((v) => _sel.contains(v.videoId))
        .map((v) => v.watchUrl)
        .join('\n');
    Clipboard.setData(ClipboardData(text: text));
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${_sel.length}개 링크를 복사했습니다.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.of(context).size.height * 0.85;
    final all = _sel.length == widget.videos.length;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
            child: Row(
              children: [
                const Text('링크 복사할 영상 선택',
                    style: TextStyle(
                        fontWeight: FontWeight.w700, fontSize: 16)),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(() {
                    if (all) {
                      _sel.clear();
                    } else {
                      _sel
                        ..clear()
                        ..addAll(widget.videos.map((v) => v.videoId));
                    }
                  }),
                  child: Text(all ? '전체 해제' : '전체 선택'),
                ),
              ],
            ),
          ),
          Flexible(
            child: ListView.builder(
              itemCount: widget.videos.length,
              itemBuilder: (_, i) {
                final v = widget.videos[i];
                return CheckboxListTile(
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _sel.contains(v.videoId),
                  onChanged: (on) => setState(() {
                    if (on == true) {
                      _sel.add(v.videoId);
                    } else {
                      _sel.remove(v.videoId);
                    }
                  }),
                  title: Text('${i + 1}. ${v.title}',
                      maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                      '${v.channelTitle} (조회수 ${fmtCount(v.views)})',
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.copy_all, size: 18),
                  label: Text('선택한 ${_sel.length}개 링크 복사'),
                  onPressed: _sel.isEmpty ? null : _copySelected,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Popular videos of one category, ranked — opened from the category ranking.
class _CategoryVideosSheet extends ConsumerStatefulWidget {
  const _CategoryVideosSheet({
    required this.region,
    required this.categoryId,
    required this.categoryName,
  });
  final String region;
  final String categoryId;
  final String categoryName;

  @override
  ConsumerState<_CategoryVideosSheet> createState() =>
      _CategoryVideosSheetState();
}

class _CategoryVideosSheetState extends ConsumerState<_CategoryVideosSheet> {
  List<RankVideo> _videos = [];
  // 기본은 최대 수집: 좁은 카테고리(과학기술 등)는 인기차트가 3~15개뿐이라
  // 조회수 검색으로 보강해야 목록다운 목록이 나온다.
  String _source = 'max'; // max | popular
  int? _withinDays = 90;
  bool _localOnly = true;
  String _filter = 'all'; // all | regular | shorts (인기차트 모드 전용)
  bool _loading = true;
  String? _error;
  String? _warning;

  List<RankVideo> get _shown {
    final hidden = ref.read(hiddenVideosProvider);
    final pool = _videos.where((v) => !hidden.contains(v.videoId));
    switch (_filter) {
      case 'shorts':
        return pool.where((v) => v.isShort).toList();
      case 'regular':
        return pool.where((v) => !v.isShort).toList();
      default:
        return pool.toList();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _fetch());
  }

  int _req = 0; // drop responses superseded by a newer condition

  Future<void> _fetch() async {
    final req = ++_req;
    setState(() {
      _loading = true;
      _error = null;
      _warning = null;
      _videos = [];
    });
    final r = await fetchRanking(
      max: _source == 'max',
      region: widget.region,
      categoryId: widget.categoryId,
      count: 50,
      withinDays: _withinDays,
      localOnly: _localOnly,
    );
    if (!mounted || req != _req) return;
    setState(() {
      _loading = false;
      _videos = r.videos;
      _warning = r.warning;
      _error = r.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(hiddenVideosProvider); // rebuild on 제외 / 실행취소
    final favIds = ref.watch(favoriteIdsProvider);
    final maxH = MediaQuery.of(context).size.height * 0.85;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text('${widget.categoryName} 인기 영상',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedButton<String>(
                  style: const ButtonStyle(
                      visualDensity: VisualDensity.compact),
                  segments: const [
                    ButtonSegment(
                        value: 'max', label: Text('🚀 최대 수집 (쇼츠 제외)')),
                    ButtonSegment(value: 'popular', label: Text('인기차트')),
                  ],
                  selected: {_source},
                  onSelectionChanged: (s) {
                    _source = s.first;
                    if (_source == 'max') _filter = 'all';
                    _fetch();
                  },
                ),
                if (_source == 'max')
                  _withinDaysDropdown(_withinDays, (v) {
                    _withinDays = v;
                    _fetch();
                  }),
                if (_source == 'max')
                  _localOnlyChip(_localOnly, (v) {
                    _localOnly = v;
                    _fetch();
                  }),
                if (_source == 'popular' && _videos.isNotEmpty)
                  SegmentedButton<String>(
                    style: const ButtonStyle(
                        visualDensity: VisualDensity.compact),
                    segments: const [
                      ButtonSegment(value: 'all', label: Text('전체')),
                      ButtonSegment(value: 'regular', label: Text('일반')),
                      ButtonSegment(value: 'shorts', label: Text('쇼츠')),
                    ],
                    selected: {_filter},
                    onSelectionChanged: (s) =>
                        setState(() => _filter = s.first),
                  ),
              ],
            ),
          ),
          if (_warning != null && _videos.isNotEmpty)
            _warningBanner(context, _warning!),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(_error!,
                  style:
                      TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
          Flexible(
            child: ListView.builder(
              padding: const EdgeInsets.only(bottom: 16),
              itemCount: _shown.length,
              itemBuilder: (_, i) {
                final v = _shown[i];
                return _VideoRow(
                  rank: i + 1,
                  v: v,
                  fav: favIds.contains(v.videoId),
                  onFav: () =>
                      ref.read(favoritesProvider.notifier).toggle(v.toSaved()),
                  onHide: () => hideVideoWithUndo(context, ref, v.videoId),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
