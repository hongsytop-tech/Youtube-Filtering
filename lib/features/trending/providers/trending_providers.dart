import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;

import '../../../core/providers/core_providers.dart';
import '../../../core/storage/local_storage.dart';
import '../../../core/supabase/supabase_service.dart';
import '../../../core/utils/youtube_categories.dart';
import '../../favorites/providers/favorites_providers.dart';
import '../../feed/models/feed_video.dart';
import '../../feed/providers/video_states_providers.dart';

/// 인기 피드 — a feed built from every category's popular videos, separate
/// from the subscription feed, kept on this device so it survives restarts.
///
/// Two ways to collect (both via the `ranking` Edge Function):
///  * 차트만 — one `categoryFeed` call: every category's mostPopular chart.
///    ~1 unit per category, but narrow categories only have a handful.
///  * 조회수 검색 보강 — one `popularMax` call *per category* (chart + view-
///    count search backfill, Shorts excluded). Search costs 100 units a page,
///    so a full run can span several API keys: the server rotates to the next
///    key when one runs out, and we carry the list of exhausted keys from call
///    to call so later categories go straight to a live key. When every key is
///    spent the remaining categories stay `pending` and can be resumed.
const _kStoreKey = 'trending_feed_v1';

class TrendingVideo {
  TrendingVideo(this.raw) : video = FeedVideo.fromJson(raw);

  /// Server JSON (kept for persistence).
  final Map<String, dynamic> raw;
  final FeedVideo video;

  String get videoId => video.videoId;
  int get views => (raw['viewCount'] as num?)?.toInt() ?? 0;

  /// Position in its category's list (1 = top).
  int get chartRank => (raw['chartRank'] as num?)?.toInt() ?? 999;
}

class TrendingCategory {
  const TrendingCategory(this.id, this.name);
  final String id;
  final String name;

  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  /// The `categories` mode sends the name as `title`, `categoryFeed` as
  /// `name`. Feeds saved before this fix stored the literal "null", so fall
  /// back to the built-in Korean label when the name is missing.
  static TrendingCategory fromJson(dynamic e) {
    final id = '${e['id']}';
    final raw = e['name'] ?? e['title'];
    final name = raw == null ? '' : '$raw'.trim();
    return TrendingCategory(
      id,
      name.isEmpty || name == 'null' ? YoutubeCategories.label(id) : name,
    );
  }
}

/// How a collection is made. Saved with the feed so 이어서 수집 resumes with
/// the same settings.
class TrendingSettings {
  const TrendingSettings({
    this.region = 'KR',
    this.perCategory = 50,
    this.boost = true,
    this.withinDays = 90,
    this.localOnly = true,
  });

  final String region;
  final int perCategory;

  /// 조회수 검색 보강 (per-category popularMax, Shorts excluded).
  final bool boost;
  final int? withinDays; // boost only; null = 기간 제한 없음
  final bool localOnly; // boost only

  Map<String, dynamic> toJson() => {
        'region': region,
        'perCategory': perCategory,
        'boost': boost,
        'withinDays': withinDays,
        'localOnly': localOnly,
      };

  factory TrendingSettings.fromJson(Map<String, dynamic>? j) => j == null
      ? const TrendingSettings()
      : TrendingSettings(
          region: '${j['region'] ?? 'KR'}',
          perCategory: (j['perCategory'] as num?)?.toInt() ?? 50,
          boost: j['boost'] as bool? ?? true,
          withinDays: (j['withinDays'] as num?)?.toInt(),
          localOnly: j['localOnly'] as bool? ?? true,
        );
}

class TrendingFeed {
  const TrendingFeed({
    this.videos = const [],
    this.categories = const [],
    this.pending = const [],
    this.settings = const TrendingSettings(),
    this.fetchedAt,
    this.loading = false,
    this.progressDone = 0,
    this.progressTotal = 0,
    this.progressLabel,
    this.unitsUsed = 0,
    this.keysTotal = 0,
    this.deadKeys = const [],
    this.notice,
    this.error,
    this.runAdded = 0,
  });

