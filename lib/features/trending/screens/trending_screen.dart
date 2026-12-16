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

String _fmtUnits(int n) {
  final s = n.toString();
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
    b.write(s[i]);
  }
  return b.toString();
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
class TrendingScreen extends ConsumerWidget {
  const TrendingScreen({super.key});

  Future<void> _openCollect(BuildContext context, WidgetRef ref) async {
    final feed = ref.read(trendingFeedProvider);
    final settings = await showModalBottomSheet<TrendingSettings>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _CollectSheet(
        initial: feed.settings,
        replacing: feed.videos.isNotEmpty,
      ),
    );
    if (settings == null) return;
    // A new collection may not contain the selected category any more.
    ref.read(trendingCategoryProvider.notifier).state = null;
    await ref.read(trendingFeedProvider.notifier).collect(settings);
    if (!context.mounted) return;
    final s = ref.read(trendingFeedProvider);
    if (s.error == null && s.notice == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('새 영상 ${s.runAdded}개를 추가했습니다 '
            '(총 ${ref.read(trendingStoredCountProvider)}개).'),
      ));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feed = ref.watch(trendingFeedProvider);
    final visible = ref.watch(trendingVisibleProvider);
    final notifier = ref.read(trendingFeedProvider.notifier);

    return Scaffold(
      appBar: AppBar(
        title: const Text('인기 피드'),
        actions: [
          if (feed.loading)
            TextButton.icon(
              onPressed: notifier.stop,
              icon: const Icon(Icons.stop_circle_outlined),
              label: const Text('중지'),
            )
          else
            IconButton(
              tooltip: '카테고리별 인기 영상 수집',
              onPressed: () => _openCollect(context, ref),
              icon: const Icon(Icons.download_for_offline),
            ),
        ],
      ),
      body: Column(
        children: [
          if (feed.videos.isNotEmpty) const _ViewControls(),
          if (feed.loading) _ProgressPanel(feed: feed),
          if (feed.error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Text(feed.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
          if (!feed.loading && (feed.notice != null || feed.pending.isNotEmpty))
            _NoticeBanner(feed: feed, onResume: notifier.resume),
          if (feed.videos.isNotEmpty) ...[
            _StatusLine(feed: feed),
            const _CategoryChips(),
          ],
          Expanded(
            child: feed.videos.isEmpty
                ? (feed.loading
                    ? const SizedBox.shrink()
                    : _Empty(onCollect: () => _openCollect(context, ref)))
                : visible.isEmpty
                    ? const Center(child: Text('이 조건에 맞는 영상이 없습니다.'))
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
        ],
      ),
    );
  }
}

/// 전체/일반/쇼츠 + sort — how the collected feed is viewed.
class _ViewControls extends ConsumerWidget {
  const _ViewControls();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final length = ref.watch(trendingLengthProvider);
    final sort = ref.watch(trendingSortProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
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
              DropdownMenuItem(value: 'chart', child: Text('카테고리 내 순위순')),
            ],
          ),
        ],
      ),
    );
  }
}

class _ProgressPanel extends StatelessWidget {
  const _ProgressPanel({required this.feed});
  final TrendingFeed feed;

  @override
  Widget build(BuildContext context) {
    final total = feed.progressTotal;
    final label = feed.progressLabel ?? '';
    final keys = feed.keysTotal > 0
        ? ' · API 키 ${feed.keysTotal}개 중 ${feed.deadKeys.length}개 소진'
        : '';
    final units =
        feed.unitsUsed > 0 ? ' · 약 ${_fmtUnits(feed.unitsUsed)} units 사용' : '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(
            value: total > 0 ? feed.progressDone / total : null,
          ),
          const SizedBox(height: 4),
          Text(
            total > 0
                ? '$label 수집 중 (${feed.progressDone}/$total)$units$keys'
                : label,
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ],
      ),
    );
  }
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({required this.feed, required this.onResume});
  final TrendingFeed feed;
  final VoidCallback onResume;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text =
        feed.notice ?? '아직 수집하지 않은 카테고리가 ${feed.pending.length}개 있습니다.';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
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
          if (feed.pending.isNotEmpty)
            TextButton(
              onPressed: onResume,
              child: Text('이어서 수집 (${feed.pending.length})'),
            ),
        ],
      ),
    );
  }
}

