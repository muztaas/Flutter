import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/datasources/android/android_share_repository.dart';
import '../../domain/repositories/share_repository.dart';

final shareRepositoryProvider = Provider<ShareRepository>(
  (ref) => AndroidShareRepository(),
);
