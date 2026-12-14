import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/video_states_providers.dart';

/// Hide (제외) a video everywhere — the same synced hidden set the feed uses,
/// so it never shows up again in the feed, search or ranking lists — and offer
/// a 3s undo. Replaces any visible snackbar so hiding several in a row doesn't
/// queue them up.
void hideVideoWithUndo(BuildContext context, WidgetRef ref, String videoId) {
  ref.read(hiddenVideosProvider.notifier).hide(videoId);
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 3),
        content: const Text('영상을 제외했습니다'),
        action: SnackBarAction(
          label: '실행취소',
          onPressed: () =>
              ref.read(hiddenVideosProvider.notifier).unhide(videoId),
        ),
      ),
    );
}