class _StatusLine extends ConsumerWidget {
  const _StatusLine({required this.feed});
  final TrendingFeed feed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final kept = ref.watch(trendingStoredCountProvider);
    final s = feed.settings;
    final regionName = kRankingRegions[s.region] ?? s.region;
    final how = s.boost
        ? '조회수 보강(${s.withinDays == null ? '전체 기간' : '최근 ${s.withinDays}일'}'
            '${s.localOnly ? '·국내' : ''})'
        : '차트만';
    final when = feed.fetchedAt == null ? '' : ' · ${_ago(feed.fetchedAt!)} 수집';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 2),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          '$regionName · $how · 카테고리 ${feed.categories.length}개 · '
          '영상 $kept개$when',
          style: Theme.of(context).textTheme.labelSmall,
        ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onCollect});
  final VoidCallback onCollect;

  @override
  Widget build(BuildContext context) {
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
              onPressed: onCollect,
              icon: const Icon(Icons.download_for_offline),
              label: const Text('인기 영상 수집'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 수집 설정 — region, per-category count and whether to backfill each
/// category with a view-count search (several API keys, auto-rotated).
class _CollectSheet extends StatefulWidget {
  const _CollectSheet({required this.initial, required this.replacing});
  final TrendingSettings initial;
  final bool replacing;

  @override
  State<_CollectSheet> createState() => _CollectSheetState();
}

class _CollectSheetState extends State<_CollectSheet> {
  late String _region = widget.initial.region;
  late int _perCategory = widget.initial.perCategory;
  late bool _boost = widget.initial.boost;
  late int? _withinDays = widget.initial.withinDays;
  late bool _localOnly = widget.initial.localOnly;

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('인기 영상 수집',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Row(
              children: [
                const SizedBox(width: 72, child: Text('지역')),
                DropdownButton<String>(
                  value: _region,
                  onChanged: (v) => setState(() => _region = v ?? _region),
                  items: [
                    for (final e in kRankingRegions.entries)
                      DropdownMenuItem(value: e.key, child: Text(e.value)),
                  ],
                ),
              ],
            ),
            Row(
              children: [
                const SizedBox(width: 72, child: Text('개수')),
                DropdownButton<int>(
                  value: _perCategory,
                  onChanged: (v) => setState(() => _perCategory = v ?? 50),
                  items: const [
                    DropdownMenuItem(value: 25, child: Text('카테고리당 25')),
                    DropdownMenuItem(value: 50, child: Text('카테고리당 50')),
                    DropdownMenuItem(value: 100, child: Text('카테고리당 100')),
                  ],
                ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _boost,
              onChanged: (v) => setState(() => _boost = v),
              title: const Text('조회수 검색으로 보강 (쇼츠 제외)'),
              subtitle: Text(
                _boost
                    ? '카테고리마다 인기차트 + 조회수순 검색으로 채웁니다. 검색은 1회 100 units라 '
                        '카테고리당 약 100~1,200 units가 듭니다. 키 하나의 하루 한도(10,000)를 '
                        '넘으면 다음 API 키로 자동 전환해 계속 수집하고, 키를 모두 쓰면 '
                        '남은 카테고리는 나중에 "이어서 수집"할 수 있습니다.'
                    : '인기차트만 한 번에 가져옵니다 (카테고리당 약 1 unit). '
                        '과학기술 같은 좁은 카테고리는 몇 개만 나옵니다.',
                style: small,
              ),
            ),
            if (_boost) ...[
              Row(
                children: [
                  const SizedBox(width: 72, child: Text('검색 기간')),
                  DropdownButton<int?>(
                    value: _withinDays,
                    onChanged: (v) => setState(() => _withinDays = v),
                    items: const [
                      DropdownMenuItem(value: 30, child: Text('최근 30일')),
                      DropdownMenuItem(value: 90, child: Text('최근 90일')),
                      DropdownMenuItem(value: 365, child: Text('최근 1년')),
                      DropdownMenuItem(value: null, child: Text('전체 기간')),
                    ],
                  ),
                ],
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _localOnly,
                onChanged: (v) => setState(() => _localOnly = v),
                title: const Text('국내 영상만'),
                subtitle: Text('검색 보강분에서 해외 영상을 뺍니다.', style: small),
              ),
            ],
            if (widget.replacing)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                    '새로 모은 영상은 지금 인기 피드에 추가됩니다. 기존 영상은 직접 지우기 '
                    '전까지 남고, 지운 영상은 다시 나오지 않습니다.',
                    style: small),
              ),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                icon: const Icon(Icons.download_for_offline),
                label: const Text('수집 시작'),
                onPressed: () => Navigator.of(context).pop(TrendingSettings(
                  region: _region,
                  perCategory: _perCategory,
                  boost: _boost,
                  withinDays: _withinDays,
                  localOnly: _localOnly,
                )),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

ValueNotifier<int>? _fontGen;

/// Bumped each time the engine reports new fonts (e.g. a CJK fallback font
/// finished downloading on web).
ValueNotifier<int> _fontGeneration() {
  final existing = _fontGen;
  if (existing != null) return existing;
  final gen = ValueNotifier<int>(0);
  PaintingBinding.instance.systemFonts.addListener(() => gen.value++);
  return _fontGen = gen;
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

    // On web the Korean fallback font can arrive after the first layout and
    // the chips keep their too-narrow first measurement, clipping labels.
    // Re-create the row only when the system fonts actually change (keyed by
    // a font generation), so tapping a chip doesn't reset the scroll.
    return ValueListenableBuilder<int>(
      valueListenable: _fontGeneration(),
      builder: (context, gen, _) => SizedBox(
        key: ValueKey(gen),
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
      ),
    );
  }
}
