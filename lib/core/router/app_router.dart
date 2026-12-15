import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/auth/screens/login_screen.dart';
import '../../features/categories/screens/categories_screen.dart';
import '../../features/channels/screens/channel_fetch_screen.dart';
import '../../features/favorites/screens/favorites_screen.dart';
import '../../features/feed/screens/feed_screen.dart';
import '../../features/insights/screens/insights_screen.dart';
import '../../features/ranking/screens/ranking_screen.dart';
import '../../features/settings/screens/settings_screen.dart';
import '../../features/trending/screens/trending_screen.dart';
import '../../shell/app_shell.dart';
import '../supabase/supabase_service.dart';
import 'auth_refresh_notifier.dart';

class Routes {
  static const feed = '/feed';
  static const trending = '/trending';
  static const categories = '/categories';
  static const favorites = '/favorites';
  static const insights = '/insights';
  static const channels = '/channels';
  static const ranking = '/ranking';
  static const settings = '/settings';
  static const login = '/login';
}

final routerProvider = Provider<GoRouter>((ref) {
  final refresh = AuthRefreshNotifier(ref);
  ref.onDispose(refresh.dispose);

  return GoRouter(
    initialLocation: Routes.feed,
    refreshListenable: refresh,
    redirect: (context, state) {
      // Backend off → app is fully usable offline; skip the auth gate.
      if (!SupabaseService.isReady) return null;

      final loggedIn = SupabaseService.isSignedIn;
      final loggingIn = state.matchedLocation == Routes.login;

      if (!loggedIn && !loggingIn) return Routes.login;
      if (loggedIn && loggingIn) return Routes.feed;
      return null;
    },
    routes: [
      GoRoute(
        path: Routes.login,
        builder: (_, __) => const LoginScreen(),
      ),
      // StatefulShellRoute keeps each tab's widget tree alive in an
      // IndexedStack, so search results / ranking results / scroll positions
      // survive switching tabs. Branch order must match AppShell's tabs; the
      // hidden 카테고리 tab is the last branch with no nav destination.
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) =>
            AppShell(navigationShell: navigationShell),
        branches: [
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.feed,
              builder: (_, __) => const FeedScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.trending,
              builder: (_, __) => const TrendingScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.favorites,
              builder: (_, __) => const FavoritesScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.insights,
              builder: (_, __) => const InsightsScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.channels,
              builder: (_, __) => const ChannelFetchScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.ranking,
              builder: (_, __) => const RankingScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.settings,
              builder: (_, __) => const SettingsScreen(),
            ),
          ]),
          StatefulShellBranch(routes: [
            GoRoute(
              path: Routes.categories,
              builder: (_, __) => const CategoriesScreen(),
            ),
          ]),
        ],
      ),
    ],
  );
});
