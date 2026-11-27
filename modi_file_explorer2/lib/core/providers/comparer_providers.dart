import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/datasources/android/android_comparer_repository.dart';
import '../../data/repositories/comparer_recent_repository_impl.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/repositories/comparer_repository.dart';
import 'storage_providers.dart';

final comparerRepositoryProvider = Provider<ComparerRepository>(
  (ref) => AndroidComparerRepository(ref.watch(storageRepositoryProvider)),
);

final comparerRecentRepositoryProvider = Provider<ComparerRecentRepository>(
  (ref) => SharedPreferencesComparerRecentRepository(),
);

final comparerRecentComparisonsProvider =
    StateNotifierProvider<
      ComparerRecentComparisonsController,
      AsyncValue<List<ComparerRecentComparison>>
    >((ref) {
      final controller = ComparerRecentComparisonsController(
        ref.watch(comparerRecentRepositoryProvider),
      );
      return controller;
    });

class ComparerRecentComparisonsController
    extends StateNotifier<AsyncValue<List<ComparerRecentComparison>>> {
  ComparerRecentComparisonsController(this._repository)
    : super(const AsyncValue.loading()) {
    unawaited(_load());
  }

  final ComparerRecentRepository _repository;

  Future<void> _load() async {
    try {
      state = AsyncValue.data(await _repository.load());
    } catch (error, stackTrace) {
      state = AsyncValue.error(error, stackTrace);
    }
  }

  Future<void> add(ComparerRecentComparison comparison) async {
    final current = state.asData?.value ?? await _repository.load();
    final next = [
      comparison,
      ...current.where(
        (existing) =>
            existing.left.toHistoryJson().toString() !=
                comparison.left.toHistoryJson().toString() ||
            existing.right.toHistoryJson().toString() !=
                comparison.right.toHistoryJson().toString(),
      ),
    ].take(20).toList(growable: false);
    await _repository.save(next);
    state = AsyncValue.data(next);
  }

  Future<void> removeAt(int index) async {
    final current = state.asData?.value ?? await _repository.load();
    if (index < 0 || index >= current.length) return;
    final next = [...current]..removeAt(index);
    await _repository.save(next);
    state = AsyncValue.data(next);
  }
}