  final List<TrendingVideo> videos;

  /// Categories that produced videos (for the chips).
  final List<TrendingCategory> categories;

  /// Categories still to collect (boost mode) — non-empty after a stop or
  /// once every API key's quota is spent.
  final List<TrendingCategory> pending;
  final TrendingSettings settings;
  final DateTime? fetchedAt;

  // --- live run state (not persisted) ---
  final bool loading;
  final int progressDone;
  final int progressTotal;
  final String? progressLabel;
  final int unitsUsed;
  final int keysTotal;
  final List<int> deadKeys;

  /// Non-error info (quota exhausted, stopped, failed categories).
  final String? notice;
  final String? error;

  /// New videos added by the current / last collection run.
  final int runAdded;

  String get region => settings.region;

  static const _keep = Object();

  TrendingFeed copyWith({
    List<TrendingVideo>? videos,
    List<TrendingCategory>? categories,
    List<TrendingCategory>? pending,
    TrendingSettings? settings,
    DateTime? fetchedAt,
    bool? loading,
    int? progressDone,
    int? progressTotal,
    Object? progressLabel = _keep,
    int? unitsUsed,
    int? keysTotal,
    List<int>? deadKeys,
    Object? notice = _keep,
    Object? error = _keep,
    int? runAdded,
  }) =>
      TrendingFeed(
        videos: videos ?? this.videos,
        categories: categories ?? this.categories,
        pending: pending ?? this.pending,
        settings: settings ?? this.settings,
        fetchedAt: fetchedAt ?? this.fetchedAt,
        loading: loading ?? this.loading,
        progressDone: progressDone ?? this.progressDone,
        progressTotal: progressTotal ?? this.progressTotal,
        progressLabel: identical(progressLabel, _keep)
            ? this.progressLabel
            : progressLabel as String?,
        unitsUsed: unitsUsed ?? this.unitsUsed,
        keysTotal: keysTotal ?? this.keysTotal,
        deadKeys: deadKeys ?? this.deadKeys,
        notice: identical(notice, _keep) ? this.notice : notice as String?,
        error: identical(error, _keep) ? this.error : error as String?,
        runAdded: runAdded ?? this.runAdded,
      );

  Map<String, dynamic> toJson() => {
        'region': settings.region,
        'settings': settings.toJson(),
        'fetchedAt': fetchedAt?.toUtc().toIso8601String(),
        'categories': [for (final c in categories) c.toJson()],
        'pending': [for (final c in pending) c.toJson()],
        'videos': [for (final v in videos) v.raw],
      };

  factory TrendingFeed.fromJson(Map<String, dynamic> j) {
    final settings = TrendingSettings.fromJson(
        (j['settings'] as Map?)?.cast<String, dynamic>());
    return TrendingFeed(
      videos: ((j['videos'] as List?) ?? const [])
          .map((e) => TrendingVideo(Map<String, dynamic>.from(e as Map)))
          .toList(),
      categories: ((j['categories'] as List?) ?? const [])
          .map(TrendingCategory.fromJson)
          .toList(),
      pending: ((j['pending'] as List?) ?? const [])
          .map(TrendingCategory.fromJson)
          .toList(),
      // Older saves (차트만, before settings existed) only carried region.
      settings: j['settings'] == null
          ? TrendingSettings(region: '${j['region'] ?? 'KR'}', boost: false)
          : settings,
      fetchedAt: DateTime.tryParse('${j['fetchedAt'] ?? ''}')?.toLocal(),
    );
  }
}

