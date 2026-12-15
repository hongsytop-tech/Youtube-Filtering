import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feed/widgets/hide_with_undo.dart';
import '../../feed/widgets/video_card.dart';
import '../../ranking/data/regions.dart';
import '../providers/trending_providers.dart';

String _fmtViews(int n) {
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}억';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}만';
  return '$n';
}

String _ago(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return '방금';
  if (d.inMinutes < 60) return '${d.inMinutes}분 전';
  if (d.inHours < 24) return '${d.inHours}시간 전';
  return '${d.inDays}일 전';
}

/// 인기 피드 — every category's popular videos gathered into one feed,
/// separate from the subscription feed. Cards are the feed's own VideoCard,
/// so ★ 즐겨찾기 / 🔗 링크 복사 / ✕ 제거(실행취소) work the same way.
class TrendingScreen extends ConsumerStatefulWidget {
  const TrendingScreen({super.key});

  @override
  ConsumerState<TrendingScreen> createState() => _TrendingScreenState();
}

class _TrendingScreenState extends ConsumerState<TrendingScreen> {
  late String _region = ref.read(trendingFeedProvider).region;
  int _perCategory = 50;

  Future<void> _collect() async {
    // A new collection may not contain the selected category any more.
    ref.read(trendingCategoryProvider.notifier).state = null;
    await ref
        .read(trendingFeedProvider.notifier)
        .collect(region: _region, perCategory: _perCategory);
    if (!mounted) return;
    final s = ref.read(trendingFeedProvider);
    if (s.error == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('카테고리 ${s.categories.length}개에서 '
            '영상 ${s.videos.length}개를 모았습니다.'),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final feed = ref.watch(trendingFeedProvider);
    final visible = ref.watch(trendingVisibleProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('인기 피드'),
        actions: [
          IconButton(
            tooltip: '카테고리별 인기 영상 수집',
            onPressed: feed.loading ? null : _collect,
            icon: feed.loading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.download_for_offline),
          ),
        ],
      ),
      body: Column(
        children: [
          _controls(feed),
          if (feed.error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Text(feed.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
          if (feed.videos.isNotEmpty) ...[
            _statusLine(feed),
            const _CategoryChips(),
          ],
          Expanded(
            child: feed.videos.isEmpty
                ? _empty(feed)
                : RefreshIndicator(
                    onRefresh: _collect,
                    child: visible.isEmpty
                        ? ListView(children: const [
                            Padding(
                              padding: EdgeInsets.all(32),
                              child: Center(
                                  child: Text('이 조건에 맞는 영상이 없습니다.')),
                            ),
                          ])
                        : ListView.builder(
                            padding: const EdgeInsets.only(bottom: 16),
                            itemCount: visible.length,
                            itemBuilder: (_, i) {
                              final v = visible[i];
                              return VideoCard(
                                key: ValueKey(v.videoId),
                                video: v.video,
                                meta: '👁 ${_fmtViews(v.views)}',
                                onHide: () =>
                                    hideVideoWithUndo(context, ref, v.videoId),
                              );
                            },
                          ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _controls(TrendingFeed feed) {
    final length = ref.watch(trendingLengthProvider);
    final sort = ref.watch(trendingSortProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Wrap(
        spacing: 8,
        runSpacing: 0,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String>(
            value: _region,
            onChanged: (v) => setState(() => _region = v ?? _region),
            items: [
              for (final e in kRankingRegions.entries)
                DropdownMenuItem(value: e.key, child: Text(e.value)),
            ],
          ),
          DropdownButton<int>(
            value: _perCategory,
            onChanged: (v) => setState(() => _perCategory = v ?? 50),
            items: const [
              DropdownMenuItem(value: 25, child: Text('카테고리당 25')),
              DropdownMenuItem(value: 50, child: Text('카테고리당 50')),
              DropdownMenuItem(value: 100, child: Text('카테고리당 100')),
            ],
          ),
          SegmentedButton<String>(
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            segments: const [
              ButtonSegment(value: 'all', label: Text('전체')),
              ButtonSegment(value: 'regular', label: Text('일반')),
              ButtonSegment(value: 'shorts', label: Text('쇼츠')),
            ],
            selected: {length},
            onSelectionChanged: (s) =>
                ref.read(trendingLengthProvider.notifier).state = s.first,
          ),
          DropdownButton<String>(
            value: sort,
            onChanged: (v) =>
                ref.read(trendingSortProvider.notifier).state = v ?? 'views',
            items: const [
              DropdownMenuItem(value: 'views', child: Text('조회수순')),
              DropdownMenuItem(value: 'recent', child: Text('최신순')),
              DropdownMenuItem(value: 'chart', child: Text('차트 순위순')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statusLine(TrendingFeed feed) {
    final regionName = kRankingRegions[feed.region] ?? feed.region;
    final when = feed.fetchedAt == null ? '' : ' · ${_ago(feed.fetchedAt!)} 수집';
    final stale = _region != feed.region
        ? ' (지역을 바꿨어요 — 수집 버튼을 눌러 새로 모으세요)'
        : '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          '$regionName · 카테고리 ${feed.categories.length}개 · '
          '영상 ${feed.videos.length}개$when$stale',
          style: Theme.of(context).textTheme.labelSmall,
        ),
      ),
    );
  }

  Widget _empty(TrendingFeed feed) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.local_fire_department_outlined, size: 48),
            const SizedBox(height: 12),
            const Text(
              '모든 카테고리의 인기 영상을 모아\n새로운 피드를 만듭니다.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            Text(
              '내 구독 피드와는 별개로 저장됩니다.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: feed.loading ? null : _collect,
              icon: const Icon(Icons.download_for_offline),
              label: Text(feed.loading ? '수집 중…' : '인기 영상 수집'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 전체 + one chip per category, with counts of what's currently visible.
class _CategoryChips extends ConsumerWidget {
  const _CategoryChips();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feed = ref.watch(trendingFeedProvider);
    final counts = ref.watch(trendingCategoryCountsProvider);
    final selected = ref.watch(trendingCategoryProvider);
    final total = counts.values.fold<int>(0, (a, b) => a + b);
    void select(String? id) =>
        ref.read(trendingCategoryProvider.notifier).state = id;

    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: ChoiceChip(
              label: Text('전체 $total'),
              showCheckmark: false,
              selected: selected == null,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => select(null),
            ),
          ),
          for (final c in feed.categories)
            if ((counts[c.id] ?? 0) > 0)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text('${c.name} ${counts[c.id]}'),
                  showCheckmark: false,
                  selected: selected == c.id,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => select(selected == c.id ? null : c.id),
                ),
              ),
        ],
      ),
    );
  }
}
