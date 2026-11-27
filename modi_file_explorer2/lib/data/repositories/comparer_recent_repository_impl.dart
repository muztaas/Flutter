import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/entities/comparer_source.dart';

abstract class ComparerRecentRepository {
  Future<List<ComparerRecentComparison>> load();

  Future<void> save(List<ComparerRecentComparison> comparisons);
}

class SharedPreferencesComparerRecentRepository
    implements ComparerRecentRepository {
  static const _key = 'comparer.recent';

  @override
  Future<List<ComparerRecentComparison>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final encoded = preferences.getString(_key);
    if (encoded == null) return const [];
    final decoded = jsonDecode(encoded);
    if (decoded is! List) {
      throw const FormatException('Comparer history is not a list');
    }
    return decoded
        .map(ComparerRecentComparison.fromJson)
        .whereType<ComparerRecentComparison>()
        .take(20)
        .toList(growable: false);
  }

  @override
  Future<void> save(List<ComparerRecentComparison> comparisons) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      _key,
      jsonEncode(comparisons.take(20).map((comparison) => comparison.toJson()).toList()),
    );
  }
}