/// Merge freshly collected videos into [existing]. Videos already there get
/// fresh stats (views, rank) but keep their place; videos in [hidden] (the
/// user removed them) are dropped from both, so they never come back.
/// Returns the merged list and how many videos were new.
@visibleForTesting
({List<TrendingVideo> videos, int added}) mergeTrendingVideos(
  List<TrendingVideo> existing,
  List<Map<String, dynamic>> got,
  Set<String> hidden,
) {
  final byId = <String, TrendingVideo>{
    for (final v in existing)
      if (!hidden.contains(v.videoId)) v.videoId: v,
  };
  var added = 0;
  for (final raw in got) {
    final id = '${raw['videoId'] ?? ''}';
    if (id.isEmpty || hidden.contains(id)) continue;
    if (!byId.containsKey(id)) added++;
    byId[id] = TrendingVideo(raw); // overwrite keeps the original position
  }
  return (videos: byId.values.toList(), added: added);
}

final trendingFeedProvider =
    StateNotifierProvider<TrendingFeedNotifier, TrendingFeed>(
  (ref) => TrendingFeedNotifier(
    ref.watch(localStorageProvider),
    () => ref.read(hiddenVideosProvider),
  ),
);

/// Collections ACCUMULATE: a new run merges into the feed instead of
/// replacing it, so videos only leave when the user removes them (✕). Removed
/// videos are skipped on every later merge (and pruned from storage then, not
/// at removal time, so 실행취소 still works).
class TrendingFeedNotifier extends StateNotifier<TrendingFeed> {
  TrendingFeedNotifier(this._store, this._hiddenIds)
      : super(const TrendingFeed()) {
    final saved = _store.getJson(_kStoreKey);
    if (saved != null) state = TrendingFeed.fromJson(saved);
  }

  final LocalStorage _store;
  final Set<String> Function() _hiddenIds;
  bool _stop = false;

  Future<void> _save() async {
    try {
      await _store.setJson(_kStoreKey, state.toJson());
    } catch (_) {
      // Browser storage full: keep the in-memory feed, tell the user.
      state = state.copyWith(
          notice: '기기 저장 공간이 부족해 인기 피드를 저장하지 못했습니다. '
              '필요 없는 영상을 지워 주세요.');
    }
  }

  ({List<TrendingVideo> videos, int added}) _merge(
          List<Map<String, dynamic>> got) =>
      mergeTrendingVideos(state.videos, got, _hiddenIds());

  List<TrendingCategory> _unionCategories(Iterable<TrendingCategory> more) {
    final out = [...state.categories];
    for (final c in more) {
      if (!out.any((x) => x.id == c.id)) out.add(c);
    }
    return out;
  }

  /// Ask the running collection to stop after the current category.
  void stop() => _stop = true;

  /// Run a collection with [settings]; results are added to the feed.
  Future<void> collect(TrendingSettings settings) async {
    if (state.loading) return;
    if (!SupabaseService.isSignedIn) {
      state = state.copyWith(error: '먼저 마이 탭에서 로그인/YouTube 연결을 해주세요.');
      return;
    }
    _stop = false;
    state = state.copyWith(
      loading: true,
      error: null,
      notice: null,
      unitsUsed: 0,
      deadKeys: const [],
      runAdded: 0,
      progressDone: 0,
      progressTotal: 0,
      progressLabel: '카테고리 목록 확인 중…',
    );
    if (!settings.boost) return _collectChartOnly(settings);

    // Boost: list the categories, then collect them one call each.
    try {
      final res = await SupabaseService.client.functions.invoke('ranking',
          body: {'mode': 'categories', 'regionCode': settings.region});
      final cats = (((res.data as Map?)?['categories'] as List?) ?? const [])
          .map(TrendingCategory.fromJson)
          .toList();
      if (cats.isEmpty) {
        state = state.copyWith(
            loading: false, progressLabel: null, error: '카테고리를 가져오지 못했습니다.');
        return;
      }
      // Keep the collected videos; this run adds to them.
      state = state.copyWith(
        settings: settings,
        fetchedAt: DateTime.now(),
        pending: cats,
        progressTotal: cats.length,
      );
      await _save();
    } catch (e) {
      state = state.copyWith(
          loading: false, progressLabel: null, error: _describe(e, '수집 실패'));
      return;
    }
    await _runPending();
  }

