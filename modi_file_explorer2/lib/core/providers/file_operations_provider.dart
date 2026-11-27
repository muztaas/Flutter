import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/datasources/android/android_file_operations_repository.dart';
import '../../domain/repositories/file_operations_repository.dart';

final fileOperationsRepositoryProvider = Provider<FileOperationsRepository>(
  (ref) => AndroidFileOperationsRepository(),
);
