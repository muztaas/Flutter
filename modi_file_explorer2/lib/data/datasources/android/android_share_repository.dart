import 'package:flutter/services.dart';

import '../../../domain/repositories/share_repository.dart';

class AndroidShareRepository implements ShareRepository {
  static const _channel = MethodChannel('modi_file_explorer2/share');

  @override
  Future<void> shareFiles(List<String> paths) {
    return _channel.invokeMethod<void>('shareFiles', {'paths': paths});
  }
}