  /// Continue the categories left by a stop or an exhausted quota.
  Future<void> resume() async {
    if (state.loading || state.pending.isEmpty) return;
    if (!SupabaseService.isSignedIn) {
      state = state.copyWith(error: '먼저 마이 탭에서 로그인/YouTube 연결을 해주세요.');
      return;
    }
    _stop = false;
    // Progress counts over what is left (a category cut short by the quota
    // is both partly collected and still pending).
    state = state.copyWith(
      loading: true,
      error: null,
      notice: null,
      progressDone: 0,
      progressTotal: state.pending.length,
    );
    await _runPending();
  }

  Future<void> _runPending() async {
    final s = state.settings;
    final failed = <String>[];
    var exhausted = false;

    while (state.pending.isNotEmpty && !_stop) {
      final c = state.pending.first;
      state = state.copyWith(progressLabel: c.name);
      Map<String, dynamic>? data;
      try {
        final res =
            await SupabaseService.client.functions.invoke('ranking', body: {
          'mode': 'popularMax',
          'regionCode': s.region,
          'categoryId': c.id,
          'max': s.perCategory,
          'publishedWithinDays': s.withinDays,
          'localOnly': s.localOnly,
          'skipKeys': state.deadKeys,
        });
        data = Map<String, dynamic>.from(res.data as Map);
      } on FunctionException catch (e) {
        final d = e.details;
        if (e.status == 429) {
          _absorbKeyState(d is Map ? d['keyState'] : null);
          exhausted = true;
          break; // keep c pending
        }
        failed.add(c.name);
      } catch (_) {
        failed.add(c.name);
      }

      final rest = [...state.pending]..removeAt(0);
      if (data != null) {
        _absorbKeyState(data['keyState']);
        final units = (data['unitsUsed'] as num?)?.toInt() ?? 0;
        final got = ((data['videos'] as List?) ?? const [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        for (var i = 0; i < got.length; i++) {
          got[i]['chartRank'] = i + 1;
        }
        final merged = _merge(got);
        exhausted = data['exhausted'] == true;
        state = state.copyWith(
          videos: merged.videos,
          runAdded: state.runAdded + merged.added,
          categories: got.isEmpty ? state.categories : _unionCategories([c]),
          // A category cut short by the quota stays pending to be refilled.
          pending: exhausted ? state.pending : rest,
          unitsUsed: state.unitsUsed + units,
          progressDone: state.progressDone + (exhausted ? 0 : 1),
        );
      } else {
        state =
            state.copyWith(pending: rest, progressDone: state.progressDone + 1);
      }
      await _save();
      if (exhausted) break;
    }

    final notes = <String>[
      if (exhausted)
        state.keysTotal > 0
            ? 'API 키 ${state.keysTotal}개의 할당량을 모두 썼습니다. '
                '남은 카테고리 ${state.pending.length}개는 할당량이 초기화된 뒤'
                '(태평양 시간 자정) 또는 키를 추가한 뒤 "이어서 수집"하세요.'
            : 'YouTube API 할당량을 모두 썼습니다. 남은 카테고리 '
                '${state.pending.length}개는 내일 "이어서 수집"하세요.'
      else if (_stop && state.pending.isNotEmpty)
        '수집을 중지했습니다. 남은 카테고리 ${state.pending.length}개.',
      if (failed.isNotEmpty) '실패한 카테고리: ${failed.join(', ')}',
    ];
    state = state.copyWith(
      loading: false,
      progressLabel: null,
      notice: notes.isEmpty ? null : notes.join('\n'),
    );
    _stop = false;
  }

  void _absorbKeyState(dynamic ks) {
    if (ks is! Map) return;
    state = state.copyWith(
      keysTotal: (ks['total'] as num?)?.toInt() ?? state.keysTotal,
      deadKeys: ((ks['dead'] as List?) ?? const [])
          .map((e) => (e as num).toInt())
          .toList(),
    );
  }

  /// 차트만: every category's mostPopular chart in a single call.
  Future<void> _collectChartOnly(TrendingSettings settings) async {
    try {
      final res =
          await SupabaseService.client.functions.invoke('ranking', body: {
        'mode': 'categoryFeed',
        'regionCode': settings.region,
        'perCategory': settings.perCategory,
      });
      final data = Map<String, dynamic>.from(res.data as Map);
      final next = TrendingFeed.fromJson(data);
      if (next.videos.isEmpty) {
        state = state.copyWith(
            loading: false, progressLabel: null, error: '가져온 영상이 없습니다.');
        return;
      }
      final merged = _merge([for (final v in next.videos) v.raw]);
      state = state.copyWith(
        videos: merged.videos,
        runAdded: merged.added,
        categories: _unionCategories(next.categories),
        settings: settings,
        fetchedAt: next.fetchedAt ?? DateTime.now(),
        loading: false,
        progressLabel: null,
      );
      await _save();
    } catch (e) {
      state = state.copyWith(
          loading: false, progressLabel: null, error: _describe(e, '수집 실패'));
    }
  }

  String _describe(Object e, String prefix) {
    if (e is FunctionException) {
      final d = e.details;
      var msg = d is Map ? '${d['detail'] ?? d['error'] ?? ''}' : '${d ?? ''}';
      if (d is Map && d['error'] == 'bad_mode') {
        msg = 'ranking 함수가 최신 버전이 아닙니다. Edge Functions에서 재배포해주세요.';
      }
      return '$prefix (${e.status}): ${msg.isEmpty ? e : msg}';
    }
    return '$prefix: $e';
  }
}

// --- view filters ------------------------------------------------------------

/// Videos kept in the feed, not counting ones the user removed.
final trendingStoredCountProvider = Provider<int>((ref) {
  final hidden = ref.watch(hiddenVideosProvider);
  return ref
      .watch(trendingFeedProvider)
      .videos
      .where((v) => !hidden.contains(v.videoId))
      .length;
});

/// Selected category id; null = 전체.
final trendingCategoryProvider = StateProvider<String?>((_) => null);

/// all | regular (4분 이상) | shorts (4분 미만)
final trendingLengthProvider = StateProvider<String>((_) => 'all');

/// views (조회수) | recent (최신) | chart (카테고리 내 순위)
final trendingSortProvider = StateProvider<String>((_) => 'views');

/// Collected videos minus 제거한(hidden) and 즐겨찾기한 ones — same rules as the
/// subscription feed — and the length filter. Category is applied on top.
final trendingPoolProvider = Provider<List<TrendingVideo>>((ref) {
  final feed = ref.watch(trendingFeedProvider);
  final hidden = ref.watch(hiddenVideosProvider);
  final favs = ref.watch(favoriteIdsProvider);
  final len = ref.watch(trendingLengthProvider);
  return feed.videos.where((v) {
    if (hidden.contains(v.videoId) || favs.contains(v.videoId)) return false;
    if (len == 'shorts') return v.video.isShort;
    if (len == 'regular') return !v.video.isShort;
    return true;
  }).toList();
});

/// Per-category counts of the pool (for the chips).
final trendingCategoryCountsProvider = Provider<Map<String, int>>((ref) {
  final counts = <String, int>{};
  for (final v in ref.watch(trendingPoolProvider)) {
    counts.update(v.video.categoryId, (n) => n + 1, ifAbsent: () => 1);
  }
  return counts;
});

final trendingVisibleProvider = Provider<List<TrendingVideo>>((ref) {
  final cat = ref.watch(trendingCategoryProvider);
  final sort = ref.watch(trendingSortProvider);
  final list = ref
      .watch(trendingPoolProvider)
      .where((v) => cat == null || v.video.categoryId == cat)
      .toList();
  switch (sort) {
    case 'recent':
      list.sort((a, b) => b.video.publishedAt.compareTo(a.video.publishedAt));
    case 'chart':
      list.sort((a, b) {
        final r = a.chartRank.compareTo(b.chartRank);
        return r != 0 ? r : b.views.compareTo(a.views);
      });
    default:
      list.sort((a, b) => b.views.compareTo(a.views));
  }
  return list;
});
