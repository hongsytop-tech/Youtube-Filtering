import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;

import '../../../core/providers/core_providers.dart';
import '../../../core/storage/local_storage.dart';
import '../../../core/supabase/supabase_service.dart';
import '../../favorites/providers/favorites_providers.dart';
import '../../feed/models/feed_video.dart';
import '../../feed/providers/video_states_providers.dart';

/// 인기 피드 — a feed built from every category's popular chart, separate
/// from the subscription feed. Collected on demand via the `ranking` function
/// (`categoryFeed` mode) and kept on this device so it survives restarts.
const _kStoreKey = 'trending_feed_v1';

class TrendingVideo {
  TrendingVideo(this.raw) : video = FeedVideo.fromJson(raw);

  /// Server JSON (kept for persistence).
  final Map<String, dynamic> raw;
  final FeedVideo video;

  String get videoId => video.videoId;
  int get views => (raw['viewCount'] as num?)?.toInt() ?? 0;

  /// Position in its category's chart (1 = top).
  int get chartRank => (raw['chartRank'] as num?)?.toInt() ?? 999;
}

class TrendingCategory {
  const TrendingCategory(this.id, this.name);
  final String id;
  final String name;
}

class TrendingFeed {
  const TrendingFeed({
    this.videos = const [],
    this.categories = const [],
    this.region = 'KR',
    this.fetchedAt,
    this.loading = false,
    this.error,
  });

  final List<TrendingVideo> videos;
  final List<TrendingCategory> categories;
  final String region;
  final DateTime? fetchedAt;
  final bool loading;
  final String? error;

  static const _keep = Object();

  TrendingFeed copyWith({bool? loading, Object? error = _keep}) =>
      TrendingFeed(
        videos: videos,
        categories: categories,
        region: region,
        fetchedAt: fetchedAt,
        loading: loading ?? this.loading,
        error: identical(error, _keep) ? this.error : error as String?,
      );

  factory TrendingFeed.fromJson(Map<String, dynamic> j) => TrendingFeed(
        videos: ((j['videos'] as List?) ?? const [])
            .map((e) => TrendingVideo(Map<String, dynamic>.from(e as Map)))
            .toList(),
        categories: ((j['categories'] as List?) ?? const [])
            .map((e) => TrendingCategory('${e['id']}', '${e['name']}'))
            .toList(),
        region: '${j['region'] ?? 'KR'}',
        fetchedAt: DateTime.tryParse('${j['fetchedAt'] ?? ''}')?.toLocal(),
      );
}

final trendingFeedProvider =
    StateNotifierProvider<TrendingFeedNotifier, TrendingFeed>(
  (ref) => TrendingFeedNotifier(ref.watch(localStorageProvider)),
);

class TrendingFeedNotifier extends StateNotifier<TrendingFeed> {
  TrendingFeedNotifier(this._store) : super(const TrendingFeed()) {
    final saved = _store.getJson(_kStoreKey);
    if (saved != null) state = TrendingFeed.fromJson(saved);
  }

  final LocalStorage _store;

  /// Pull every category's popular chart for [region] and replace the feed.
  Future<void> collect({required String region, required int perCategory}) async {
    if (state.loading) return;
    if (!SupabaseService.isSignedIn) {
      state = state.copyWith(error: '먼저 마이 탭에서 로그인/YouTube 연결을 해주세요.');
      return;
    }
    state = state.copyWith(loading: true, error: null);
    try {
      final res = await SupabaseService.client.functions.invoke('ranking',
          body: {
            'mode': 'categoryFeed',
            'regionCode': region,
            'perCategory': perCategory,
          });
      final data = Map<String, dynamic>.from(res.data as Map);
      final next = TrendingFeed.fromJson(data);
      if (next.videos.isEmpty) {
        state = state.copyWith(loading: false, error: '가져온 영상이 없습니다.');
        return;
      }
      state = next;
      await _store.setJson(_kStoreKey, data);
    } on FunctionException catch (e) {
      final d = e.details;
      var msg = d is Map ? '${d['detail'] ?? d['error'] ?? ''}' : '${d ?? ''}';
      if (d is Map && d['error'] == 'bad_mode') {
        msg = 'ranking 함수가 최신 버전이 아닙니다. Edge Functions에서 재배포해주세요.';
      }
      state = state.copyWith(
          loading: false, error: '수집 실패 (${e.status}): ${msg.isEmpty ? e : msg}');
    } catch (e) {
      state = state.copyWith(loading: false, error: '수집 실패: $e');
    }
  }
}

// --- view filters ------------------------------------------------------------

/// Selected category id; null = 전체.
final trendingCategoryProvider = StateProvider<String?>((_) => null);

/// all | regular (4분 이상) | shorts (4분 미만)
final trendingLengthProvider = StateProvider<String>((_) => 'all');

/// views (조회수) | recent (최신) | chart (카테고리 차트 순위)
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
