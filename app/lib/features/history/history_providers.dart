import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:asuna/core/clock.dart';
import 'package:asuna/data/models/history.dart';
import 'package:asuna/data/repositories/cached.dart';
import 'package:asuna/data/repositories/history_repository.dart';

/// The app's source of "now" for the history browser.
///
/// The screen compares cached fetch times against it; tests override it with
/// a fixed clock.
final clockProvider = Provider<Clock>((ref) => const SystemClock());

/// The daemon's history log behind the browser.
///
/// Startup wires it from the API client, database and reachability providers;
/// tests override it with a fake so the screen never touches the network.
final historyRepositoryProvider = Provider<HistoryRepository>(
  (ref) => throw UnimplementedError(
    'historyRepositoryProvider must be overridden with a HistoryRepository',
  ),
);

/// The days that have a log file, as served or cached by the repository.
final historyDaysProvider = FutureProvider<Cached<List<String>>>(
  (ref) => ref.watch(historyRepositoryProvider).days(),
);

/// The exchanges of one day, loaded on demand and keyed by date.
final historyDayProvider =
    FutureProvider.family<Cached<List<HistoryEntry>>, String>(
      (ref, date) => ref.watch(historyRepositoryProvider).day(date),
    );

/// The day open in the detail pane; null until the user picks one.
class SelectedHistoryDay extends Notifier<String?> {
  @override
  String? build() => null;

  /// Opens [day], or closes the detail when null.
  void select(String? day) => state = day;
}

/// Which day the browser is showing.
final selectedHistoryDayProvider =
    NotifierProvider<SelectedHistoryDay, String?>(SelectedHistoryDay.new);

/// The tier filter of the detail pane; null shows every exchange.
class HistoryTierFilter extends Notifier<int?> {
  @override
  int? build() => null;

  /// Shows only [tier], or everything when null.
  void select(int? tier) => state = tier;
}

/// Which tier the open day's exchanges are filtered by.
final historyTierFilterProvider = NotifierProvider<HistoryTierFilter, int?>(
  HistoryTierFilter.new,
);
