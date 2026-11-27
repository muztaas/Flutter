import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/providers/search_provider.dart';
import '../../core/providers/share_provider.dart';
import '../../core/providers/storage_providers.dart';
import '../../core/filesystem/file_change_notifier.dart';
import '../../core/filesystem/filesystem_cache.dart';
import '../../core/filesystem/refresh_coordinator.dart';
import '../../core/providers/open_with_providers.dart';
import '../../core/providers/default_file_apps_provider.dart';
import '../../core/providers/file_type_categories_provider.dart';
import '../../core/providers/file_content_provider.dart';
import '../../core/providers/quick_access_provider.dart';
import '../../core/providers/sort_rules_provider.dart';
import '../../core/constants/branding.dart';
import '../../core/constants/selection_long_press_delay.dart';
import '../../core/tabs/tabs_manager.dart';
import '../../domain/entities/comparer_source.dart';
import '../../core/utils/format_bytes.dart';
import '../../core/utils/display_file_name.dart';
import '../../core/utils/font_scaled_spacing.dart';
import '../../core/utils/time_format.dart';
import '../../core/utils/file_name_comparator.dart';
import '../../domain/entities/default_file_app.dart';
import '../../domain/entities/detected_file_content.dart';
import '../../domain/entities/file_type_category.dart';
import '../../domain/entities/quick_access_item.dart';
import '../../domain/entities/search_scope.dart';
import '../../domain/entities/storage_device.dart';
import '../../domain/entities/sort_rule.dart';
import '../../domain/entities/open_with_app.dart';
import '../../domain/entities/video_player_item.dart';
import '../../domain/entities/audio_play_mode.dart';
import '../../domain/utils/shared_storage_scan_scope.dart';
import '../../domain/utils/file_visibility.dart';
import '../../domain/usecases/resolve_effective_sort_rule.dart';
import '../image_viewer/image_file_preview.dart';
import '../common/file_type_icon.dart';
import '../common/open_with_label.dart' as open_with_label;
import '../common/marquee_text.dart';
import '../common/open_with_app_option.dart';
import '../common/name_entry_dialog.dart';
import '../common/open_video_file.dart';
import '../common/open_pdf_file.dart';
import '../common/open_pptx_file.dart';
import '../common/open_docx_file.dart';
import '../common/open_audio_file.dart';
import '../archive/archive_manager_page.dart';
import '../archive/archive_compression_dialog.dart';
import '../common/search_action_button.dart';
import '../common/storage_entry_row.dart';
import '../common/content_sized_menu.dart';
import '../common/open_spreadsheet_file.dart';

enum _CopyPanelStep {
  standard,
  chooseNonConflicting,
  chooseConflictScope,
  resolveConflict,
  chooseRename,
  chooseApplyAllRenameTarget,
  chooseApplyAllRenameMethod,
  chooseApplyAllSeriesStyle,
  cancelChoice,
}

Future<bool> _isEntityAvailable(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.notFound) return true;
    FileChangeNotifier.instance.reportMissing(path);
    return false;
  } on FileSystemException {
    return true;
  }
}

enum _CopyConflictMode { single, applyAll, separate }

enum _CopyCancelMode { initial, uniform, separate }

enum _CopyConflictAction { replace, renameExisting, renameNew }

enum _ApplyAllSeriesStyle { keepItemNames, useNewBaseName }

enum _BatchRenameOrder { selection, currentSort }

enum _BatchRenameScope { nameOnly, nameAndExtension }

enum _BatchCollisionChoice { overwrite, rename, skip, cancel, resolveOneByOne }

enum _DocumentMismatchChoice { cancel, openDetected, continueAsDocument }

class _OpenWithSelection {
  const _OpenWithSelection({
    required this.saveAsDefault,
    this.app,
    this.isTextEditor = false,
    this.isImageViewer = false,
    this.isArchiveManager = false,
    this.isAudioPlayer = false,
  });

  final OpenWithApp? app;
  final bool isTextEditor;
  final bool isImageViewer;
  final bool isArchiveManager;
  final bool isAudioPlayer;
  final bool saveAsDefault;
}

Widget _builtInAppIcon() =>
    Image.asset(Branding.logoPng, width: 32, height: 32, fit: BoxFit.contain);

String _genericMimeType(String category) => switch (category) {
  'Image' => 'image/*',
  'Audio' => 'audio/*',
  'Video' => 'video/*',
  'Text' => 'text/plain',
  'Documents' => 'application/*',
  'Archives' => 'application/x-archive',
  _ => 'application/octet-stream',
};

String _categoryDescription(String category) => switch (category) {
  'Image' => 'an image',
  'Audio' => 'audio',
  'Video' => 'video',
  'Text' => 'text',
  'Documents' => 'a document',
  'Archives' => 'an archive',
  _ => category,
};

const _officeMimeTypes = <String, String>{
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
      'Word',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet': 'Excel',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation':
      'PowerPoint',
  'application/msword': 'Word (legacy)',
  'application/vnd.ms-excel': 'Excel (legacy)',
  'application/vnd.ms-powerpoint': 'PowerPoint (legacy)',
};

class _BatchRenameEntry {
  _BatchRenameEntry({
    required this.source,
    required this.oldName,
    required this.targetName,
  });

  final FileSystemEntity source;
  final String oldName;
  String targetName;
  bool overwrite = false;
  bool skipped = false;
}

class _BatchRenameCollision {
  const _BatchRenameCollision({
    required this.entry,
    required this.occupantName,
    this.isDuplicatePlan = false,
  });

  final _BatchRenameEntry entry;
  final String occupantName;
  final bool isDuplicatePlan;
}

class _BatchRenameResult {
  const _BatchRenameResult({
    required this.entry,
    required this.status,
    this.error,
  });

  final _BatchRenameEntry entry;
  final String status;
  final String? error;
}

class _PendingCategoryRefresh {
  _PendingCategoryRefresh({
    required this.rootPath,
    required this.diff,
    required this.completer,
  });

  final String rootPath;
  final Map<String, Object?> diff;
  final Completer<void> completer;
}

class _PendingFolderRefresh {
  _PendingFolderRefresh({
    required this.path,
    required this.diff,
    required this.completer,
  });

  final String path;
  final Map<String, Object?> diff;
  final Completer<void> completer;
}

class StorageTabLocation {
  const StorageTabLocation({
    required this.path,
    required this.driveId,
    required this.driveRoot,
  });

  final String path;
  final String driveId;
  final String driveRoot;
}

class _ListScrollRestore {
  const _ListScrollRestore({this.itemPath, required this.fallbackOffset});

  final String? itemPath;
  final double fallbackOffset;
}

class _CopyConflict {
  const _CopyConflict({required this.source, required this.targetPath});

  final FileSystemEntity source;
  final String targetPath;
}

class _CopyPanelSnapshot {
  const _CopyPanelSnapshot({
    required this.step,
    required this.conflictIndex,
    required this.mode,
  });

  final _CopyPanelStep step;
  final int conflictIndex;
  final _CopyConflictMode mode;
}

class StorageCopySession {
  StorageCopySession({this.onChanged});

  final VoidCallback? onChanged;
  List<FileSystemEntity> _sources = const [];
  bool _isCut = false;
  bool _isPasting = false;
  bool _includeNonConflicting = true;
  Object? _pasteOwner;
  Set<String> _sourceDirectories = {};
  Directory? _destination;
  List<FileSystemEntity> _nonConflicting = const [];
  List<_CopyConflict> _conflicts = [];
  int _conflictIndex = 0;
  int _pastedCount = 0;
  final List<FileSystemEntity> _failedSources = [];
  _CopyPanelStep _step = _CopyPanelStep.standard;
  final List<_CopyPanelSnapshot> _panelHistory = [];
  _CopyConflictMode _mode = _CopyConflictMode.single;
  _CopyConflictAction? _applyAllRenameAction;
  bool _applyAllRenameSeries = false;
  _ApplyAllSeriesStyle? _applyAllSeriesStyle;
  bool _startedWithMultipleConflicts = false;
  _CopyCancelMode _cancelMode = _CopyCancelMode.initial;

  List<FileSystemEntity> get sources => _sources;
  bool get isCut => _isCut;
  bool get isPasting => _isPasting;
  bool isPanelVisibleFor(Object? owner) =>
      _step == _CopyPanelStep.cancelChoice ||
      _pasteOwner == null ||
      identical(_pasteOwner, owner);
  Directory? get destination => _destination;
  List<FileSystemEntity> get nonConflicting => _nonConflicting;
  List<_CopyConflict> get conflicts => _conflicts;
  int get conflictIndex => _conflictIndex;
  int get pastedCount => _pastedCount;
  List<FileSystemEntity> get failedSources => _failedSources;
  _CopyPanelStep get step => _step;
  _CopyConflictMode get mode => _mode;
  _CopyConflictAction? get applyAllRenameAction => _applyAllRenameAction;
  bool get startedWithMultipleConflicts => _startedWithMultipleConflicts;
  _CopyCancelMode get cancelMode => _cancelMode;
  _CopyConflict? get currentConflict =>
      _conflictIndex < _conflicts.length ? _conflicts[_conflictIndex] : null;
  double get panelHeight => switch (_step) {
    _CopyPanelStep.standard => 72,
    _CopyPanelStep.chooseConflictScope ||
    _CopyPanelStep.chooseNonConflicting => 128,
    _CopyPanelStep.resolveConflict ||
    _CopyPanelStep.chooseRename ||
    _CopyPanelStep.chooseApplyAllRenameTarget ||
    _CopyPanelStep.chooseApplyAllRenameMethod ||
    _CopyPanelStep.chooseApplyAllSeriesStyle ||
    _CopyPanelStep.cancelChoice => 108,
  };

  void notifyChanged() => onChanged?.call();

  void setSources(List<FileSystemEntity> sources, {bool cut = false}) {
    _sources = List.unmodifiable(sources);
    _isCut = cut;
    _includeNonConflicting = true;
    _pasteOwner = null;
    _sourceDirectories = {
      for (final source in sources) Directory(source.path).parent.path,
    };
    _destination = null;
    _nonConflicting = const [];
    _conflicts = const [];
    _conflictIndex = 0;
    _pastedCount = 0;
    _failedSources.clear();
    _panelHistory.clear();
    _step = _CopyPanelStep.standard;
    _isPasting = false;
    _mode = _CopyConflictMode.single;
    _applyAllRenameAction = null;
    _applyAllRenameSeries = false;
    _applyAllSeriesStyle = null;
    _startedWithMultipleConflicts = false;
    onChanged?.call();
  }

  void setStep(_CopyPanelStep step) {
    _step = step;
    onChanged?.call();
  }

  void includeNonConflicting(bool include) {
    _includeNonConflicting = include;
    onChanged?.call();
  }

  void setPasteOwner(Object? owner) {
    _pasteOwner = owner;
    onChanged?.call();
  }

  void setPastedCount(int count) {
    _pastedCount = count;
  }

  void setConflicts({
    required Directory destination,
    required List<FileSystemEntity> nonConflicting,
    required List<_CopyConflict> conflicts,
  }) {
    _destination = destination;
    _nonConflicting = List.unmodifiable(nonConflicting);
    _conflicts = List.of(conflicts);
    _conflictIndex = 0;
    _pastedCount = 0;
    _failedSources.clear();
    _isPasting = false;
    _includeNonConflicting = true;
    _panelHistory.clear();
    _startedWithMultipleConflicts = conflicts.length > 1;
    _applyAllRenameAction = null;
    _applyAllRenameSeries = false;
    _applyAllSeriesStyle = null;
    _mode = conflicts.length <= 1
        ? _CopyConflictMode.single
        : _CopyConflictMode.separate;
    _step = conflicts.isNotEmpty && nonConflicting.isNotEmpty
        ? _CopyPanelStep.chooseNonConflicting
        : conflicts.length > 1
        ? _CopyPanelStep.chooseConflictScope
        : conflicts.isEmpty
        ? _CopyPanelStep.standard
        : _CopyPanelStep.resolveConflict;
    onChanged?.call();
  }

  void advanceConflict() {
    if (_conflictIndex < _conflicts.length) {
      final resolvedConflict = _conflicts.removeAt(_conflictIndex);
      final failed = _failedSources.any(
        (source) => source.path == resolvedConflict.source.path,
      );
      if (!failed) {
        _sources = List.unmodifiable(
          _sources
              .where((source) => source.path != resolvedConflict.source.path)
              .toList(),
        );
      }
    }
    _conflictIndex = 0;
    _panelHistory.clear();
    _step = _conflicts.isNotEmpty
        ? _CopyPanelStep.resolveConflict
        : _CopyPanelStep.standard;
    onChanged?.call();
  }

  void showScopeForRemainingConflicts() {
    _panelHistory.clear();
    _conflictIndex = 0;
    _step = _CopyPanelStep.chooseConflictScope;
    onChanged?.call();
  }

  void addFailedSource(FileSystemEntity source) {
    _failedSources.add(source);
  }

  void markSourceCompleted(FileSystemEntity source) {
    _sources = List.unmodifiable(
      _sources.where((item) => item.path != source.path),
    );
    _nonConflicting = List.unmodifiable(
      _nonConflicting.where((item) => item.path != source.path),
    );
    onChanged?.call();
  }

  void setCancelMode(_CopyCancelMode mode) {
    _cancelMode = mode;
    navigateTo(_CopyPanelStep.cancelChoice);
  }

  void navigateTo(_CopyPanelStep step) {
    _panelHistory.add(
      _CopyPanelSnapshot(
        step: _step,
        conflictIndex: _conflictIndex,
        mode: _mode,
      ),
    );
    _step = step;
    onChanged?.call();
  }

  bool goBack() {
    if (_panelHistory.isNotEmpty) {
      final previous = _panelHistory.removeLast();
      _step = previous.step;
      _conflictIndex = previous.conflictIndex;
      _mode = previous.mode;
    } else if (_step != _CopyPanelStep.standard) {
      _step = _CopyPanelStep.standard;
    } else {
      return false;
    }
    onChanged?.call();
    return true;
  }

  void finishPaste({bool retainFailures = true}) {
    final failures = retainFailures
        ? List<FileSystemEntity>.of(_failedSources)
        : <FileSystemEntity>[];
    _destination = null;
    _nonConflicting = const [];
    _conflicts = const [];
    _conflictIndex = 0;
    _pastedCount = 0;
    _failedSources.clear();
    _panelHistory.clear();
    _step = _CopyPanelStep.standard;
    _isPasting = false;
    _startedWithMultipleConflicts = false;
    _applyAllRenameAction = null;
    _applyAllRenameSeries = false;
    _applyAllSeriesStyle = null;
    _sources = List.unmodifiable(failures);
    if (failures.isEmpty) {
      _pasteOwner = null;
      _sourceDirectories = {};
    }
    if (failures.isEmpty) _isCut = false;
    onChanged?.call();
  }

  void clear() => finishPaste(retainFailures: false);

  void setPasting(bool isPasting) {
    _isPasting = isPasting;
    onChanged?.call();
  }
}

class StorageTab extends ConsumerStatefulWidget {
  final String? initialPath;
  final String searchSessionId;
  final String? displayName;
  final bool imageOnly;
  final bool documentOnly;
  final bool audioOnly;
  final bool archiveOnly;
  final StorageCopySession? copySession;
  final Object? copySessionOwner;
  final ValueChanged<StorageTabLocation>? onPathChanged;
  final String? initialAnchorPath;
  final String? restoreRootPath;
  const StorageTab({
    super.key,
    this.initialPath,
    this.searchSessionId = 'standalone-storage',
    this.displayName,
    this.imageOnly = false,
    this.documentOnly = false,
    this.audioOnly = false,
    this.archiveOnly = false,
    this.copySession,
    this.copySessionOwner,
    this.onPathChanged,
    this.initialAnchorPath,
    this.restoreRootPath,
  });

  @override
  StorageTabState createState() => StorageTabState();
}

class StorageTabState extends ConsumerState<StorageTab>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  static const _folderCacheFallbackDelay = Duration(seconds: 5);
  static const _currentFolderQuickCheckInterval = Duration(seconds: 5);
  static const _currentFolderFingerprintEntryLimit = 200;
  static const _largeFolderSafetyRefreshInterval = Duration(minutes: 1);
  static const _imageSortPreferenceKey = 'images.sort';
  static const _categoryDirectoryCacheVersion = 4;
  static const _maximumCachedCategoryFoldersPerType = 2048;
  static const _maximumCachedCategoryItems = 40000;
  static const _automaticCategoryRefreshInterval = Duration(minutes: 2);
  static final Set<StorageTabState> _mountedStorageTabs = {};
  static final Map<String, DateTime> _lastAutomaticCategoryRefresh = {};

  // Cache listings for this app session.  Keeping the cache by path means a
  // tab can be revisited without causing another filesystem read.
  static final LinkedHashMap<String, List<FileSystemEntity>> _directoryCache =
      LinkedHashMap();
  static final LinkedHashMap<String, bool> _subfolderCache = LinkedHashMap();
  static final LinkedHashMap<String, Future<FileStat>> _statCache =
      LinkedHashMap();
  static final LinkedHashMap<String, Future<int>> _itemCountCache =
      LinkedHashMap();
  static final LinkedHashMap<String, bool> _imageContentCache = LinkedHashMap();
  static final Map<String, Future<void>> _fileChangeRefreshes = {};
  static final LinkedHashMap<String, Map<String, Map<String, Object?>>>
  _folderSnapshots = LinkedHashMap();
  static final LinkedHashMap<String, Map<String, List<Map<String, Object?>>>>
  _categoryScanSnapshots = LinkedHashMap();

  static void _putBounded<K, V>(
    LinkedHashMap<K, V> cache,
    K key,
    V value,
    int maximumEntries,
  ) {
    cache.remove(key);
    cache[key] = value;
    if (identical(cache, _directoryCache)) {
      _trimDirectoryCache();
    } else {
      while (cache.length > maximumEntries) {
        cache.remove(cache.keys.first);
      }
    }
    if (identical(cache, _folderSnapshots)) {
      int snapshotEntryCount() => cache.values.fold<int>(
        0,
        (total, value) => total + (value as Map).length,
      );
      while (cache.isNotEmpty && snapshotEntryCount() > 20000) {
        cache.remove(cache.keys.first);
      }
    }
    if (identical(cache, _categoryScanSnapshots)) {
      int directoryCount() => cache.values.fold<int>(
        0,
        (total, value) => total + (value as Map).length,
      );
      while (cache.isNotEmpty && directoryCount() > 20000) {
        cache.remove(cache.keys.first);
      }
    }
  }

  static void _trimDirectoryCache() {
    String? categoryPrefix(String key) {
      for (final prefix in const [
        'imageStorage:',
        'documentStorage:',
        'audioStorage:',
        'archiveStorage:',
      ]) {
        if (key.startsWith(prefix)) return prefix;
      }
      return null;
    }

    int categoryFolderCount(String prefix) =>
        _directoryCache.keys.where((key) => key.startsWith(prefix)).length;
    int regularFolderCount() =>
        _directoryCache.keys.where((key) => categoryPrefix(key) == null).length;
    int cachedItemCount() => _directoryCache.values.fold<int>(
      0,
      (total, entries) => total + entries.length,
    );

    for (final prefix in const [
      'imageStorage:',
      'documentStorage:',
      'audioStorage:',
      'archiveStorage:',
    ]) {
      while (categoryFolderCount(prefix) >
          _maximumCachedCategoryFoldersPerType) {
        final oldestKey = _directoryCache.keys.firstWhere(
          (key) => key.startsWith(prefix),
        );
        _directoryCache.remove(oldestKey);
      }
    }
    while (regularFolderCount() > 128 ||
        cachedItemCount() > _maximumCachedCategoryItems) {
      if (_directoryCache.isEmpty) break;
      _directoryCache.remove(_directoryCache.keys.first);
    }
  }

  final Map<String, GlobalKey> _itemKeys = {};
  Directory? _dir;
  List<StorageDevice> _categoryDrives = const [];
  List<StorageDevice> _allCategoryDrives = const [];
  bool _showCategoryDrivePicker = false;
  bool _categoryDriveSelected = false;
  String? _categoryInitialPath;
  String? _anchorPath;
  List<String> _storageRootPaths = const [];
  Map<String, String> _storageIdsByRoot = const {};
  Map<String, String> _storageNamesByRoot = const {};
  List<FileSystemEntity> _items = [];
  bool _isListScrolling = false;
  int _activePointerCount = 0;
  bool _isRefreshing = false;
  bool _currentFolderQuickCheckInProgress = false;
  String? _quickCheckPath;
  int? _quickCheckDirectoryModified;
  DateTime? _lastLargeFolderSafetyRefresh;
  final ValueNotifier<bool> _refreshingNotifier = ValueNotifier(false);
  final ValueNotifier<int> _itemsRevision = ValueNotifier(0);
  ({Directory directory, List<FileSystemEntity> items})? _pendingScanResult;
  _PendingFolderRefresh? _pendingFolderRefresh;
  final List<_PendingFolderRefresh> _queuedFolderRefreshes = [];
  Timer? _folderRefreshApplyTimer;
  Timer? _currentFolderQuickCheckTimer;
  _PendingCategoryRefresh? _pendingCategoryRefresh;
  Timer? _categoryRefreshApplyTimer;
  final Object _refreshOwner = Object();
  int _navigationRequestId = 0;
  final ScrollController _listScrollController = ScrollController();
  final ScrollController _batchRenamePreviewController = ScrollController();
  final ScrollController _batchRenameCollisionController = ScrollController();
  final ScrollController _batchRenameResultsController = ScrollController();
  final Map<String, double> _lastKnownScrollOffsets = {};
  late final StreamSubscription<FileChangeEvent> _fileChangeSubscription;
  final List<FileChange> _pendingFileChanges = [];
  bool _applyingFileChanges = false;
  final List<FileChange> _pasteChanges = [];
  _ListScrollRestore? _pendingScrollRestore;
  String? _topScrollResetPath;
  int _gridColumnCount = 1;
  bool _selectionMode = false;
  bool _showBreadcrumbPath = false;
  final List<String> _breadcrumbReturnPaths = [];
  final Set<String> _selected = {};
  late final StorageCopySession _copySession;
  String _sortBy = 'Name';
  bool _sortAscending = true;
  final GlobalKey _menuKey = GlobalKey();

  List<FileSystemEntity> get _displayItems => _items;

  static Future<void> refreshMountedDirectories(
    Iterable<String> directoryPaths,
  ) async {
    FileChangeNotifier.instance.publish(
      directoryPaths.map(FileChange.refreshFolder),
    );
  }

  static Future<void> refreshMountedTabSession(String sessionId) async {
    final tab = _mountedStorageTabs
        .where((candidate) => candidate.widget.searchSessionId == sessionId)
        .firstOrNull;
    if (tab == null) return;
    await tab._refreshCurrentFolderInBackground();
  }

  Timer? _pressTimer;
  bool _longPressTriggered = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TabsManager.instance.addListener(_onTabsChanged);
    _mountedStorageTabs.add(this);
    _listScrollController.addListener(_rememberScrollOffset);
    _copySession = widget.copySession ?? StorageCopySession();
    _fileChangeSubscription = FileChangeNotifier.instance.changes.listen(
      _onFileChangeEvent,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _copySession.notifyChanged();
    });
    _prepareAndLoadRoot(widget.initialPath);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleCurrentFolderQuickCheck();
    } else {
      _currentFolderQuickCheckTimer?.cancel();
      _currentFolderQuickCheckTimer = null;
    }
  }

  void _onTabsChanged() {
    _scheduleCurrentFolderQuickCheck();
  }

  bool get _isSelectedStorageTab {
    final tabs = TabsManager.instance.tabs;
    final selectedIndex = TabsManager.instance.selectedIndex;
    return selectedIndex >= 0 &&
        selectedIndex < tabs.length &&
        tabs[selectedIndex].sessionId == widget.searchSessionId;
  }

  void _scheduleCurrentFolderQuickCheck() {
    _currentFolderQuickCheckTimer?.cancel();
    _currentFolderQuickCheckTimer = null;
    if (!mounted ||
        _isCategoryTab ||
        _dir == null ||
        !_isSelectedStorageTab ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _quickCheckPath = _normalizedPath(_dir!.path);
    _quickCheckDirectoryModified = null;
    _lastLargeFolderSafetyRefresh = DateTime.now();
    _currentFolderQuickCheckTimer = Timer.periodic(
      _currentFolderQuickCheckInterval,
      (_) => unawaited(_checkCurrentFolderForChanges()),
    );
  }

  Future<void> _checkCurrentFolderForChanges() async {
    final directory = _dir;
    if (!mounted ||
        directory == null ||
        !_isSelectedStorageTab ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        _currentFolderQuickCheckInProgress ||
        _isRefreshing ||
        _pendingFolderRefresh != null ||
        _queuedFolderRefreshes.isNotEmpty) {
      return;
    }

    final path = directory.path;
    final normalizedPath = _normalizedPath(path);
    if (_quickCheckPath != normalizedPath) {
      _quickCheckPath = normalizedPath;
      _quickCheckDirectoryModified = null;
      _lastLargeFolderSafetyRefresh = DateTime.now();
    }

    _currentFolderQuickCheckInProgress = true;
    try {
      final oldSnapshot =
          _folderSnapshots[_directoryCacheKey(path)] ??
          const <String, Map<String, Object?>>{};
      final result = await compute<Map<String, Object?>, Map<String, Object?>>(
        _quickCheckFolderListing,
        {
          'path': path,
          'oldEntries': oldSnapshot,
          'previousDirectoryModified': _quickCheckDirectoryModified,
          'fingerprintEntryLimit': _currentFolderFingerprintEntryLimit,
        },
      );
      if (!mounted ||
          _normalizedPath(_dir?.path ?? '') != normalizedPath ||
          !_isSelectedStorageTab) {
        return;
      }

      final directoryModified = result['directoryModified'] as int?;
      if (directoryModified != null) {
        _quickCheckDirectoryModified = directoryModified;
      }
      final changed = result['changed'] == true;
      final isLargeFolder = result['isLargeFolder'] == true;
      final now = DateTime.now();
      final needsSafetyRefresh =
          isLargeFolder &&
          _lastLargeFolderSafetyRefresh != null &&
          now.difference(_lastLargeFolderSafetyRefresh!) >=
              _largeFolderSafetyRefreshInterval;
      if (!changed && !needsSafetyRefresh) return;

      _lastLargeFolderSafetyRefresh = now;
      await _runFolderRefresh(path, RefreshPriority.visiblePage);
    } on RefreshCancelled {
      // The next foreground check can retry work cancelled with its tab.
    } catch (error) {
      debugPrint('Could not check current folder "$path" for changes: $error');
    } finally {
      _currentFolderQuickCheckInProgress = false;
    }
  }

  Future<void> _prepareAndLoadRoot(String? path) async {
    if (Platform.isAndroid) {
      final sdkVersion = (await DeviceInfoPlugin().androidInfo).version.sdkInt;
      final bool hasStorageAccess;
      if (sdkVersion >= 30) {
        hasStorageAccess =
            (await Permission.manageExternalStorage.request()).isGranted;
      } else {
        final permission = await Permission.storage.request();
        hasStorageAccess = permission.isGranted || permission.isLimited;
      }
      if (!hasStorageAccess) {
        await FilesystemCache.instance.clear();
      }
    }
    try {
      await ref.read(sortRulesProvider.notifier).ready;
    } catch (_) {}
    if (widget.imageOnly ||
        widget.documentOnly ||
        widget.audioOnly ||
        widget.archiveOnly) {
      try {
        await ref.read(fileTypeCategoriesProvider.notifier).ready;
      } catch (_) {}
    }
    if (widget.imageOnly) {
      try {
        final preferences = await SharedPreferences.getInstance();
        final savedSort = preferences.getString(_imageSortPreferenceKey);
        if (savedSort != null) {
          final parts = savedSort.split('|');
          if (parts.length == 2 &&
              const {'Name', 'Date modified', 'Size'}.contains(parts[0]) &&
              const {'ascending', 'descending'}.contains(parts[1])) {
            _sortBy = parts[0];
            _sortAscending = parts[1] == 'ascending';
          } else {
            _message('Saved Images sorting is invalid');
          }
        }
      } catch (error) {
        if (mounted) _message('Could not load saved Images sorting: $error');
      }
    }
    try {
      final devices = await ref
          .read(storageRepositoryProvider)
          .listStorageDevices();
      await FilesystemCache.instance.removeVolumesNotPresent(
        devices.map((device) => device.id).toSet(),
      );
      _allCategoryDrives = devices;
      _categoryDrives = devices;
      _storageRootPaths = devices.map((device) => device.path).toList();
      _storageIdsByRoot = {
        for (final device in devices) normalizeSortPath(device.path): device.id,
      };
      _storageNamesByRoot = {
        for (final device in devices)
          normalizeSortPath(device.path): device.name,
      };
      _categoryInitialPath =
          widget.restoreRootPath ??
          path ??
          devices.where((device) => device.id == 'internal').firstOrNull?.path;
      final settings = ref.read(appSettingsProvider);
      final atCategoryRoot =
          _isCategoryTab &&
          path != null &&
          _normalizedPath(path) == _normalizedPath(_categoryInitialPath ?? '');
      if (atCategoryRoot && settings.includeOtherDrivesInCategoryPages) {
        _categoryDrives = await _categoryDrivesWithFiles(devices);
        if (_categoryDrives.length == 1) {
          path = _categoryDrives.single.path;
          _anchorPath = path;
        } else if (_categoryDrives.length > 1) {
          _showCategoryDrivePicker = true;
        }
      }
      try {
        await ref
            .read(sortRulesProvider.notifier)
            .migrateDriveIds(_storageIdsByRoot);
      } catch (error) {
        if (mounted) {
          _message('Could not migrate storage sorting rules: $error');
        }
      }
    } catch (_) {}
    if (!mounted) return;
    _loadRoot(path);
  }

  bool get _isCategoryTab =>
      widget.imageOnly ||
      widget.documentOnly ||
      widget.audioOnly ||
      widget.archiveOnly;

  Future<List<StorageDevice>> _categoryDrivesWithFiles(
    List<StorageDevice> devices,
  ) async {
    final matchingDrives = <StorageDevice>[];
    for (final device in devices) {
      try {
        if (await _buildCategoryDirectoryCache(
          Directory(device.path),
          forceRefresh: false,
        )) {
          matchingDrives.add(device);
        }
      } on FileSystemException catch (error) {
        debugPrint('Could not check category files on ${device.name}: $error');
      }
    }
    return matchingDrives;
  }

  Future<void> _refreshCategoryDriveOptions(List<StorageDevice> devices) async {
    _allCategoryDrives = devices;
    final settings = ref.read(appSettingsProvider);
    final matchingDrives = settings.includeOtherDrivesInCategoryPages
        ? await _categoryDrivesWithFiles(devices)
        : devices;
    if (!mounted) return;
    final initialPath = _categoryInitialPath;
    final atInitialRoot =
        initialPath != null &&
        _dir != null &&
        _normalizedPath(_dir!.path) == _normalizedPath(initialPath);
    if (!settings.includeOtherDrivesInCategoryPages) {
      _categoryDrives = devices;
      if (_showCategoryDrivePicker || _categoryDriveSelected) {
        _categoryDriveSelected = false;
        _showCategoryDrivePicker = false;
        if (initialPath != null) {
          _anchorPath = initialPath;
          unawaited(_loadRoot(initialPath, forceRefresh: true));
        }
      } else {
        setState(() {});
      }
      return;
    }

    _categoryDrives = matchingDrives;
    if (atInitialRoot || _showCategoryDrivePicker) {
      if (matchingDrives.length == 1) {
        _categoryDriveSelected = false;
        _showCategoryDrivePicker = false;
        _anchorPath = matchingDrives.single.path;
        unawaited(_loadRoot(matchingDrives.single.path, forceRefresh: true));
      } else {
        _categoryDriveSelected = false;
        _showCategoryDrivePicker = matchingDrives.length > 1;
        setState(() {});
        if (matchingDrives.isEmpty && initialPath != null && atInitialRoot) {
          unawaited(_loadRoot(initialPath, forceRefresh: true));
        }
      }
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    TabsManager.instance.removeListener(_onTabsChanged);
    _mountedStorageTabs.remove(this);
    unawaited(_fileChangeSubscription.cancel());
    _categoryRefreshApplyTimer?.cancel();
    _folderRefreshApplyTimer?.cancel();
    _currentFolderQuickCheckTimer?.cancel();
    RefreshCoordinator.instance.cancelOwner(_refreshOwner);
    final pendingFolderRefresh = _pendingFolderRefresh;
    if (pendingFolderRefresh != null &&
        !pendingFolderRefresh.completer.isCompleted) {
      pendingFolderRefresh.completer.complete();
    }
    for (final pending in _queuedFolderRefreshes) {
      if (!pending.completer.isCompleted) pending.completer.complete();
    }
    _queuedFolderRefreshes.clear();
    final pendingRefresh = _pendingCategoryRefresh;
    if (pendingRefresh != null && !pendingRefresh.completer.isCompleted) {
      pendingRefresh.completer.complete();
    }
    _pressTimer?.cancel();
    _pressTimer = null;
    _listScrollController
      ..removeListener(_rememberScrollOffset)
      ..dispose();
    _batchRenamePreviewController.dispose();
    _batchRenameCollisionController.dispose();
    _batchRenameResultsController.dispose();
    _refreshingNotifier.dispose();
    _itemsRevision.dispose();
    super.dispose();
  }

  void _rememberScrollOffset() {
    final currentPath = _dir?.path;
    if (currentPath == null || !_listScrollController.hasClients) return;
    _lastKnownScrollOffsets[_normalizedPath(currentPath)] =
        _listScrollController.offset;
  }

  void _beginScrollRestore(_ListScrollRestore restore) {
    _pendingScrollRestore = restore;
    setState(() {});
  }

  void _beginTopScrollReset(String path) {
    _topScrollResetPath = _normalizedPath(path);
  }

  void _applyTopScrollReset(String path) {
    if (_topScrollResetPath != _normalizedPath(path)) return;
    _topScrollResetPath = null;
    _pendingScrollRestore = const _ListScrollRestore(
      itemPath: null,
      fallbackOffset: 0,
    );
  }

  void _scheduleScrollRestoreAfterLayout() {
    final restore = _pendingScrollRestore;
    if (restore == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(_pendingScrollRestore, restore)) return;
      if (!_listScrollController.hasClients) {
        _pendingScrollRestore = null;
        setState(() {});
        return;
      }

      var requestedOffset = restore.fallbackOffset;
      final itemPath = restore.itemPath;
      GlobalKey? targetKey;
      if (itemPath != null) {
        final targetIndex = _items.indexWhere(
          (item) => _normalizedPath(item.path) == _normalizedPath(itemPath),
        );
        if (targetIndex >= 0) {
          targetKey = _itemKeys.putIfAbsent(itemPath, GlobalKey.new);
          final settings = ref.read(appSettingsProvider);
          final spacingScale = fontScaledSpacing(context, 1);
          if (settings.defaultViewMode == 'grid') {
            requestedOffset =
                8 +
                (targetIndex ~/ _gridColumnCount) * ((70.4 + 8) * spacingScale);
          } else {
            requestedOffset =
                targetIndex *
                (_detailsEnabled(settings) ? 56 : 44) *
                spacingScale;
          }
        }
      }

      final position = _listScrollController.position;
      final clampedOffset = requestedOffset
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      _listScrollController.jumpTo(clampedOffset);
      unawaited(_correctScrollRestore(restore, targetKey));
    });
  }

  Future<void> _correctScrollRestore(
    _ListScrollRestore restore,
    GlobalKey? targetKey,
  ) async {
    for (var attempt = 0; attempt < 8; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !identical(_pendingScrollRestore, restore)) return;
      if (!_listScrollController.hasClients || targetKey == null) break;
      final targetObject = targetKey.currentContext?.findRenderObject();
      final viewportObject = _listScrollController
          .position
          .context
          .storageContext
          .findRenderObject();
      if (targetObject == null) continue;
      if (targetObject is! RenderBox ||
          viewportObject is! RenderBox ||
          !targetObject.hasSize ||
          !viewportObject.hasSize) {
        break;
      }
      final targetTop = targetObject.localToGlobal(Offset.zero).dy;
      final viewportTop = viewportObject.localToGlobal(Offset.zero).dy;
      final correction = targetTop - viewportTop;
      if (correction.abs() < 1) break;
      final position = _listScrollController.position;
      final nextOffset = (_listScrollController.offset + correction)
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if ((nextOffset - _listScrollController.offset).abs() < 1) break;
      _listScrollController.jumpTo(nextOffset);
    }
    if (!mounted || !identical(_pendingScrollRestore, restore)) return;
    _rememberScrollOffset();
    _pendingScrollRestore = null;
    setState(() {});
  }

  Future<void> _applyCategoryRefreshToLiveLocation(String scanRootPath) async {
    if (!mounted) return;
    final navigationRequestId = _navigationRequestId;
    final currentPath = _dir?.path;
    if (currentPath == null) return;

    var displayPath = currentPath;
    var fellBackToParent = false;
    if (!await Directory(displayPath).exists()) {
      displayPath = await _nearestExistingPath(
        displayPath,
        _drivePathFor(scanRootPath),
      );
      fellBackToParent =
          _normalizedPath(displayPath) != _normalizedPath(currentPath);
    }
    if (!mounted || navigationRequestId != _navigationRequestId) return;

    while (!_directoryCache.containsKey(_directoryCacheKey(displayPath)) &&
        _normalizedPath(displayPath) !=
            _normalizedPath(_drivePathFor(scanRootPath))) {
      final parent = Directory(displayPath).parent.path;
      if (_normalizedPath(parent) == _normalizedPath(displayPath)) break;
      displayPath = parent;
      fellBackToParent = true;
    }

    final refreshedItems = List<FileSystemEntity>.of(
      _directoryCache[_directoryCacheKey(displayPath)] ?? const [],
    );
    _sortList(refreshedItems, _sortBy, _sortAscending);
    final refreshedDirectory = Directory(displayPath);
    if (!fellBackToParent &&
        _isListScrolling &&
        _dir != null &&
        _normalizedPath(_dir!.path) == _normalizedPath(currentPath)) {
      _pendingScanResult = (
        directory: refreshedDirectory,
        items: refreshedItems,
      );
      return;
    }

    if (fellBackToParent) {
      _beginTopScrollReset(displayPath);
      _message('This folder is no longer available. Showing its parent.');
    }
    _applyTopScrollReset(displayPath);
    setState(() {
      _dir = refreshedDirectory;
      _items = refreshedItems;
      _showCategoryDrivePicker =
          !_categoryDriveSelected &&
          ref.read(appSettingsProvider).includeOtherDrivesInCategoryPages &&
          _categoryDrives.length > 1 &&
          _normalizedPath(displayPath) ==
              _normalizedPath(_categoryInitialPath ?? '');
    });
    _reportCurrentLocation(displayPath);
    if (fellBackToParent) _scheduleScrollRestoreAfterLayout();
    _copySession.notifyChanged();
  }

  Future<void> _loadRoot(
    String? path, {
    bool forceRefresh = false,
    bool targetedChange = false,
    bool markCacheUsed = true,
    bool backgroundRefresh = false,
  }) async {
    final navigationTimer =
        kDebugMode &&
            !backgroundRefresh &&
            (_dir == null ||
                path == null ||
                _normalizedPath(path) != _normalizedPath(_dir!.path))
        ? (Stopwatch()..start())
        : null;
    final refreshOfCurrentPage =
        forceRefresh &&
        path != null &&
        _dir != null &&
        _normalizedPath(path) == _normalizedPath(_dir!.path);
    final navigationRequestId = refreshOfCurrentPage || backgroundRefresh
        ? _navigationRequestId
        : ++_navigationRequestId;
    final preserveCurrentResults =
        forceRefresh &&
        path != null &&
        _dir != null &&
        _normalizedPath(path) == _normalizedPath(_dir!.path);
    if (_isCategoryTab &&
        !refreshOfCurrentPage &&
        path != null &&
        _dir != null &&
        _normalizedPath(path) != _normalizedPath(_dir!.path)) {
      _pendingScanResult = null;
    }
    if (path != null && widget.restoreRootPath != null) {
      path = await _nearestExistingPath(path, widget.restoreRootPath!);
    }
    Directory dir;
    try {
      final sharedStorage = <Directory>[
        Directory('/storage/emulated/0'),
        Directory('/storage/self/primary'),
        Directory('/sdcard'),
      ];
      if (path != null && path.isNotEmpty) {
        dir = Directory(path);
      } else if (Platform.isAndroid) {
        // Directory.current is the app's sandbox on Android. Use the primary
        // shared volume only when no explicit storage path was provided.
        dir = sharedStorage.firstWhere(
          (candidate) => candidate.existsSync(),
          orElse: () => sharedStorage.first,
        );
      } else {
        dir = Directory.current;
      }
    } catch (_) {
      dir = Directory.current;
    }

    // set anchor path on first load so this tab won't navigate above it
    _anchorPath ??=
        widget.initialAnchorPath ?? widget.restoreRootPath ?? dir.path;
    if (!widget.imageOnly) _syncSortChoice(_currentRules(), dir.path);
    if (forceRefresh) _invalidateMetadataCache(dir.path);
    final cacheKey = _directoryCacheKey(dir.path);
    var cachedItems = _directoryCache.remove(cacheKey);
    if (cachedItems != null) _directoryCache[cacheKey] = cachedItems;
    if (_isCategoryTab && markCacheUsed) {
      unawaited(
        FilesystemCache.instance
            .markCategoryPageOpened(
              _categoryPersistentKey(_anchorPath ?? dir.path),
            )
            .catchError((Object error, StackTrace stackTrace) {
              debugPrint('Could not mark category cache as used: $error');
            }),
      );
    }

    final useDelayedFolderFallback =
        !_isCategoryTab &&
        !forceRefresh &&
        !targetedChange &&
        !backgroundRefresh;
    var cachedFallbackShown = false;
    var exactListingFinished = false;
    if (useDelayedFolderFallback) {
      unawaited(() async {
        await Future<void>.delayed(_folderCacheFallbackDelay);
        if (exactListingFinished) return;
        try {
          cachedFallbackShown = await _showCachedFolderFallback(
            directory: dir,
            cacheKey: cacheKey,
            cachedItems: cachedItems,
            navigationRequestId: navigationRequestId,
            navigationTimer: navigationTimer,
            isExactListingFinished: () => exactListingFinished,
          );
        } catch (error, stackTrace) {
          debugPrint(
            'Could not show folder fallback cache "${dir.path}": '
            '$error\n$stackTrace',
          );
        }
      }());
    }

    if (!forceRefresh && cachedItems != null && !useDelayedFolderFallback) {
      final items = List<FileSystemEntity>.of(cachedItems);
      _sortList(items, _sortBy, _sortAscending);
      _markFolderSnapshotVisibility(cacheKey, items);
      if (!mounted || navigationRequestId != _navigationRequestId) return;
      if (backgroundRefresh &&
          (_dir == null ||
              _normalizedPath(_dir!.path) != _normalizedPath(dir.path))) {
        return;
      }
      if (!backgroundRefresh) _applyTopScrollReset(dir.path);
      setState(() {
        _dir = dir;
        _items = items;
        _showCategoryDrivePicker =
            _isCategoryTab &&
            !_categoryDriveSelected &&
            ref.read(appSettingsProvider).includeOtherDrivesInCategoryPages &&
            _categoryDrives.length > 1 &&
            _normalizedPath(dir.path) ==
                _normalizedPath(_categoryInitialPath ?? '');
      });
      _scheduleCurrentFolderQuickCheck();
      _reportNavigationFrame(navigationTimer, dir.path);
      if (!backgroundRefresh) {
        _reportCurrentLocation(dir.path);
        _scheduleScrollRestoreAfterLayout();
      }
      _copySession.notifyChanged();
      if (!targetedChange && !_isCategoryTab) {
        unawaited(_refreshCachedFolder(dir.path));
      }
      if (_isCategoryTab && !targetedChange) {
        unawaited(_refreshCachedCategory(Directory(_anchorPath ?? dir.path)));
      }
      return;
    }

    var persistentCacheNeedsRefresh = false;
    if (!_isCategoryTab && !forceRefresh && !useDelayedFolderFallback) {
      final cachedFolder = await FilesystemCache.instance.loadFolder(
        _volumeIdForPath(dir.path),
        dir.path,
        markUsed: markCacheUsed,
      );
      if (cachedFolder != null) {
        _putBounded(_folderSnapshots, cacheKey, {
          for (final entry in cachedFolder.entries)
            entry.path: <String, Object?>{
              'path': entry.path,
              'isDirectory': entry.isDirectory,
              'size': entry.size,
              'modified': entry.modifiedMilliseconds,
            },
        }, 128);
        var directoryModified = cachedFolder.directoryModifiedMilliseconds;
        persistentCacheNeedsRefresh = !cachedFolder.isComplete;
        try {
          directoryModified =
              (await dir.stat()).modified.millisecondsSinceEpoch;
        } on FileSystemException {
          persistentCacheNeedsRefresh = true;
        }
        persistentCacheNeedsRefresh =
            persistentCacheNeedsRefresh ||
            cachedFolder.isStale ||
            directoryModified != cachedFolder.directoryModifiedMilliseconds;
        if (persistentCacheNeedsRefresh) {
          await FilesystemCache.instance.markFolderStale(
            cachedFolder.volumeId,
            cachedFolder.path,
          );
        }
        if (cachedItems == null && cachedFolder.isComplete) {
          final settings = ref.read(appSettingsProvider);
          final rawItems = cachedFolder.entries
              .map(
                (entry) => entry.isDirectory
                    ? Directory(entry.path)
                    : File(entry.path),
              )
              .toList();
          if (!settings.showNomediaFiles &&
              await _isInsideNoMediaDirectory(dir)) {
            cachedItems = const [];
          } else {
            cachedItems = rawItems.where((item) {
              final name = _displayName(item.path);
              return (name != '.nomedia' || settings.showNomediaFiles) &&
                  _isPathVisible(
                    item.path,
                    isDirectory: item is Directory,
                    showHiddenFiles: name == '.nomedia'
                        ? true
                        : settings.showHiddenFiles,
                  );
            }).toList();
          }
          _putBounded(_directoryCache, cacheKey, cachedItems, 128);
          _trimDirectoryCache();
          _putBounded(
            _subfolderCache,
            dir.path,
            cachedItems.any((item) => item is Directory),
            512,
          );
        }
      }
    }
    if (_isCategoryTab &&
        (forceRefresh || cachedItems == null) &&
        !targetedChange) {
      try {
        await _buildCategoryDirectoryCache(
          Directory(_anchorPath ?? dir.path),
          forceRefresh: forceRefresh,
        );
      } on FileSystemException catch (error) {
        if (mounted) _message('Could not scan this category: $error');
        return;
      }
      cachedItems = _directoryCache[cacheKey] ?? const [];
      if (!mounted) return;
      _sortList(cachedItems, _sortBy, _sortAscending);
      final indexedItems = List<FileSystemEntity>.of(cachedItems);
      if (refreshOfCurrentPage) {
        await _applyCategoryRefreshToLiveLocation(dir.path);
        return;
      }
      if (navigationRequestId != _navigationRequestId) return;
      if (preserveCurrentResults &&
          !await _directoryEntriesChanged(_items, indexedItems)) {
        _pendingScanResult = null;
        return;
      }
      if (refreshOfCurrentPage &&
          _isListScrolling &&
          _dir != null &&
          _normalizedPath(_dir!.path) == _normalizedPath(dir.path)) {
        _pendingScanResult = (directory: dir, items: indexedItems);
        return;
      }
      _applyTopScrollReset(dir.path);
      setState(() {
        _dir = dir;
        _items = indexedItems;
        _showCategoryDrivePicker =
            !_categoryDriveSelected &&
            ref.read(appSettingsProvider).includeOtherDrivesInCategoryPages &&
            _categoryDrives.length > 1 &&
            _normalizedPath(dir.path) ==
                _normalizedPath(_categoryInitialPath ?? '');
      });
      _scheduleCurrentFolderQuickCheck();
      _reportNavigationFrame(navigationTimer, dir.path);
      _reportCurrentLocation(dir.path);
      _scheduleScrollRestoreAfterLayout();
      _copySession.notifyChanged();
      return;
    }
    if (!forceRefresh && cachedItems != null && !useDelayedFolderFallback) {
      final items = List<FileSystemEntity>.of(cachedItems);
      _sortList(items, _sortBy, _sortAscending);
      _markFolderSnapshotVisibility(cacheKey, items);
      if (!mounted || navigationRequestId != _navigationRequestId) return;
      if (backgroundRefresh &&
          (_dir == null ||
              _normalizedPath(_dir!.path) != _normalizedPath(dir.path))) {
        return;
      }
      if (!backgroundRefresh) _applyTopScrollReset(dir.path);
      setState(() {
        _dir = dir;
        _items = items;
        _showCategoryDrivePicker =
            _isCategoryTab &&
            !_categoryDriveSelected &&
            ref.read(appSettingsProvider).includeOtherDrivesInCategoryPages &&
            _categoryDrives.length > 1 &&
            _normalizedPath(dir.path) ==
                _normalizedPath(_categoryInitialPath ?? '');
      });
      _scheduleCurrentFolderQuickCheck();
      _reportNavigationFrame(navigationTimer, dir.path);
      if (!backgroundRefresh) {
        _reportCurrentLocation(dir.path);
        _scheduleScrollRestoreAfterLayout();
      }
      _copySession.notifyChanged();
      if (!targetedChange && !_isCategoryTab) {
        unawaited(_refreshCachedFolder(dir.path));
      }
      if (_isCategoryTab && !targetedChange) {
        unawaited(_refreshCachedCategory(Directory(_anchorPath ?? dir.path)));
      }
      return;
    }

    List<FileSystemEntity> items;
    List<FileSystemEntity>? rawListingForCache;
    Map<String, Map<String, Object?>>? provisionalSnapshot;
    try {
      // Use the asynchronous API for shared storage. On Android, listSync()
      // can fail for an accessible directory and leave the folder empty.
      final rawItems = await dir.list(followLinks: false).toList();
      rawListingForCache = rawItems;
      provisionalSnapshot = {
        for (final entry in rawItems)
          entry.path: <String, Object?>{
            'path': entry.path,
            'isDirectory': entry is Directory,
          },
      };
      _putBounded(_folderSnapshots, cacheKey, provisionalSnapshot, 128);
      items = List<FileSystemEntity>.of(rawItems);
      _putBounded(
        _subfolderCache,
        dir.path,
        items.any((item) => item is Directory),
        512,
      );
      final settings = ref.read(appSettingsProvider);
      if (!settings.showNomediaFiles && await _isInsideNoMediaDirectory(dir)) {
        items = [];
      } else {
        items.removeWhere((item) {
          final name = _displayName(item.path);
          return (name == '.nomedia' && !settings.showNomediaFiles) ||
              !_isPathVisible(
                item.path,
                isDirectory: item is Directory,
                showHiddenFiles: name == '.nomedia'
                    ? true
                    : settings.showHiddenFiles,
              );
        });
      }
      if (_isCategoryTab) {
        items.removeWhere((item) => !_isInSharedScanScope(item.path));
      }
      if (widget.imageOnly) {
        final visibleItems = <FileSystemEntity>[];
        for (final item in items) {
          if (item is File && _isImageFile(item)) {
            visibleItems.add(item);
          } else if (item is Directory && await _containsImage(item)) {
            visibleItems.add(item);
          }
        }
        items = visibleItems;
      } else if (widget.documentOnly) {
        final documentCategory = ref
            .read(fileTypeCategoriesProvider)
            .where((category) => category.name == 'Documents')
            .firstOrNull;
        final documentExtensions =
            documentCategory?.extensions.toSet() ??
            FileTypeCategory.documentsExtensions.toSet();
        final visibleItems = <FileSystemEntity>[];
        for (final item in items) {
          if (item is File &&
              documentExtensions.contains(
                _fileExtension(_displayName(item.path)).toLowerCase(),
              )) {
            visibleItems.add(item);
          } else if (item is Directory &&
              await _containsDocument(item, documentExtensions)) {
            visibleItems.add(item);
          }
        }
        items = visibleItems;
      } else if (widget.audioOnly) {
        final audioCategory = ref
            .read(fileTypeCategoriesProvider)
            .where((category) => category.name == 'Audio')
            .firstOrNull;
        final audioExtensions =
            audioCategory?.extensions
                .map(FileTypeCategory.normalizeExtension)
                .toSet() ??
            const <String>{};
        final visibleItems = <FileSystemEntity>[];
        for (final item in items) {
          if (item is File &&
              audioExtensions.contains(
                _fileExtension(_displayName(item.path)).toLowerCase(),
              )) {
            visibleItems.add(item);
          } else if (item is Directory &&
              await _containsCategoryAudio(item, audioExtensions)) {
            visibleItems.add(item);
          }
        }
        items = visibleItems;
      } else if (widget.archiveOnly) {
        final archiveExtensions = _categoryExtensions('Archives');
        final visibleItems = <FileSystemEntity>[];
        for (final item in items) {
          if (item is File &&
              archiveExtensions.contains(
                _fileExtension(_displayName(item.path)).toLowerCase(),
              )) {
            visibleItems.add(item);
          } else if (item is Directory &&
              await _containsCategoryFiles(item, archiveExtensions)) {
            visibleItems.add(item);
          }
        }
        items = visibleItems;
      }
      _sortList(items, _sortBy, _sortAscending);
    } catch (error) {
      exactListingFinished = true;
      if (preserveCurrentResults) {
        await FilesystemCache.instance.markFolderStale(
          _volumeIdForPath(dir.path),
          dir.path,
        );
        debugPrint('Could not refresh folder "${dir.path}": $error');
        return;
      }
      if (cachedFallbackShown) {
        debugPrint('Could not load exact folder listing "${dir.path}": $error');
        return;
      }
      items = [];
    }

    _markFolderSnapshotVisibility(cacheKey, items);
    _putBounded(_directoryCache, cacheKey, items, 128);
    _trimDirectoryCache();
    final rawListing = rawListingForCache;
    final initialSnapshot = provisionalSnapshot;
    if (rawListing != null && initialSnapshot != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(() async {
          try {
            final snapshot = await _persistFolderListing(dir, rawListing);
            if (!mounted ||
                !identical(_folderSnapshots[cacheKey], initialSnapshot)) {
              return;
            }
            for (final entry in snapshot.entries) {
              entry.value['visible'] =
                  initialSnapshot[entry.key]?['visible'] == true;
            }
            _putBounded(_folderSnapshots, cacheKey, snapshot, 128);
          } catch (error, stackTrace) {
            debugPrint(
              'Could not finish caching folder "${dir.path}": $error\n$stackTrace',
            );
          }
        }());
      });
    }

    if (!mounted || navigationRequestId != _navigationRequestId) return;
    if (backgroundRefresh &&
        (_dir == null ||
            _normalizedPath(_dir!.path) != _normalizedPath(dir.path))) {
      return;
    }
    if (preserveCurrentResults &&
        !await _directoryEntriesChanged(_items, items)) {
      _pendingScanResult = null;
      return;
    }
    if (refreshOfCurrentPage &&
        _isListScrolling &&
        _dir != null &&
        _normalizedPath(_dir!.path) == _normalizedPath(dir.path)) {
      _pendingScanResult = (directory: dir, items: items);
      return;
    }
    exactListingFinished = true;
    if (!backgroundRefresh && !cachedFallbackShown) {
      _applyTopScrollReset(dir.path);
    }
    setState(() {
      _dir = dir;
      _items = items;
      _showCategoryDrivePicker =
          _isCategoryTab &&
          !_categoryDriveSelected &&
          ref.read(appSettingsProvider).includeOtherDrivesInCategoryPages &&
          _categoryDrives.length > 1 &&
          _normalizedPath(dir.path) ==
              _normalizedPath(_categoryInitialPath ?? '');
    });
    _scheduleCurrentFolderQuickCheck();
    if (!cachedFallbackShown) {
      _reportNavigationFrame(navigationTimer, dir.path);
    }
    if (!backgroundRefresh && !cachedFallbackShown) {
      _reportCurrentLocation(dir.path);
      _scheduleScrollRestoreAfterLayout();
    }
    _copySession.notifyChanged();
  }

  void _reportNavigationFrame(Stopwatch? timer, String path) {
    if (timer == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      timer.stop();
      debugPrint(
        '[StorageTab] navigation path="$path" '
        'firstFrameMs=${timer.elapsedMilliseconds}',
      );
    });
  }

  Future<bool> _showCachedFolderFallback({
    required Directory directory,
    required String cacheKey,
    required List<FileSystemEntity>? cachedItems,
    required int navigationRequestId,
    required Stopwatch? navigationTimer,
    required bool Function() isExactListingFinished,
  }) async {
    if (!mounted ||
        isExactListingFinished() ||
        navigationRequestId != _navigationRequestId ||
        _isCategoryTab) {
      return false;
    }

    var fallbackItems = cachedItems;
    CachedFolderListing? cachedFolder;
    if (fallbackItems == null) {
      try {
        cachedFolder = await FilesystemCache.instance.loadFolder(
          _volumeIdForPath(directory.path),
          directory.path,
          markUsed: true,
        );
      } catch (error) {
        debugPrint(
          'Could not load folder fallback cache "${directory.path}": $error',
        );
      }
      if (cachedFolder != null) {
        fallbackItems = cachedFolder.entries
            .map(
              (entry) =>
                  entry.isDirectory ? Directory(entry.path) : File(entry.path),
            )
            .toList(growable: false);
      }
    }

    if (fallbackItems == null ||
        !mounted ||
        isExactListingFinished() ||
        navigationRequestId != _navigationRequestId) {
      return false;
    }

    final settings = ref.read(appSettingsProvider);
    if (!settings.showNomediaFiles &&
        await _isInsideNoMediaDirectory(directory)) {
      fallbackItems = const [];
    } else {
      fallbackItems = fallbackItems
          .where((item) {
            final name = _displayName(item.path);
            return (name != '.nomedia' || settings.showNomediaFiles) &&
                _isPathVisible(
                  item.path,
                  isDirectory: item is Directory,
                  showHiddenFiles: name == '.nomedia'
                      ? true
                      : settings.showHiddenFiles,
                );
          })
          .toList(growable: false);
    }
    if (!mounted ||
        isExactListingFinished() ||
        navigationRequestId != _navigationRequestId) {
      return false;
    }
    _sortList(fallbackItems, _sortBy, _sortAscending);

    if (cachedFolder != null) {
      _putBounded(_folderSnapshots, cacheKey, {
        for (final entry in cachedFolder.entries)
          entry.path: <String, Object?>{
            'path': entry.path,
            'isDirectory': entry.isDirectory,
            'size': entry.size,
            'modified': entry.modifiedMilliseconds,
            'visible': fallbackItems.any((item) => item.path == entry.path),
          },
      }, 128);
    }
    _putBounded(_directoryCache, cacheKey, fallbackItems, 128);
    _putBounded(
      _subfolderCache,
      directory.path,
      fallbackItems.any((item) => item is Directory),
      512,
    );
    _applyTopScrollReset(directory.path);
    setState(() {
      _dir = directory;
      _items = fallbackItems!;
      _showCategoryDrivePicker = false;
    });
    _reportNavigationFrame(navigationTimer, directory.path);
    _reportCurrentLocation(directory.path);
    _scheduleScrollRestoreAfterLayout();
    _copySession.notifyChanged();
    return true;
  }

  Future<bool> _directoryEntriesChanged(
    List<FileSystemEntity> previous,
    List<FileSystemEntity> next,
  ) async {
    if (previous.length != next.length) return true;
    for (var index = 0; index < previous.length; index++) {
      final oldEntry = previous[index];
      final newEntry = next[index];
      if (oldEntry.path != newEntry.path ||
          oldEntry.runtimeType != newEntry.runtimeType) {
        return true;
      }
      try {
        final oldStat = await oldEntry.stat();
        final newStat = await newEntry.stat();
        if (oldStat.type != newStat.type ||
            oldStat.size != newStat.size ||
            oldStat.modified != newStat.modified) {
          return true;
        }
      } on FileSystemException {
        return true;
      }
    }
    return false;
  }

  Future<void> _refreshCurrentPage() async {
    if (_isRefreshing) return;
    _isRefreshing = true;
    _refreshingNotifier.value = true;
    try {
      if (_showCategoryDrivePicker) {
        await ref.read(availableStorageDevicesProvider.notifier).refresh();
      } else if (_isCategoryTab && _dir != null) {
        final root = Directory(_anchorPath ?? _dir!.path);
        await _refreshCategorySnapshot(root, RefreshPriority.visiblePage);
      } else if (_dir != null) {
        final currentPath = _dir!.path;
        await _runFolderRefresh(currentPath, RefreshPriority.visiblePage);
        await _refreshCurrentFolderMetadata(currentPath);
      }
    } on RefreshCancelled {
      // A closed tab no longer owns this refresh.
    } on FileSystemException catch (error) {
      if (mounted) _message('Could not refresh this folder: ${error.message}');
    } catch (error) {
      debugPrint('Could not refresh page: $error');
    } finally {
      _isRefreshing = false;
      if (mounted) _refreshingNotifier.value = false;
    }
  }

  Future<void> _refreshCurrentFolderInBackground() async {
    if (!mounted) return;
    final directory = _dir;
    if (_showCategoryDrivePicker) {
      await ref.read(availableStorageDevicesProvider.notifier).refresh();
      return;
    }
    if (directory == null) return;
    try {
      if (_isCategoryTab) {
        await _refreshCategorySnapshot(
          Directory(_anchorPath ?? directory.path),
          RefreshPriority.visiblePage,
        );
      } else {
        await _runFolderRefresh(directory.path, RefreshPriority.visiblePage);
      }
    } on RefreshCancelled {
      // The selected page may have closed while its resume refresh was running.
    } catch (error) {
      debugPrint(
        'Could not refresh current folder "${directory.path}" on resume: $error',
      );
    }
  }

  Future<void> _refreshCurrentFolderMetadata(String folderPath) async {
    if (!mounted ||
        _normalizedPath(_dir?.path ?? '') != _normalizedPath(folderPath)) {
      return;
    }
    final visibleItems = List<FileSystemEntity>.of(_items);
    for (final item in visibleItems) {
      final normalizedPath = _normalizedPath(item.path);
      _statCache.removeWhere(
        (path, _) => _normalizedPath(path) == normalizedPath,
      );
      if (item is Directory) {
        _itemCountCache.removeWhere(
          (key, _) =>
              _normalizedPath(_itemCountCachePath(key)) == normalizedPath,
        );
      }
    }

    final settings = ref.read(appSettingsProvider);
    final refreshStats =
        settings.showFileSize ||
        (settings.defaultViewMode != 'grid' &&
            (settings.showModifiedTime || settings.showModifiedDate));
    final refreshCounts = settings.showFolderItemCount;
    Future<void> refreshMetadata(FileSystemEntity item) async {
      final requests = <Future<Object>>[];
      if (refreshStats) requests.add(_statFor(item));
      if (refreshCounts && item is Directory) {
        requests.add(_itemCountFor(item, settings));
      }
      try {
        await Future.wait(requests);
      } catch (error) {
        debugPrint('Could not refresh metadata for "${item.path}": $error');
      }
    }

    const metadataBatchSize = 8;
    for (
      var index = 0;
      index < visibleItems.length;
      index += metadataBatchSize
    ) {
      if (!mounted ||
          _normalizedPath(_dir?.path ?? '') != _normalizedPath(folderPath)) {
        return;
      }
      final batch = visibleItems.skip(index).take(metadataBatchSize);
      await Future.wait(batch.map(refreshMetadata));
    }
    if (mounted &&
        _normalizedPath(_dir?.path ?? '') == _normalizedPath(folderPath)) {
      _itemsRevision.value++;
    }
  }

  Future<void> _refreshCachedFolder(String path) async {
    try {
      final selectedTab =
          TabsManager.instance.tabs[TabsManager.instance.selectedIndex];
      final isVisible =
          selectedTab.storagePath != null &&
          _normalizedPath(selectedTab.storagePath!) == _normalizedPath(path);
      await _runFolderRefresh(
        path,
        isVisible ? RefreshPriority.visiblePage : RefreshPriority.openPages,
      );
    } on RefreshCancelled {
      // The page no longer owns this refresh.
    } catch (error) {
      await FilesystemCache.instance.markFolderStale(
        _volumeIdForPath(path),
        path,
      );
      debugPrint('Cached folder refresh failed for "$path": $error');
    }
  }

  Future<void> _refreshCachedCategory(Directory root) async {
    final key = _categoryPersistentKey(root.path);
    final now = DateTime.now();
    final lastRefresh = _lastAutomaticCategoryRefresh[key];
    if (lastRefresh != null &&
        now.difference(lastRefresh) < _automaticCategoryRefreshInterval) {
      return;
    }
    _lastAutomaticCategoryRefresh[key] = now;
    try {
      final selectedTab =
          TabsManager.instance.tabs[TabsManager.instance.selectedIndex];
      final isVisible =
          selectedTab.imageOnly == widget.imageOnly &&
          selectedTab.documentOnly == widget.documentOnly &&
          selectedTab.audioOnly == widget.audioOnly &&
          selectedTab.archiveOnly == widget.archiveOnly;
      await _refreshCategorySnapshot(
        root,
        isVisible ? RefreshPriority.visiblePage : RefreshPriority.openPages,
      );
    } on RefreshCancelled {
      // The page no longer owns this refresh.
    } catch (error) {
      debugPrint('Could not refresh cached category "${root.path}": $error');
    }
  }

  Future<Map<String, Map<String, Object?>>> _persistFolderListing(
    Directory directory,
    List<FileSystemEntity> entries,
  ) async {
    final snapshot = <String, Map<String, Object?>>{};
    try {
      final result = await compute<Map<String, Object?>, Map<String, Object?>>(
        _snapshotFolderListing,
        {
          'directoryPath': directory.path,
          'entries': [
            for (final entry in entries)
              {'path': entry.path, 'isDirectory': entry is Directory},
          ],
        },
      );
      final directoryModified = result['directoryModified']! as int;
      final cachedEntries = <CachedListingEntry>[];
      for (final rawEntry in (result['entries']! as List)) {
        final data = Map<String, Object?>.from(rawEntry as Map);
        final entryPath = data['path']! as String;
        snapshot[entryPath] = data;
        if (data['size'] is int && data['modified'] is int) {
          cachedEntries.add(_cachedEntryFromSnapshot(data));
        }
      }
      await FilesystemCache.instance.saveFolder(
        volumeId: _volumeIdForPath(directory.path),
        path: directory.path,
        directoryModifiedMilliseconds: directoryModified,
        entries: cachedEntries,
        isComplete: result['complete'] == true,
      );
      await FilesystemCache.instance.markFolderUsed(
        _volumeIdForPath(directory.path),
        directory.path,
      );
    } on FileSystemException catch (error) {
      debugPrint(
        'Could not cache folder listing for "${directory.path}": $error',
      );
    }
    return snapshot;
  }

  CachedListingEntry _cachedEntryFromSnapshot(Map<String, Object?> item) =>
      CachedListingEntry(
        path: item['path']! as String,
        isDirectory: item['isDirectory']! as bool,
        size: item['size'] as int? ?? 0,
        modifiedMilliseconds: item['modified'] as int? ?? 0,
      );

  void _markFolderSnapshotVisibility(
    String cacheKey,
    List<FileSystemEntity> visibleItems,
  ) {
    if (_isCategoryTab) return;
    final snapshot = _folderSnapshots[cacheKey];
    if (snapshot == null) return;
    final visiblePaths = visibleItems.map((item) => item.path).toSet();
    for (final entry in snapshot.entries) {
      entry.value['visible'] = visiblePaths.contains(entry.key);
    }
  }

  Future<void> _runFolderRefresh(
    String path,
    RefreshPriority priority, {
    bool waitForApply = true,
  }) async {
    final volumeId = _volumeIdForPath(path);
    final cacheKey = _directoryCacheKey(path);
    var oldSnapshot = _folderSnapshots[cacheKey];
    if (oldSnapshot == null) {
      final cached = await FilesystemCache.instance.loadFolder(volumeId, path);
      if (cached != null) {
        final visiblePaths =
            _directoryCache[cacheKey]?.map((item) => item.path).toSet() ??
            const <String>{};
        oldSnapshot = {
          for (final entry in cached.entries)
            entry.path: <String, Object?>{
              'path': entry.path,
              'isDirectory': entry.isDirectory,
              'size': entry.size,
              'modified': entry.modifiedMilliseconds,
              'visible': visiblePaths.contains(entry.path),
            },
        };
        _putBounded(_folderSnapshots, cacheKey, oldSnapshot, 128);
      }
    }
    final settings = ref.read(appSettingsProvider);
    final diff = await RefreshCoordinator.instance.run<Map<String, Object?>>(
      scope: 'folder:$volumeId:${_normalizedPath(path)}',
      owner: _refreshOwner,
      priority: priority,
      work: (token) async {
        token.throwIfCancelled();
        final diff = await compute<Map<String, Object?>, Map<String, Object?>>(
          _scanAndDiffFolderListing,
          {
            'path': path,
            'oldEntries': oldSnapshot ?? const <String, Object?>{},
            'showHiddenFiles': settings.showHiddenFiles,
            'showNomediaFiles': settings.showNomediaFiles,
            'blacklistedPaths': settings.blacklistedPaths,
            'whitelistedPaths': settings.whitelistedPaths,
            'storageRoots': _storageRootPaths,
          },
        );
        token.throwIfCancelled();
        if (diff['error'] case final String error) {
          throw FileSystemException(error, path);
        }
        return RefreshWorkResult(
          diff,
          changeCount:
              (diff['added'] as List).length +
              (diff['removed'] as List).length +
              (diff['updated'] as List).length +
              (diff['renamed'] as List).length,
        );
      },
    );
    if (!mounted) return;
    final pending = _PendingFolderRefresh(
      path: path,
      diff: diff,
      completer: Completer<void>(),
    );
    final normalizedPath = normalizeSortPath(path);
    final active = _pendingFolderRefresh;
    if (active != null && normalizeSortPath(active.path) == normalizedPath) {
      if (waitForApply) await active.completer.future;
      return;
    }
    final queued = _queuedFolderRefreshes
        .where((item) => normalizeSortPath(item.path) == normalizedPath)
        .firstOrNull;
    if (queued != null) {
      if (waitForApply) await queued.completer.future;
      return;
    }
    if (active == null) {
      _pendingFolderRefresh = pending;
      _scheduleFolderRefreshApply();
    } else {
      _queuedFolderRefreshes.add(pending);
    }
    if (waitForApply) await pending.completer.future;
  }

  void _activateNextFolderRefresh() {
    if (_pendingFolderRefresh != null || _queuedFolderRefreshes.isEmpty) return;
    _pendingFolderRefresh = _queuedFolderRefreshes.removeAt(0);
    _scheduleFolderRefreshApply();
  }

  bool get _isFolderRefreshIdle {
    if (!mounted ||
        _isListScrolling ||
        _activePointerCount > 0 ||
        _selectionMode ||
        _pressTimer?.isActive == true ||
        _longPressTriggered ||
        _copySession.isPasting ||
        hasOpenContentSizedMenu) {
      return false;
    }
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  void _scheduleFolderRefreshApply() {
    _folderRefreshApplyTimer?.cancel();
    _folderRefreshApplyTimer = Timer(
      const Duration(milliseconds: 160),
      () => unawaited(_tryApplyFolderRefresh()),
    );
  }

  Future<void> _tryApplyFolderRefresh() async {
    final pending = _pendingFolderRefresh;
    if (pending == null) return;
    if (!_isFolderRefreshIdle) {
      _scheduleFolderRefreshApply();
      return;
    }

    try {
      final applied = await _applyFolderRefreshDiff(pending);
      if (!applied) {
        _scheduleFolderRefreshApply();
        return;
      }
      if (identical(_pendingFolderRefresh, pending)) {
        _pendingFolderRefresh = null;
      }
      if (!pending.completer.isCompleted) pending.completer.complete();
      _activateNextFolderRefresh();
    } catch (error, stackTrace) {
      debugPrint('Could not apply folder refresh: $error\n$stackTrace');
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error, stackTrace);
      }
      if (identical(_pendingFolderRefresh, pending)) {
        _pendingFolderRefresh = null;
      }
      _activateNextFolderRefresh();
    }
  }

  Future<bool> _applyFolderRefreshDiff(_PendingFolderRefresh pending) async {
    final currentPath = _dir?.path;
    final isCurrentPath =
        currentPath != null &&
        _normalizedPath(currentPath) == _normalizedPath(pending.path);

    if (pending.diff['directoryExists'] == false) {
      _directoryCache.remove(_directoryCacheKey(pending.path));
      _folderSnapshots.remove(_directoryCacheKey(pending.path));
      _subfolderCache.remove(pending.path);
      await FilesystemCache.instance.markFolderStale(
        _volumeIdForPath(pending.path),
        pending.path,
      );
    }
    if (isCurrentPath && pending.diff['directoryExists'] == false) {
      final destination = await _nearestExistingPath(
        currentPath,
        _anchorPath ?? _drivePathFor(currentPath),
      );
      if (!_isFolderRefreshIdle) return false;
      if (_normalizedPath(_dir?.path ?? '') != _normalizedPath(pending.path)) {
        return true;
      }
      final items = List<FileSystemEntity>.of(
        _directoryCache[_directoryCacheKey(destination)] ?? const [],
      );
      if (!mounted) return false;
      _beginTopScrollReset(destination);
      setState(() {
        _dir = Directory(destination);
        _items = items;
      });
      _reportCurrentLocation(destination);
      _message('This folder is no longer available. Showing its parent.');
      _scheduleScrollRestoreAfterLayout();
      return true;
    }
    if (pending.diff['directoryExists'] == false) return true;

    final cacheKey = _directoryCacheKey(pending.path);
    final originalSnapshot =
        _folderSnapshots[cacheKey] ?? const <String, Map<String, Object?>>{};
    final originalItems = _directoryCache[cacheKey] ?? const [];
    final removed = (pending.diff['removed'] as List).cast<String>();
    final renamed = (pending.diff['renamed'] as List).cast<Map>();
    final added = (pending.diff['added'] as List).cast<Map>();
    final updated = (pending.diff['updated'] as List).cast<Map>();
    Iterable<Map<String, Object?>> actions() sync* {
      for (final path in removed) {
        yield {
          'kind': 'remove',
          'path': path,
          'wasVisible': originalSnapshot[path]?['visible'] == true,
        };
      }
      for (final rename in renamed) {
        final oldPath = rename['oldPath']! as String;
        yield {
          'kind': 'rename',
          'oldPath': oldPath,
          'wasVisible': originalSnapshot[oldPath]?['visible'] == true,
          'item': Map<String, Object?>.from(rename['item'] as Map),
        };
      }
      for (final item in added) {
        yield {
          'kind': 'upsert',
          'wasVisible': false,
          'item': Map<String, Object?>.from(item),
        };
      }
      for (final item in updated) {
        final itemPath = item['path']! as String;
        yield {
          'kind': 'upsert',
          'wasVisible': originalSnapshot[itemPath]?['visible'] == true,
          'item': Map<String, Object?>.from(item),
        };
      }
    }

    final actionCount =
        removed.length + renamed.length + added.length + updated.length;
    if (actionCount == 0) {
      await _persistFolderSnapshot(
        pending.path,
        pending.diff['directoryModified'] as int? ?? 0,
        originalSnapshot,
      );
      return true;
    }
    final foldersFirst = ref.read(foldersFirstProvider);
    final stagedItems = <FileSystemEntity>[];
    final stagedSnapshot = <String, Map<String, Object?>>{};
    var copyOperations = 0;
    for (final item in originalItems) {
      stagedItems.add(item);
      if (++copyOperations % 256 == 0) {
        if (!_isFolderRefreshIdle) return false;
        await WidgetsBinding.instance.endOfFrame;
      }
    }
    for (final entry in originalSnapshot.entries) {
      stagedSnapshot[entry.key] = entry.value;
      if (++copyOperations % 256 == 0) {
        if (!_isFolderRefreshIdle) return false;
        await WidgetsBinding.instance.endOfFrame;
      }
    }
    if (!_isFolderRefreshIdle) return false;

    final stagedIterator = actions().iterator;
    var index = 0;
    while (index < actionCount) {
      if (!_isFolderRefreshIdle) return false;
      final stopAt = (index + 24).clamp(0, actionCount);
      for (; index < stopAt; index++) {
        if (!stagedIterator.moveNext()) break;
        _applyFolderRefreshAction(
          stagedItems,
          stagedSnapshot,
          stagedIterator.current,
          foldersFirst,
          updateSnapshot: true,
        );
      }
      if (index < actionCount) {
        await WidgetsBinding.instance.endOfFrame;
      }
    }

    if (_normalizedPath(_dir?.path ?? '') == _normalizedPath(pending.path)) {
      if (identical(_items, originalItems)) {
        final detachedItems = <FileSystemEntity>[];
        copyOperations = 0;
        for (final item in _items) {
          detachedItems.add(item);
          if (++copyOperations % 256 == 0) {
            if (!_isFolderRefreshIdle) return false;
            await WidgetsBinding.instance.endOfFrame;
          }
        }
        if (!_isFolderRefreshIdle ||
            _normalizedPath(_dir?.path ?? '') !=
                _normalizedPath(pending.path) ||
            !identical(_items, originalItems)) {
          return false;
        }
        _items = detachedItems;
      }
      List<FileSystemEntity>? appliedList;
      var liveIterator = actions().iterator;
      var liveIndex = 0;
      while (liveIndex < actionCount) {
        if (_normalizedPath(_dir?.path ?? '') !=
            _normalizedPath(pending.path)) {
          break;
        }
        if (!_isFolderRefreshIdle) return false;
        if (!identical(appliedList, _items)) {
          appliedList = _items;
          liveIterator = actions().iterator;
          liveIndex = 0;
        }
        final stopAt = (liveIndex + 24).clamp(0, actionCount);
        var visibleChanged = false;
        for (; liveIndex < stopAt; liveIndex++) {
          if (!liveIterator.moveNext()) break;
          visibleChanged =
              _applyFolderRefreshAction(
                _items,
                stagedSnapshot,
                liveIterator.current,
                foldersFirst,
                updateSnapshot: false,
              ) ||
              visibleChanged;
        }
        if (visibleChanged && mounted) _itemsRevision.value++;
        if (liveIndex < actionCount) {
          await WidgetsBinding.instance.endOfFrame;
        }
      }
    }

    _putBounded(_directoryCache, cacheKey, stagedItems, 128);
    _trimDirectoryCache();
    _putBounded(_folderSnapshots, cacheKey, stagedSnapshot, 128);
    if (pending.diff['directoryExists'] == true) {
      await _persistFolderSnapshot(
        pending.path,
        pending.diff['directoryModified'] as int? ?? 0,
        stagedSnapshot,
      );
    }
    if (mounted &&
        _normalizedPath(_dir?.path ?? '') == _normalizedPath(pending.path) &&
        actionCount > 0) {
      _copySession.notifyChanged();
    }
    return true;
  }

  bool _applyFolderRefreshAction(
    List<FileSystemEntity> items,
    Map<String, Map<String, Object?>> snapshot,
    Map<String, Object?> action,
    bool foldersFirst, {
    required bool updateSnapshot,
  }) {
    final kind = action['kind'] as String;
    final wasVisible = action['wasVisible'] == true;
    if (kind == 'remove') {
      final path = action['path']! as String;
      if (updateSnapshot) snapshot.remove(path);
      if (wasVisible) _removeFolderEntry(items, path);
      return wasVisible;
    }

    final oldPath = kind == 'rename' ? action['oldPath']! as String : null;
    final item = Map<String, Object?>.from(action['item'] as Map);
    final itemPath = item['path']! as String;
    if (oldPath != null) {
      if (updateSnapshot) snapshot.remove(oldPath);
      if (wasVisible) _removeFolderEntry(items, oldPath);
    } else {
      _removeFolderEntry(items, itemPath);
    }
    if (updateSnapshot) snapshot[itemPath] = item;
    if (item['visible'] == true) {
      final entity = item['isDirectory']! as bool
          ? Directory(itemPath)
          : File(itemPath);
      _insertFolderEntry(items, entity, snapshot, foldersFirst);
      return true;
    }
    return wasVisible;
  }

  void _removeFolderEntry(List<FileSystemEntity> items, String path) {
    items.removeWhere((item) => item.path == path);
  }

  void _insertFolderEntry(
    List<FileSystemEntity> items,
    FileSystemEntity entity,
    Map<String, Map<String, Object?>> snapshot,
    bool foldersFirst,
  ) {
    var low = 0;
    var high = items.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_compareFolderEntries(entity, items[middle], snapshot, foldersFirst) <
          0) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    items.insert(low, entity);
  }

  int _compareFolderEntries(
    FileSystemEntity left,
    FileSystemEntity right,
    Map<String, Map<String, Object?>> snapshot,
    bool foldersFirst,
  ) {
    if (foldersFirst && (left is Directory) != (right is Directory)) {
      return left is Directory ? -1 : 1;
    }
    final leftData = snapshot[left.path] ?? const <String, Object?>{};
    final rightData = snapshot[right.path] ?? const <String, Object?>{};
    int comparison;
    switch (_sortBy) {
      case 'Date modified':
        comparison = ((leftData['modified'] as int?) ?? 0).compareTo(
          (rightData['modified'] as int?) ?? 0,
        );
        break;
      case 'Size':
        comparison = ((leftData['size'] as int?) ?? 0).compareTo(
          (rightData['size'] as int?) ?? 0,
        );
        break;
      case 'Type':
        comparison = _displayName(left.path)
            .split('.')
            .last
            .toLowerCase()
            .compareTo(_displayName(right.path).split('.').last.toLowerCase());
        break;
      default:
        comparison = compareStorageNames(
          _displayName(left.path),
          _displayName(right.path),
        );
    }
    return _sortAscending ? comparison : -comparison;
  }

  Future<void> _persistFolderSnapshot(
    String path,
    int directoryModifiedMilliseconds,
    Map<String, Map<String, Object?>> snapshot,
  ) => FilesystemCache.instance.saveFolder(
    volumeId: _volumeIdForPath(path),
    path: path,
    directoryModifiedMilliseconds: directoryModifiedMilliseconds,
    entries: snapshot.values.map(_cachedEntryFromSnapshot),
  );

  Future<int> _refreshCategorySnapshot(
    Directory root,
    RefreshPriority priority,
  ) async {
    final result = await RefreshCoordinator.instance.run<Map<String, Object?>>(
      scope:
          'category:${_volumeIdForPath(root.path)}:${_normalizedPath(root.path)}:${_categoryScanPrefix()}',
      owner: _refreshOwner,
      priority: priority,
      work: (token) async {
        token.throwIfCancelled();
        final diff = await _scanCategoryRefreshDiff(root);
        token.throwIfCancelled();
        return RefreshWorkResult(
          diff,
          changeCount: (diff['directories'] as List).length,
        );
      },
    );
    final rootError = result['rootError'] as String?;
    if (rootError != null) {
      final cached = await FilesystemCache.instance.loadValue(
        _categoryPersistentKey(root.path),
      );
      if (cached != null) {
        cached['stale'] = true;
        await FilesystemCache.instance.saveValue(
          _categoryPersistentKey(root.path),
          cached,
        );
      }
      throw FileSystemException(rootError, root.path);
    }
    for (final error in (result['errors'] as List).cast<String>()) {
      debugPrint('Could not scan category folder: $error');
    }
    final changedDirectories = result['directories'] as List;
    if (changedDirectories.isEmpty) return 0;

    while (_pendingCategoryRefresh != null) {
      final active = _pendingCategoryRefresh!;
      await active.completer.future;
      if (!mounted) return changedDirectories.length;
      if (_normalizedPath(active.rootPath) == _normalizedPath(root.path)) {
        return changedDirectories.length;
      }
    }
    final pending = _PendingCategoryRefresh(
      rootPath: root.path,
      diff: result,
      completer: Completer<void>(),
    );
    _pendingCategoryRefresh = pending;
    _scheduleCategoryRefreshApply();
    _scheduleFolderRefreshApply();
    await pending.completer.future;
    return changedDirectories.length;
  }

  bool get _isCategoryRefreshIdle {
    if (!mounted ||
        _isListScrolling ||
        _activePointerCount > 0 ||
        _selectionMode ||
        _pressTimer?.isActive == true ||
        _longPressTriggered ||
        _copySession.isPasting ||
        hasOpenContentSizedMenu) {
      return false;
    }
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  void _scheduleCategoryRefreshApply() {
    _categoryRefreshApplyTimer?.cancel();
    _categoryRefreshApplyTimer = Timer(
      const Duration(milliseconds: 160),
      () => unawaited(_tryApplyCategoryRefresh()),
    );
  }

  Future<void> _tryApplyCategoryRefresh() async {
    final pending = _pendingCategoryRefresh;
    if (pending == null) return;
    if (!_isCategoryRefreshIdle) {
      _scheduleCategoryRefreshApply();
      return;
    }
    try {
      final applied = await _applyCategoryRefreshDiff(pending);
      if (!applied) {
        _scheduleCategoryRefreshApply();
        return;
      }
      if (identical(_pendingCategoryRefresh, pending)) {
        _pendingCategoryRefresh = null;
      }
      if (!pending.completer.isCompleted) pending.completer.complete();
    } catch (error, stackTrace) {
      debugPrint('Could not apply category refresh: $error\n$stackTrace');
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error, stackTrace);
      }
      if (identical(_pendingCategoryRefresh, pending)) {
        _pendingCategoryRefresh = null;
      }
    }
  }

  Future<bool> _applyCategoryRefreshDiff(
    _PendingCategoryRefresh pending,
  ) async {
    final rawDirectories = (pending.diff['directories'] as List)
        .cast<Map>()
        .map((directory) => Map<String, Object?>.from(directory))
        .toList(growable: false);
    final stagedListings = <String, List<FileSystemEntity>>{};
    final snapshotKey = _categoryScanSnapshotKey(pending.rootPath);
    final nextSnapshot = Map<String, List<Map<String, Object?>>>.from(
      _categoryScanSnapshots[snapshotKey] ??
          _snapshotCategoryCache(pending.rootPath),
    );
    var operationsSinceYield = 0;

    Future<bool> yieldIfNeeded() async {
      if (operationsSinceYield < 160) return _isCategoryRefreshIdle;
      await WidgetsBinding.instance.endOfFrame;
      operationsSinceYield = 0;
      return _isCategoryRefreshIdle;
    }

    for (final directory in rawDirectories) {
      if (!_isCategoryRefreshIdle) return false;
      final path = directory['path']! as String;
      final cacheKey = _directoryCacheKey(path);
      final existing = <String, FileSystemEntity>{};
      for (final entity in _directoryCache[cacheKey] ?? const []) {
        existing[entity.path] = entity;
        operationsSinceYield++;
        if (!await yieldIfNeeded()) return false;
      }
      final metadata = <String, Map<String, Object?>>{};
      for (final item in nextSnapshot[path] ?? const <Map<String, Object?>>[]) {
        metadata[item['path']! as String] = item;
        operationsSinceYield++;
        if (!await yieldIfNeeded()) return false;
      }
      final removed = (directory['removed'] as List).cast<String>();
      for (final removedPath in removed) {
        existing.remove(removedPath);
        metadata.remove(removedPath);
        operationsSinceYield++;
        if (!await yieldIfNeeded()) return false;
      }
      Future<bool> applyUpserts(List rawItems) async {
        for (final rawItem in rawItems) {
          final item = Map<String, Object?>.from(rawItem);
          final itemPath = item['path']! as String;
          existing[itemPath] = item['isDirectory']! as bool
              ? Directory(itemPath)
              : File(itemPath);
          metadata[itemPath] = item;
          operationsSinceYield++;
          if (!await yieldIfNeeded()) return false;
        }
        return true;
      }

      if (!await applyUpserts(directory['added'] as List) ||
          !await applyUpserts(directory['updated'] as List)) {
        return false;
      }
      for (final rename in (directory['renamed'] as List).cast<Map>()) {
        final item = Map<String, Object?>.from(rename['item'] as Map);
        final itemPath = item['path']! as String;
        existing[itemPath] = item['isDirectory']! as bool
            ? Directory(itemPath)
            : File(itemPath);
        metadata[itemPath] = item;
        final oldPath = rename['oldPath']! as String;
        existing.remove(oldPath);
        metadata.remove(oldPath);
        operationsSinceYield++;
        if (!await yieldIfNeeded()) return false;
      }

      if (directory['directoryExists'] == false) {
        stagedListings[path] = const [];
        nextSnapshot.remove(path);
      } else {
        final listing = <FileSystemEntity>[];
        for (final entity in existing.values) {
          listing.add(entity);
          operationsSinceYield++;
          if (!await yieldIfNeeded()) return false;
        }
        stagedListings[path] = listing;
        final sortedMetadata = <Map<String, Object?>>[];
        for (final item in metadata.values) {
          sortedMetadata.add(item);
          operationsSinceYield++;
          if (!await yieldIfNeeded()) return false;
        }
        nextSnapshot[path] = sortedMetadata;
      }

      if (!await yieldIfNeeded()) return false;
    }
    if (!_isCategoryRefreshIdle) return false;

    final livePath = _dir?.path;
    var targetPath = livePath;
    var fellBackToParent = false;
    if (livePath != null && !await Directory(livePath).exists()) {
      targetPath = await _nearestExistingPath(
        livePath,
        _drivePathFor(pending.rootPath),
      );
      fellBackToParent =
          _normalizedPath(targetPath) != _normalizedPath(livePath);
    }
    if (!mounted) return false;
    if (!_isCategoryRefreshIdle) return false;

    List<FileSystemEntity>? sortedItems;
    if (targetPath != null &&
        (stagedListings.containsKey(targetPath) || fellBackToParent)) {
      final snapshotEntries =
          nextSnapshot[targetPath] ?? const <Map<String, Object?>>[];
      final sortInput = {
        'items': snapshotEntries,
        'field': _sortBy,
        'ascending': _sortAscending,
        'foldersFirst': ref.read(foldersFirstProvider),
      };
      final orderedPaths = await compute<Map<String, Object?>, List<String>>(
        _sortCategoryRefreshEntries,
        sortInput,
      );
      if (!_isCategoryRefreshIdle) return false;
      final targetListing =
          stagedListings[targetPath] ??
          _directoryCache[_directoryCacheKey(targetPath)] ??
          [];
      final available = <String, FileSystemEntity>{};
      for (final item in targetListing) {
        available[item.path] = item;
        operationsSinceYield++;
        if (!await yieldIfNeeded()) return false;
      }
      final orderedItems = <FileSystemEntity>[];
      for (final path in orderedPaths) {
        final item = available[path];
        if (item != null) orderedItems.add(item);
        operationsSinceYield++;
        if (!await yieldIfNeeded()) return false;
      }
      sortedItems = orderedItems;
    }
    if (!_isCategoryRefreshIdle) return false;
    final latestPath = _dir?.path;
    if (_normalizedPath(latestPath ?? '') != _normalizedPath(livePath ?? '')) {
      if (latestPath != null && stagedListings.containsKey(latestPath)) {
        return false;
      }
      sortedItems = null;
      fellBackToParent = false;
    }
    final itemsToApply = sortedItems;
    final destinationPath = targetPath;
    if (itemsToApply != null && destinationPath != null) {
      if (fellBackToParent) {
        setState(() {
          _dir = Directory(destinationPath);
          _items = itemsToApply;
        });
        _reportCurrentLocation(destinationPath);
        _message('This folder is no longer available. Showing its parent.');
      } else {
        final currentDirectoryDiff = rawDirectories.firstWhere(
          (directory) =>
              _normalizedPath(directory['path']! as String) ==
              _normalizedPath(destinationPath),
        );
        final currentSnapshot = {
          for (final item
              in nextSnapshot[destinationPath] ??
                  const <Map<String, Object?>>[])
            item['path']! as String: item,
        };
        if (!await _applyCategoryLiveDiff(
          currentDirectoryDiff,
          currentSnapshot,
          destinationPath,
        )) {
          return false;
        }
      }
    }
    for (final entry in stagedListings.entries) {
      final directory = rawDirectories.firstWhere(
        (item) => item['path'] == entry.key,
      );
      if (directory['directoryExists'] == false) {
        _directoryCache.remove(_directoryCacheKey(entry.key));
      } else {
        _putBounded(
          _directoryCache,
          _directoryCacheKey(entry.key),
          entry.value,
          128,
        );
      }
    }
    _putBounded(_categoryScanSnapshots, snapshotKey, nextSnapshot, 16);
    final scanArguments = _categoryScanArguments(Directory(pending.rootPath));
    await FilesystemCache.instance.saveValue(
      _categoryPersistentKey(pending.rootPath),
      {
        'volumeId': _volumeIdForPath(pending.rootPath),
        'rootPath': pending.rootPath,
        'rawHomeScan': false,
        'settingsSignature': _categorySettingsSignature(scanArguments),
        'hasCategoryFiles': pending.diff['hasCategoryFiles'] as bool? ?? false,
        'categoryDirectoryCacheVersion': _categoryDirectoryCacheVersion,
        'directories': nextSnapshot,
      },
    );
    for (final directory in rawDirectories) {
      for (final item in [
        ...(directory['added'] as List).cast<Map>(),
        ...(directory['updated'] as List).cast<Map>(),
        for (final rename in (directory['renamed'] as List).cast<Map>())
          Map<String, Object?>.from(rename['item'] as Map),
      ]) {
        final path = item['path']! as String;
        _statCache.remove(path);
        _itemCountCache.removeWhere(
          (key, _) => _itemCountCachePath(key) == path,
        );
      }
      for (final path in (directory['removed'] as List).cast<String>()) {
        _statCache.remove(path);
        _itemCountCache.removeWhere(
          (key, _) => _itemCountCachePath(key) == path,
        );
      }
    }
    return true;
  }

  Future<bool> _applyCategoryLiveDiff(
    Map<String, Object?> directoryDiff,
    Map<String, Map<String, Object?>> snapshot,
    String path,
  ) async {
    final removed = (directoryDiff['removed'] as List).cast<String>();
    final renamed = (directoryDiff['renamed'] as List).cast<Map>();
    final added = (directoryDiff['added'] as List).cast<Map>();
    final updated = (directoryDiff['updated'] as List).cast<Map>();
    Iterable<Map<String, Object?>> actions() sync* {
      for (final itemPath in removed) {
        yield {'kind': 'remove', 'path': itemPath};
      }
      for (final rename in renamed) {
        yield {
          'kind': 'rename',
          'oldPath': rename['oldPath'],
          'item': Map<String, Object?>.from(rename['item'] as Map),
        };
      }
      for (final item in added) {
        yield {'kind': 'upsert', 'item': Map<String, Object?>.from(item)};
      }
      for (final item in updated) {
        yield {'kind': 'upsert', 'item': Map<String, Object?>.from(item)};
      }
    }

    final actionCount =
        removed.length + renamed.length + added.length + updated.length;
    final actionIterator = actions().iterator;
    final foldersFirst = ref.read(foldersFirstProvider);
    var index = 0;
    while (index < actionCount) {
      if (!_isCategoryRefreshIdle) return false;
      if (_normalizedPath(_dir?.path ?? '') != _normalizedPath(path)) {
        return true;
      }
      final stopAt = (index + 24).clamp(0, actionCount);
      for (; index < stopAt; index++) {
        if (!actionIterator.moveNext()) break;
        final action = actionIterator.current;
        final kind = action['kind'] as String;
        if (kind == 'remove') {
          _removeFolderEntry(_items, action['path']! as String);
          continue;
        }
        final oldPath = kind == 'rename' ? action['oldPath']! as String : null;
        final item = Map<String, Object?>.from(action['item'] as Map);
        final itemPath = item['path']! as String;
        _removeFolderEntry(_items, oldPath ?? itemPath);
        snapshot[itemPath] = item;
        final entity = item['isDirectory']! as bool
            ? Directory(itemPath)
            : File(itemPath);
        _insertFolderEntry(_items, entity, snapshot, foldersFirst);
      }
      if (mounted &&
          _normalizedPath(_dir?.path ?? '') == _normalizedPath(path)) {
        _itemsRevision.value++;
      }
      if (index < actionCount) {
        await WidgetsBinding.instance.endOfFrame;
      }
    }
    if (!_isCategoryRefreshIdle) return false;
    if (mounted &&
        _normalizedPath(_dir?.path ?? '') == _normalizedPath(path) &&
        actionCount > 0) {
      _copySession.notifyChanged();
    }
    return true;
  }

  Future<String> _nearestExistingPath(String path, String rootPath) async {
    var candidate = Directory(path);
    final normalizedRoot = _normalizedPath(rootPath);
    while (true) {
      try {
        if (await candidate.exists()) return candidate.path;
      } on FileSystemException {
        // Continue toward the known root; a missing path is a normal restore case.
      }
      final normalizedCandidate = _normalizedPath(candidate.path);
      if (normalizedCandidate == normalizedRoot) return rootPath;
      if (!normalizedCandidate.startsWith('$normalizedRoot/')) return rootPath;
      final parent = candidate.parent;
      if (_normalizedPath(parent.path) == normalizedCandidate) return rootPath;
      candidate = parent;
    }
  }

  String _directoryCacheKey(String path) => widget.imageOnly
      ? 'imageStorage:$path'
      : widget.documentOnly
      ? 'documentStorage:$path'
      : widget.audioOnly
      ? 'audioStorage:$path'
      : widget.archiveOnly
      ? 'archiveStorage:$path'
      : path;

  String _categoryScanPrefix() => widget.imageOnly
      ? 'imageStorage:'
      : widget.documentOnly
      ? 'documentStorage:'
      : widget.audioOnly
      ? 'audioStorage:'
      : 'archiveStorage:';

  String _categoryScanSnapshotKey(String rootPath) =>
      '${_categoryScanPrefix()}${_normalizedPath(rootPath)}';

  Map<String, Object?> _categoryScanArguments(Directory root) {
    final settings = ref.read(appSettingsProvider);
    final categoryName = widget.imageOnly
        ? 'Image'
        : widget.documentOnly
        ? 'Documents'
        : widget.audioOnly
        ? 'Audio'
        : 'Archives';
    final extensions =
        ref
            .read(fileTypeCategoriesProvider)
            .where((category) => category.name == categoryName)
            .firstOrNull
            ?.extensions
            .map(FileTypeCategory.normalizeExtension)
            .toSet() ??
        const <String>{};
    final rootPath = _normalizedPath(root.path);
    return {
      'rootPath': root.path,
      'rawHomeScan': false,
      'normalizedRootPath': rootPath,
      'driveRootPath': _normalizedPath(_drivePathFor(root.path)),
      'extensions': extensions.toList(growable: false),
      'showHiddenFiles': settings.showHiddenFiles,
      'showNomediaFiles': settings.showNomediaFiles,
      'hideAndroidFolders': settings.hideAndroidFoldersInCategoryPages,
      'blacklistedPaths': settings.blacklistedPaths,
      'whitelistedPaths': settings.whitelistedPaths,
    };
  }

  Future<bool> _buildCategoryDirectoryCache(
    Directory root, {
    required bool forceRefresh,
  }) async {
    final categoryPrefix = _categoryScanPrefix();
    final rootPath = _normalizedPath(root.path);
    final scanArguments = _categoryScanArguments(root);
    final valueKey = _categoryPersistentKey(root.path);
    final settingsSignature = _categorySettingsSignature(scanArguments);
    if (!forceRefresh) {
      final persisted = await FilesystemCache.instance.loadValue(
        valueKey,
        markUsed: true,
      );
      if (persisted != null &&
          persisted['stale'] != true &&
          persisted['categoryDirectoryCacheVersion'] ==
              _categoryDirectoryCacheVersion &&
          persisted['settingsSignature'] ==
              _categorySettingsSignature(
                scanArguments,
                includeVisibility: persisted['rawHomeScan'] != true,
              )) {
        final rawDirectories = persisted['directories'] as Map?;
        final compressedDirectories = persisted['directoriesCompressed'];
        if (rawDirectories != null || compressedDirectories is String) {
          final decodedDirectories = compressedDirectories is String
              ? await compute<String, Map<String, Object?>>(
                  _decodeCompressedCategoryDirectories,
                  compressedDirectories,
                )
              : Map<String, Object?>.from(rawDirectories!);
          final directoryMap = compressedDirectories is String
              ? decodedDirectories['directories']! as Map
              : rawDirectories!;
          final directories = persisted['rawHomeScan'] == true
              ? _filterHomeCategoryDirectories(directoryMap, root.path)
              : _decodeCategoryDirectories(directoryMap);
          final scannedEntries = <String, List<FileSystemEntity>>{};
          final scannedSnapshot = <String, List<Map<String, Object?>>>{};
          for (final entry in directories.entries) {
            final items = <FileSystemEntity>[];
            final metadata = <Map<String, Object?>>[];
            for (final item in entry.value) {
              metadata.add(item);
              final path = item['path']! as String;
              items.add(
                item['isDirectory']! as bool ? Directory(path) : File(path),
              );
            }
            scannedEntries[_directoryCacheKey(entry.key)] = items;
            scannedSnapshot[entry.key] = metadata;
          }
          _directoryCache.removeWhere((key, _) {
            if (!key.startsWith(categoryPrefix)) return false;
            final cachedPath = _normalizedPath(
              key.substring(categoryPrefix.length),
            );
            return cachedPath == rootPath ||
                cachedPath.startsWith('$rootPath/');
          });
          _directoryCache.addAll(scannedEntries);
          final rootListingKey = _directoryCacheKey(root.path);
          final rootListing = _directoryCache.remove(rootListingKey);
          if (rootListing != null) {
            _directoryCache[rootListingKey] = rootListing;
          }
          _trimDirectoryCache();
          _lastAutomaticCategoryRefresh.putIfAbsent(valueKey, DateTime.now);
          _putBounded(
            _categoryScanSnapshots,
            _categoryScanSnapshotKey(root.path),
            scannedSnapshot,
            16,
          );
          await FilesystemCache.instance.markCategoryPageOpened(valueKey);
          return persisted['hasCategoryFiles'] as bool? ?? false;
        }
      }
    }
    final result = await RefreshCoordinator.instance.run<Map<String, Object?>>(
      scope:
          'category-scan:${_volumeIdForPath(root.path)}:${_normalizedPath(root.path)}:${_categoryScanPrefix()}:$settingsSignature',
      owner: _refreshOwner,
      priority: RefreshPriority.visiblePage,
      work: (token) async {
        token.throwIfCancelled();
        final scanned =
            await compute<Map<String, Object?>, Map<String, Object?>>(
              scanCategoryDirectoryTree,
              scanArguments,
            );
        token.throwIfCancelled();
        final directoryCount = (scanned['directories'] as Map?)?.length ?? 0;
        return RefreshWorkResult(scanned, changeCount: directoryCount);
      },
    );
    final rootError = result['rootError'] as String?;
    if (rootError != null) {
      throw FileSystemException(rootError, root.path);
    }
    for (final error in (result['errors'] as List).cast<String>()) {
      debugPrint('Could not scan category folder: $error');
    }
    final rawDirectories = result['directories'] as Map;
    final scannedEntries = <String, List<FileSystemEntity>>{};
    final scannedSnapshot = <String, List<Map<String, Object?>>>{};
    for (final entry in rawDirectories.entries) {
      final items = <FileSystemEntity>[];
      final snapshotItems = <Map<String, Object?>>[];
      for (final rawChild in entry.value as List) {
        final child = Map<String, Object?>.from(rawChild as Map);
        snapshotItems.add(child);
        items.add(
          child['isDirectory']! as bool
              ? Directory(child['path']! as String)
              : File(child['path']! as String),
        );
      }
      scannedEntries[_directoryCacheKey(entry.key as String)] = items;
      scannedSnapshot[entry.key as String] = snapshotItems;
    }
    final hasCategoryFiles = result['hasCategoryFiles'] as bool;
    _directoryCache.removeWhere((key, _) {
      if (!key.startsWith(categoryPrefix)) return false;
      final cachedPath = _normalizedPath(key.substring(categoryPrefix.length));
      return cachedPath == rootPath || cachedPath.startsWith('$rootPath/');
    });
    _directoryCache.addAll(scannedEntries);
    final rootListingKey = _directoryCacheKey(root.path);
    final rootListing = _directoryCache.remove(rootListingKey);
    if (rootListing != null) {
      _directoryCache[rootListingKey] = rootListing;
    }
    _trimDirectoryCache();
    _lastAutomaticCategoryRefresh[valueKey] = DateTime.now();
    _putBounded(
      _categoryScanSnapshots,
      _categoryScanSnapshotKey(root.path),
      scannedSnapshot,
      16,
    );
    final compressedDirectories = await compute<Map<String, Object?>, String>(
      _encodeCompressedCategoryDirectories,
      {
        'directories': {
          for (final entry in scannedSnapshot.entries) entry.key: entry.value,
        },
      },
    );
    await FilesystemCache.instance.saveValue(valueKey, {
      'volumeId': _volumeIdForPath(root.path),
      'rootPath': root.path,
      'settingsSignature': settingsSignature,
      'categoryDirectoryCacheVersion': _categoryDirectoryCacheVersion,
      'hasCategoryFiles': hasCategoryFiles,
      'directoriesEncoding': 'gzip-base64-v1',
      'directoriesCompressed': compressedDirectories,
    });
    await FilesystemCache.instance.markCategoryPageOpened(valueKey);
    return hasCategoryFiles;
  }

  String _categoryPersistentKey(String rootPath) =>
      'category:${_volumeIdForPath(rootPath)}:${_categoryScanPrefix()}:${_normalizedPath(rootPath)}';

  Map<String, List<Map<String, Object?>>> _filterHomeCategoryDirectories(
    Map rawDirectories,
    String rootPath,
  ) {
    final source = _decodeCategoryDirectories(rawDirectories);
    final settings = ref.read(appSettingsProvider);
    bool visibleFile(Map<String, Object?> item) {
      if (item['isDirectory'] == true) return false;
      final path = item['path']! as String;
      if (item['isNomedia'] == true && !settings.showNomediaFiles) {
        return false;
      }
      if (item['insideNomedia'] == true && !settings.showNomediaFiles) {
        return false;
      }
      if (item['insideAndroidFolder'] == true &&
          settings.hideAndroidFoldersInCategoryPages) {
        return false;
      }
      return FileVisibility.shouldShow(
        path: path,
        isDirectory: false,
        showHiddenFiles: item['isNomedia'] == true
            ? true
            : settings.showHiddenFiles,
        blacklistedPaths: settings.blacklistedPaths,
        whitelistedPaths: settings.whitelistedPaths,
      );
    }

    final filesByDirectory = <String, List<Map<String, Object?>>>{};
    final childDirectories = <String, List<String>>{};
    for (final entry in source.entries) {
      filesByDirectory[entry.key] = entry.value
          .where(visibleFile)
          .toList(growable: false);
      for (final item in entry.value.where(
        (item) => item['isDirectory'] == true,
      )) {
        final childPath = item['path']! as String;
        if (!FileVisibility.shouldShow(
          path: childPath,
          isDirectory: true,
          showHiddenFiles: settings.showHiddenFiles,
          blacklistedPaths: settings.blacklistedPaths,
          whitelistedPaths: settings.whitelistedPaths,
        )) {
          continue;
        }
        childDirectories
            .putIfAbsent(Directory(childPath).parent.path, () => [])
            .add(childPath);
      }
    }

    final orderedPaths = source.keys.toList()
      ..sort((left, right) => right.length.compareTo(left.length));
    final containsCategoryFiles = <String>{};
    for (final path in orderedPaths) {
      if ((filesByDirectory[path]?.isNotEmpty ?? false) ||
          (childDirectories[path]?.any(containsCategoryFiles.contains) ??
              false)) {
        containsCategoryFiles.add(path);
      }
    }

    final result = <String, List<Map<String, Object?>>>{};
    for (final path in source.keys) {
      if (!containsCategoryFiles.contains(path) &&
          _normalizedPath(path) != _normalizedPath(rootPath)) {
        continue;
      }
      final entries = <Map<String, Object?>>[
        ...?filesByDirectory[path],
        for (final item in source[path]!.where(
          (item) =>
              item['isDirectory'] == true &&
              containsCategoryFiles.contains(item['path'] as String),
        ))
          item,
      ];
      result[path] = entries;
    }
    return result;
  }

  String _categorySettingsSignature(
    Map<String, Object?> arguments, {
    bool includeVisibility = true,
  }) => jsonEncode({
    'cacheVersion': _categoryDirectoryCacheVersion,
    'extensions': arguments['extensions'],
    if (includeVisibility) 'showHiddenFiles': arguments['showHiddenFiles'],
    if (includeVisibility) 'showNomediaFiles': arguments['showNomediaFiles'],
    if (includeVisibility)
      'hideAndroidFolders': arguments['hideAndroidFolders'],
    if (includeVisibility) 'blacklistedPaths': arguments['blacklistedPaths'],
    if (includeVisibility) 'whitelistedPaths': arguments['whitelistedPaths'],
  });

  Map<String, List<Map<String, Object?>>> _decodeCategoryDirectories(
    Map rawDirectories,
  ) => {
    for (final entry in rawDirectories.entries)
      entry.key as String: (entry.value as List)
          .map((raw) => Map<String, Object?>.from(raw as Map))
          .toList(growable: false),
  };

  Future<Map<String, Object?>> _scanCategoryRefreshDiff(Directory root) async {
    final key = _categoryScanSnapshotKey(root.path);
    final oldSnapshot =
        _categoryScanSnapshots[key] ?? _snapshotCategoryCache(root.path);
    return compute<Map<String, Object?>, Map<String, Object?>>(
      _scanAndDiffCategoryDirectoryTree,
      {
        'scanArguments': _categoryScanArguments(root),
        'oldDirectories': oldSnapshot,
      },
    );
  }

  Map<String, List<Map<String, Object?>>> _snapshotCategoryCache(
    String rootPath,
  ) {
    final prefix = _categoryScanPrefix();
    final normalizedRoot = _normalizedPath(rootPath);
    final snapshot = <String, List<Map<String, Object?>>>{};
    for (final entry in _directoryCache.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final path = entry.key.substring(prefix.length);
      final normalizedPath = _normalizedPath(path);
      if (normalizedPath != normalizedRoot &&
          !normalizedPath.startsWith('$normalizedRoot/')) {
        continue;
      }
      snapshot[path] = entry.value
          .map(
            (entity) => <String, Object?>{
              'path': entity.path,
              'isDirectory': entity is Directory,
            },
          )
          .toList();
    }
    return snapshot;
  }

  void _reportCurrentLocation(String path) {
    final rootPath = _drivePathFor(path);
    final normalizedRoot = normalizeSortPath(rootPath);
    widget.onPathChanged?.call(
      StorageTabLocation(
        path: path,
        driveId: _storageIdsByRoot[normalizedRoot] ?? 'path:$normalizedRoot',
        driveRoot: rootPath,
      ),
    );
  }

  SearchScope? _searchScope() {
    final currentPath = _dir?.path;
    if (currentPath == null) return null;
    final driveRoot = _drivePathFor(currentPath);
    final normalizedRoot = normalizeSortPath(driveRoot);
    final normalizedCurrent = normalizeSortPath(currentPath);
    final relativePath = normalizedCurrent == normalizedRoot
        ? ''
        : normalizedCurrent.startsWith('$normalizedRoot/')
        ? normalizedCurrent.substring(normalizedRoot.length + 1)
        : '';
    final category = widget.imageOnly
        ? SearchCategory.images
        : widget.documentOnly
        ? SearchCategory.documents
        : widget.audioOnly
        ? SearchCategory.audio
        : widget.archiveOnly
        ? SearchCategory.archives
        : null;

    return SearchScope.forLocation(
      driveId: _storageIdsByRoot[normalizedRoot] ?? 'path:$normalizedRoot',
      relativePath: relativePath,
      driveName:
          _storageNamesByRoot[normalizedRoot] ?? _storageDisplayName(driveRoot),
      folderName: _displayName(currentPath),
      category: category,
    );
  }

  bool _isImageFile(File file) {
    final extension = _fileExtension(_displayName(file.path)).toLowerCase();
    return FileTypeCategory.categoryForExtension(
          extension,
          categories: ref.read(fileTypeCategoriesProvider),
        ) ==
        'Image';
  }

  bool _isInSharedScanScope(String path) {
    final normalizedPath = _normalizedPath(path);
    final driveRoot = _normalizedPath(_drivePathFor(path));
    final relativePath = normalizedPath == driveRoot
        ? ''
        : normalizedPath.substring(driveRoot.length + 1);
    final settings = ref.read(appSettingsProvider);
    if (_isCategoryTab &&
        settings.hideAndroidFoldersInCategoryPages &&
        SharedStorageScanScope.isInsideAndroidFolder(relativePath)) {
      return false;
    }
    return SharedStorageScanScope.shouldDescendIntoRelativePath(relativePath);
  }

  bool _isPathVisible(
    String path, {
    required bool isDirectory,
    required bool showHiddenFiles,
  }) {
    final settings = ref.read(appSettingsProvider);
    return FileVisibility.shouldShow(
      path: path,
      isDirectory: isDirectory,
      showHiddenFiles: showHiddenFiles,
      blacklistedPaths: settings.blacklistedPaths,
      whitelistedPaths: settings.whitelistedPaths,
    );
  }

  List<String> _visibleImagePaths() => _items
      .whereType<File>()
      .where(_isImageFile)
      .map((file) => file.path)
      .toList();

  List<String> _visibleAudioFilePaths() {
    final extensions =
        ref
            .read(fileTypeCategoriesProvider)
            .where((category) => category.name == 'Audio')
            .firstOrNull
            ?.extensions
            .map(FileTypeCategory.normalizeExtension)
            .toSet() ??
        FileTypeCategory.defaults
            .where((category) => category.name == 'Audio')
            .first
            .extensions
            .toSet();
    return _items
        .whereType<File>()
        .where(
          (file) => extensions.contains(
            _fileExtension(_displayName(file.path)).toLowerCase(),
          ),
        )
        .map((file) => file.path)
        .toList();
  }

  List<String>? _audioQueuePathsFor(String path) {
    if (ref.read(fileSearchProvider(widget.searchSessionId)).isOpen) {
      return null;
    }
    if (widget.audioOnly) return _visibleAudioFilePaths();
    if (_dir == null ||
        normalizeSortPath(File(path).parent.path) !=
            normalizeSortPath(_dir!.path)) {
      return null;
    }
    return _visibleAudioFilePaths();
  }

  Future<bool> _containsImage(Directory directory) async {
    final cached = _imageContentCache[directory.path];
    if (cached != null) return cached;

    final settings = ref.read(appSettingsProvider);
    final pending = <Directory>[directory];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      if (!settings.showNomediaFiles &&
          await _isInsideNoMediaDirectory(current)) {
        continue;
      }
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (!_isInSharedScanScope(entity.path)) continue;
          if (!_isPathVisible(
            entity.path,
            isDirectory: entity is Directory,
            showHiddenFiles: settings.showHiddenFiles,
          )) {
            continue;
          }
          if (entity is File && _isImageFile(entity)) {
            _putBounded(_imageContentCache, directory.path, true, 4096);
            return true;
          }
          if (entity is Directory) pending.add(entity);
        }
      } on FileSystemException {
        continue;
      }
    }
    _putBounded(_imageContentCache, directory.path, false, 4096);
    return false;
  }

  Future<bool> _containsDocument(
    Directory directory,
    Set<String> documentExtensions,
  ) async {
    final sortedExtensions = documentExtensions.toList()..sort();
    final cacheKey =
        'documents:${_normalizedPath(directory.path)}:${sortedExtensions.join(',')}';
    final cached = _imageContentCache[cacheKey];
    if (cached != null) return cached;

    final settings = ref.read(appSettingsProvider);
    final pending = <Directory>[directory];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      if (!settings.showNomediaFiles &&
          await _isInsideNoMediaDirectory(current)) {
        continue;
      }
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (!_isInSharedScanScope(entity.path)) continue;
          final name = _displayName(entity.path);
          if (!_isPathVisible(
            entity.path,
            isDirectory: entity is Directory,
            showHiddenFiles: settings.showHiddenFiles,
          )) {
            continue;
          }
          if (entity is File &&
              documentExtensions.contains(_fileExtension(name).toLowerCase())) {
            _putBounded(_imageContentCache, cacheKey, true, 4096);
            return true;
          }
          if (entity is Directory) pending.add(entity);
        }
      } on FileSystemException {
        continue;
      }
    }
    _putBounded(_imageContentCache, cacheKey, false, 4096);
    return false;
  }

  Future<bool> _containsCategoryAudio(
    Directory directory,
    Set<String> audioExtensions,
  ) async {
    final sortedExtensions = audioExtensions.toList()..sort();
    final cacheKey =
        'audio:${_normalizedPath(directory.path)}:${sortedExtensions.join(',')}';
    final cached = _imageContentCache[cacheKey];
    if (cached != null) return cached;

    final settings = ref.read(appSettingsProvider);
    final pending = <Directory>[directory];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      if (!settings.showNomediaFiles &&
          await _isInsideNoMediaDirectory(current)) {
        continue;
      }
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (!_isInSharedScanScope(entity.path)) continue;
          final name = _displayName(entity.path);
          if (!_isPathVisible(
            entity.path,
            isDirectory: entity is Directory,
            showHiddenFiles: settings.showHiddenFiles,
          )) {
            continue;
          }
          if (entity is File &&
              audioExtensions.contains(_fileExtension(name).toLowerCase())) {
            _putBounded(_imageContentCache, cacheKey, true, 4096);
            return true;
          }
          if (entity is Directory) pending.add(entity);
        }
      } on FileSystemException {
        continue;
      }
    }
    _putBounded(_imageContentCache, cacheKey, false, 4096);
    return false;
  }

  Set<String> _categoryExtensions(String categoryName) =>
      ref
          .read(fileTypeCategoriesProvider)
          .where((category) => category.name == categoryName)
          .firstOrNull
          ?.extensions
          .map(FileTypeCategory.normalizeExtension)
          .toSet() ??
      const <String>{};

  Future<bool> _containsCategoryFiles(
    Directory directory,
    Set<String> extensions,
  ) async {
    final sortedExtensions = extensions.toList()..sort();
    final cacheKey =
        'archives:${_normalizedPath(directory.path)}:${sortedExtensions.join(',')}';
    final cached = _imageContentCache[cacheKey];
    if (cached != null) return cached;

    final settings = ref.read(appSettingsProvider);
    final pending = <Directory>[directory];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      if (!settings.showNomediaFiles &&
          await _isInsideNoMediaDirectory(current)) {
        continue;
      }
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (!_isInSharedScanScope(entity.path)) continue;
          final name = _displayName(entity.path);
          if (!_isPathVisible(
            entity.path,
            isDirectory: entity is Directory,
            showHiddenFiles: settings.showHiddenFiles,
          )) {
            continue;
          }
          if (entity is File &&
              extensions.contains(_fileExtension(name).toLowerCase())) {
            _putBounded(_imageContentCache, cacheKey, true, 4096);
            return true;
          }
          if (entity is Directory) pending.add(entity);
        }
      } on FileSystemException {
        continue;
      }
    }
    _putBounded(_imageContentCache, cacheKey, false, 4096);
    return false;
  }

  Future<void> _selectCategoryDrive(StorageDevice drive) async {
    _breadcrumbReturnPaths.clear();
    _categoryDriveSelected = true;
    _anchorPath = drive.path;
    _reportCurrentLocation(drive.path);
    await _loadRoot(drive.path);
  }

  Widget _buildCategoryDrivePicker() {
    final drives = _categoryDrives;
    if (drives.isEmpty) {
      return const Center(child: Text('No storage devices found'));
    }
    return Scrollbar(
      thumbVisibility: true,
      interactive: true,
      child: ListView.builder(
        itemCount: drives.length,
        itemBuilder: (context, index) {
          final drive = drives[index];
          return StorageEntryRow(
            leading: const Icon(Icons.sd_storage_outlined),
            content: MarqueeText(
              drive.name,
              style: Theme.of(context).textTheme.titleSmall,
              styleMode: MarqueeStyle.pauseAndLoop,
            ),
            onTap: () => unawaited(_selectCategoryDrive(drive)),
          );
        },
      ),
    );
  }

  /// Called by the shell to let this tab handle a back press.
  /// Returns true if the back was handled (e.g. navigated up), false to indicate
  /// the tab is at its root and did not handle the back.
  Future<bool> handleWillPop() async {
    final isAtTabRoot =
        _dir != null &&
        _anchorPath != null &&
        _normalizedPath(_dir!.path) == _normalizedPath(_anchorPath!);
    if (isAtTabRoot &&
        _copySession.sources.isNotEmpty &&
        _copySession.isPanelVisibleFor(widget.copySessionOwner)) {
      if (_copySession.step == _CopyPanelStep.chooseNonConflicting) {
        _copySession.setCancelMode(_CopyCancelMode.initial);
        return true;
      }
      if (_copySession.goBack()) return true;
      _cancelCopyMode();
      return true;
    }

    if (_isCategoryTab &&
        _categoryDriveSelected &&
        _dir != null &&
        _normalizedPath(_dir!.path) == _normalizedPath(_anchorPath ?? '')) {
      setState(() {
        _showCategoryDrivePicker = true;
        _categoryDriveSelected = false;
        _anchorPath = _categoryInitialPath;
        _selectionMode = false;
        _selected.clear();
      });
      final initialPath = _categoryInitialPath ?? _dir!.path;
      _reportCurrentLocation(initialPath);
      unawaited(_loadRoot(initialPath));
      return true;
    }
    if (_showBreadcrumbPath) {
      setState(() => _showBreadcrumbPath = false);
      return true;
    }

    if (_selectionMode) {
      setState(() {
        _selectionMode = false;
        _selected.clear();
      });
      return true;
    }
    if (_dir == null) return false;
    if (_breadcrumbReturnPaths.isNotEmpty) {
      final returnPath = _breadcrumbReturnPaths.removeLast();
      _beginScrollRestore(
        _ListScrollRestore(
          itemPath: _immediateChildPath(returnPath, _dir!.path),
          fallbackOffset:
              _lastKnownScrollOffsets[_normalizedPath(returnPath)] ?? 0,
        ),
      );
      _reportCurrentLocation(returnPath);
      _loadRoot(returnPath);
      return true;
    }
    // If we're at or above the tab's anchor/root, do not handle back here.
    if (_anchorPath != null && _dir!.path == _anchorPath) return false;
    final parent = _dir!.parent;
    if (parent.path == _dir!.path) return false; // filesystem root
    // Do not navigate above the anchor path
    if (_anchorPath != null &&
        parent.path != _anchorPath &&
        !parent.path.startsWith('${_anchorPath!}${Platform.pathSeparator}')) {
      return false;
    }
    // Navigate up one folder
    final currentPath = _dir!.path;
    _beginScrollRestore(
      _ListScrollRestore(
        itemPath: _immediateChildPath(parent.path, currentPath),
        fallbackOffset:
            _lastKnownScrollOffsets[_normalizedPath(parent.path)] ?? 0,
      ),
    );
    _reportCurrentLocation(parent.path);
    _loadRoot(parent.path);
    return true;
  }

  Future<void> _openEntity(FileSystemEntity e) async {
    try {
      if (await FileSystemEntity.type(e.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        FileChangeNotifier.instance.reportMissing(e.path);
        return;
      }
    } on FileSystemException {
      FileChangeNotifier.instance.reportMissing(e.path);
      return;
    }
    if (!mounted) return;
    if (_selectionMode) {
      // toggle selection
      final path = e.path;
      setState(() {
        if (_selected.contains(path)) {
          _selected.remove(path);
        } else {
          _selected.add(path);
        }
        if (_selected.isEmpty) {
          _selectionMode = false;
        }
      });
      return;
    }

    if (e is Directory) {
      _breadcrumbReturnPaths.clear();
      _beginTopScrollReset(e.path);
      _reportCurrentLocation(e.path);
      _loadRoot(e.path);
      return;
    }

    if (e is File) {
      unawaited(_openFileWithDetectedCategory(e));
    }
  }

  Future<void> _openFileWithDetectedCategory(File file) async {
    try {
      await ref.read(fileTypeCategoriesProvider.notifier).ready;
    } catch (error) {
      if (mounted) _message('Could not load file type categories: $error');
      return;
    }
    if (!mounted) return;
    await _showOpenWithApplications(
      file,
      widget.documentOnly ? 'Documents' : _categoryForFile(file),
      allowBuiltInHandlers: true,
    );
  }

  Future<void> _openImageThumbnail(File file) async {
    try {
      await ref.read(fileTypeCategoriesProvider.notifier).ready;
    } catch (error) {
      if (mounted) _message('Could not load file type categories: $error');
      return;
    }
    if (!mounted) return;
    final category = _categoryForFile(file);
    final extension = _fileExtension(_displayName(file.path)).toLowerCase();
    try {
      final savedDefault = ref.read(appSettingsProvider).useSavedDefaultApps
          ? await ref
                .read(defaultFileAppsProvider.notifier)
                .find(extension, category: category)
          : null;
      if (savedDefault == null) {
        TabsManager.instance.openImageViewer(
          file.path,
          imagePaths: _visibleImagePaths(),
        );
      } else {
        await _showOpenWithApplications(file, category);
      }
    } catch (error) {
      if (mounted) _message('Could not load the default app: $error');
    }
  }

  List<SortRule> _currentRules() =>
      ref.read(sortRulesProvider).asData?.value ?? const <SortRule>[];

  SortRule? _resolveRule(Iterable<SortRule> rules, String folderPath) {
    final drivePath = _drivePathFor(folderPath);
    final result = resolveEffectiveSortRule(
      rules: rules,
      drivePath: drivePath,
      driveId:
          _storageIdsByRoot[normalizeSortPath(drivePath)] ??
          'path:${normalizeSortPath(drivePath)}',
      folderPath: folderPath,
    );
    return result;
  }

  String _drivePathFor(String folderPath) {
    final normalizedFolder = normalizeSortPath(folderPath);
    final matchingRoots =
        _storageRootPaths
            .map(normalizeSortPath)
            .where(
              (root) =>
                  normalizedFolder == root ||
                  normalizedFolder.startsWith('$root/'),
            )
            .toList()
          ..sort((left, right) => right.length.compareTo(left.length));
    return matchingRoots.isNotEmpty
        ? matchingRoots.first
        : _anchorPath ?? folderPath;
  }

  String _volumeIdForPath(String path) {
    final drivePath = _drivePathFor(path);
    final normalizedDrive = normalizeSortPath(drivePath);
    return _storageIdsByRoot[normalizedDrive] ?? 'path:$normalizedDrive';
  }

  void _syncSortChoice(Iterable<SortRule> rules, String folderPath) {
    final rule = _resolveRule(rules, folderPath);
    _sortBy = switch (rule?.field) {
      SortField.dateModified => 'Date modified',
      SortField.size => 'Size',
      _ => 'Name',
    };
    _sortAscending = rule?.order != SortOrder.descending;
  }

  void _applyEffectiveSort(Iterable<SortRule> rules) {
    if (_dir == null || widget.imageOnly) return;
    _syncSortChoice(rules, _dir!.path);
    setState(() {
      _sortList(_items, _sortBy, _sortAscending);
    });
    _putBounded(_directoryCache, _directoryCacheKey(_dir!.path), _items, 128);
    _trimDirectoryCache();
  }

  Future<void> _saveSortRule({
    required SortScope scope,
    required String field,
    required bool ascending,
    bool recursive = false,
  }) async {
    final targetPath = switch (scope) {
      SortScope.all => null,
      SortScope.drive => _dir == null ? null : _drivePathFor(_dir!.path),
      SortScope.folder => _dir?.path,
    };
    if (scope != SortScope.all && targetPath == null) return;
    final drivePath = _dir == null ? null : _drivePathFor(_dir!.path);
    final targetDriveId = scope == SortScope.drive && drivePath != null
        ? _storageIdsByRoot[normalizeSortPath(drivePath)] ??
              'path:${normalizeSortPath(drivePath)}'
        : null;

    final rule = SortRule.create(
      scope: scope,
      targetPath: targetPath,
      targetDriveId: targetDriveId,
      recursive: recursive,
      field: switch (field) {
        'Date modified' => SortField.dateModified,
        'Size' => SortField.size,
        _ => SortField.name,
      },
      order: ascending ? SortOrder.ascending : SortOrder.descending,
    );
    if (scope != SortScope.folder && _dir != null) {
      final currentFolderPath = normalizeSortPath(_dir!.path);
      final currentFolderRule = _currentRules().where(
        (savedRule) =>
            savedRule.scope == SortScope.folder &&
            savedRule.targetPath != null &&
            normalizeSortPath(savedRule.targetPath!) == currentFolderPath,
      );
      for (final savedRule in currentFolderRule) {
        await ref.read(sortRulesProvider.notifier).delete(savedRule.id);
      }
    }
    await ref.read(sortRulesProvider.notifier).save(rule);
    // The rule may target a broader scope than the current folder. Resolve it
    // against the current path after persistence so the displayed choice and
    // ordering reflect the newly selected rule immediately.
    final rules = _currentRules();
    final effectiveRule = _dir == null ? null : _resolveRule(rules, _dir!.path);
    if (_dir != null && mounted) {
      _applyEffectiveSort(rules);
      _putBounded(_directoryCache, _directoryCacheKey(_dir!.path), _items, 128);
      _trimDirectoryCache();
    }
    final order = ascending ? 'Ascending' : 'Descending';
    final scopeDescription = switch (scope) {
      SortScope.all => 'for all storage',
      SortScope.drive => 'for this drive',
      SortScope.folder =>
        recursive ? 'for this folder and subfolders' : 'for this folder',
    };
    if (effectiveRule != null &&
        (effectiveRule.scope != scope ||
            effectiveRule.field != rule.field ||
            effectiveRule.order != rule.order)) {
      final effectiveField = switch (effectiveRule.field) {
        SortField.dateModified => 'Date modified',
        SortField.size => 'Size',
        SortField.name => 'Name',
      };
      final effectiveOrder = effectiveRule.order == SortOrder.ascending
          ? 'Ascending'
          : 'Descending';
      final effectiveScope = switch (effectiveRule.scope) {
        SortScope.all => 'global',
        SortScope.drive => 'drive-specific',
        SortScope.folder => 'folder-specific',
      };
      _message(
        'Saved $field - $order $scopeDescription; this folder still uses its $effectiveScope rule: $effectiveField - $effectiveOrder',
      );
    } else {
      _message('Sorted by $field - $order $scopeDescription');
    }
  }

  Future<void> _saveSortForStorageDrives({
    required String field,
    required bool ascending,
    required bool includeDrivesWithRules,
  }) async {
    if (_dir == null) return;

    final currentPath = normalizeSortPath(_dir!.path);
    final currentDrivePath = normalizeSortPath(_drivePathFor(_dir!.path));
    final drivePaths = <String>{
      ..._storageRootPaths.map(normalizeSortPath),
      currentDrivePath,
    };
    final savedRules = _currentRules();
    final targetDrivePaths = drivePaths.where((drivePath) {
      if (includeDrivesWithRules || drivePath == currentDrivePath) return true;
      return !savedRules.any((savedRule) {
        if (savedRule.targetPath == null ||
            normalizeSortPath(savedRule.targetPath!) != drivePath) {
          return false;
        }
        final isApplicableScope =
            savedRule.scope == SortScope.drive ||
            savedRule.scope == SortScope.folder;
        return isApplicableScope;
      });
    }).toSet();

    final folderRulePathsToDelete = <String>{
      ...targetDrivePaths,
      if (targetDrivePaths.contains(currentDrivePath)) currentPath,
    };
    for (final savedRule in savedRules) {
      if (savedRule.scope == SortScope.all ||
          (savedRule.scope == SortScope.folder &&
              savedRule.targetPath != null &&
              folderRulePathsToDelete.contains(
                normalizeSortPath(savedRule.targetPath!),
              ))) {
        await ref.read(sortRulesProvider.notifier).delete(savedRule.id);
      }
    }

    final sortField = switch (field) {
      'Date modified' => SortField.dateModified,
      'Size' => SortField.size,
      _ => SortField.name,
    };
    for (final drivePath in targetDrivePaths) {
      await ref
          .read(sortRulesProvider.notifier)
          .save(
            SortRule.create(
              scope: SortScope.drive,
              targetPath: drivePath,
              targetDriveId: _storageIdsByRoot[drivePath] ?? 'path:$drivePath',
              field: sortField,
              order: ascending ? SortOrder.ascending : SortOrder.descending,
            ),
          );
    }

    final rules = _currentRules();
    final effectiveRule = _resolveRule(rules, currentPath);
    if (mounted) _applyEffectiveSort(rules);

    final order = ascending ? 'Ascending' : 'Descending';
    final scopeDescription = includeDrivesWithRules
        ? 'for all storage drives'
        : 'for storage drives without a sorting rule';
    if (effectiveRule != null &&
        (effectiveRule.field != sortField ||
            effectiveRule.order !=
                (ascending ? SortOrder.ascending : SortOrder.descending))) {
      final effectiveField = switch (effectiveRule.field) {
        SortField.dateModified => 'Date modified',
        SortField.size => 'Size',
        SortField.name => 'Name',
      };
      final effectiveOrder = effectiveRule.order == SortOrder.ascending
          ? 'Ascending'
          : 'Descending';
      _message(
        'Saved $field - $order $scopeDescription; this folder still uses its more specific rule: $effectiveField - $effectiveOrder',
      );
    } else {
      _message('Sorted by $field - $order $scopeDescription');
    }
  }

  void _sortList(List<FileSystemEntity> items, String field, bool ascending) {
    final foldersFirst = ref.read(foldersFirstProvider);
    final metadataByPath = <String, Map<String, Object?>>{};
    if (items.isNotEmpty) {
      final parentPath = File(items.first.path).parent.path;
      metadataByPath.addAll(
        _folderSnapshots[_directoryCacheKey(parentPath)] ??
            const <String, Map<String, Object?>>{},
      );
      if (metadataByPath.isEmpty) {
        for (final snapshot in _categoryScanSnapshots.values) {
          final entries = snapshot[parentPath];
          if (entries == null) continue;
          for (final entry in entries) {
            final path = entry['path'];
            if (path is String) metadataByPath[path] = entry;
          }
          break;
        }
      }
    }

    items.sort((a, b) {
      final aIsDirectory = a is Directory;
      final bIsDirectory = b is Directory;
      if (foldersFirst && aIsDirectory != bIsDirectory) {
        return aIsDirectory ? -1 : 1;
      }

      int result;
      switch (field) {
        case 'Date modified':
          result = _modifiedForSort(
            a,
            metadataByPath,
          ).compareTo(_modifiedForSort(b, metadataByPath));
          break;
        case 'Size':
          result = _sizeForSort(
            a,
            metadataByPath,
          ).compareTo(_sizeForSort(b, metadataByPath));
          break;
        case 'Type':
          result = a.path
              .split('.')
              .last
              .toLowerCase()
              .compareTo(b.path.split('.').last.toLowerCase());
          break;
        default:
          result = compareStorageNames(
            _displayName(a.path),
            _displayName(b.path),
          );
      }
      return ascending ? result : -result;
    });
  }

  DateTime _modifiedForSort(
    FileSystemEntity entity,
    Map<String, Map<String, Object?>> metadataByPath,
  ) {
    final milliseconds = metadataByPath[entity.path]?['modified'];
    return milliseconds is int
        ? DateTime.fromMillisecondsSinceEpoch(milliseconds)
        : _modified(entity);
  }

  int _sizeForSort(
    FileSystemEntity entity,
    Map<String, Map<String, Object?>> metadataByPath,
  ) {
    final size = metadataByPath[entity.path]?['size'];
    return size is int ? size : _size(entity);
  }

  DateTime _modified(FileSystemEntity entity) {
    try {
      return entity.statSync().modified;
    } on FileSystemException {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  int _size(FileSystemEntity entity) {
    if (entity is! File) return 0;
    try {
      return entity.lengthSync();
    } on FileSystemException {
      return 0;
    }
  }

  void _message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _showSortMenu() async {
    if (_menuKey.currentContext == null) {
      _message('Sort menu is unavailable');
      return;
    }
    final options = <MapEntry<String, bool>>[
      MapEntry('Name', true),
      MapEntry('Name', false),
      MapEntry('Date modified', true),
      MapEntry('Date modified', false),
      MapEntry('Size', true),
      MapEntry('Size', false),
    ];
    final rules = _currentRules();
    final activeRule = _dir == null ? null : _resolveRule(rules, _dir!.path);
    final choice = await showContentMenuFromPopupEntries<int>(
      context: context,
      anchorKey: _menuKey,
      entries: [
        for (var i = 0; i < options.length; i++)
          PopupMenuItem(
            value: i,
            child: Text(
              '${options[i].key} - ${options[i].value ? 'Ascending' : 'Descending'}',
              style:
                  options[i].key == _sortBy &&
                      options[i].value == _sortAscending
                  ? const TextStyle(fontWeight: FontWeight.bold)
                  : null,
            ),
          ),
      ],
    );
    if (choice == null) return;
    if (!mounted) return;
    final option = options[choice];

    if (widget.imageOnly) {
      final sortAction = await showContentMenuFromPopupEntries<int>(
        context: context,
        anchorKey: _menuKey,
        entries: const [
          PopupMenuItem(value: 0, child: Text('Sort temporarily')),
          PopupMenuItem(value: 1, child: Text('Save sorting')),
        ],
      );
      if (sortAction == null || !mounted) return;
      if (sortAction == 1) {
        try {
          final preferences = await SharedPreferences.getInstance();
          final saved = await preferences.setString(
            _imageSortPreferenceKey,
            '${option.key}|${option.value ? 'ascending' : 'descending'}',
          );
          if (!saved) {
            _message('Could not save Images sorting');
            return;
          }
        } catch (error) {
          _message('Could not save Images sorting: $error');
          return;
        }
      }
      setState(() {
        _sortBy = option.key;
        _sortAscending = option.value;
        _sortList(_items, _sortBy, _sortAscending);
      });
      return;
    }

    final scopes = [SortScope.drive, SortScope.folder];
    final scopeChoice = await showContentMenuFromPopupEntries<int>(
      context: context,
      anchorKey: _menuKey,
      entries: [
        const PopupMenuItem(
          value: 0,
          child: Text('Apply to all storage drives'),
        ),
        for (var i = 0; i < scopes.length; i++)
          PopupMenuItem(
            value: i + 1,
            child: Text(
              scopes[i] == SortScope.drive
                  ? 'Apply to the current storage drive'
                  : 'Apply to the current folder',
              style: activeRule?.scope == scopes[i]
                  ? const TextStyle(fontWeight: FontWeight.bold)
                  : null,
            ),
          ),
      ],
    );
    if (scopeChoice == null) return;
    if (!mounted) return;

    try {
      if (scopeChoice == 0) {
        final allDriveChoice = await showContentMenuFromPopupEntries<int>(
          context: context,
          anchorKey: _menuKey,
          entries: const [
            PopupMenuItem(value: 0, child: Text('Apply to all storage drives')),
            PopupMenuItem(
              value: 1,
              child: Text('Apply to all storage drives without a sorting rule'),
            ),
          ],
        );
        if (allDriveChoice == null) return;
        await _saveSortForStorageDrives(
          field: option.key,
          ascending: option.value,
          includeDrivesWithRules: allDriveChoice == 0,
        );
        return;
      }

      final scope = scopes[scopeChoice - 1];
      if (scope == SortScope.folder && _hasSubfolders()) {
        final currentFolderRule = rules.where(
          (rule) =>
              rule.scope == SortScope.folder &&
              rule.targetPath == normalizeSortPath(_dir!.path),
        );
        final existingExactRule = currentFolderRule.isEmpty
            ? null
            : currentFolderRule.first;
        final recursiveChoice = await showContentMenuFromPopupEntries<int>(
          context: context,
          anchorKey: _menuKey,
          entries: [
            PopupMenuItem(
              value: 0,
              child: Text(
                'Apply to this folder only',
                style: existingExactRule?.recursive == false
                    ? const TextStyle(fontWeight: FontWeight.bold)
                    : null,
              ),
            ),
            PopupMenuItem(
              value: 1,
              child: Text(
                'Apply to all folders inside the current folder',
                style: existingExactRule?.recursive == true
                    ? const TextStyle(fontWeight: FontWeight.bold)
                    : null,
              ),
            ),
          ],
        );
        if (recursiveChoice == null) return;
        await _saveSortRule(
          scope: scope,
          field: option.key,
          ascending: option.value,
          recursive: recursiveChoice == 1,
        );
      } else {
        await _saveSortRule(
          scope: scope,
          field: option.key,
          ascending: option.value,
        );
      }
    } catch (_) {
      _message('Cannot sort: file details are unavailable');
    }
  }

  bool _hasSubfolders() =>
      _dir != null &&
      (_subfolderCache[_dir!.path] ??
          _items.any((entity) => entity is Directory));

  Future<void> _showFolderProperties(List<FileSystemEntity> entities) async {
    if (entities.isEmpty) {
      _message('No item is available for properties');
      return;
    }
    var bytes = 0;
    var folderCount = 0;
    var fileCount = 0;
    DateTime? modified;
    final visited = <String>{};
    Future<void> measure(
      FileSystemEntity entity, {
      bool countDirectory = true,
    }) async {
      final path = _normalizedPath(entity.path);
      if (!visited.add(path)) return;

      if (entity is Directory) {
        if (countDirectory) folderCount++;
        final date = (await entity.stat()).modified;
        final currentModified = modified;
        if (currentModified == null || date.isAfter(currentModified)) {
          modified = date;
        }
        await for (final child in entity.list(followLinks: false)) {
          if (child is Directory) {
            await measure(child);
          } else if (child is File) {
            await measure(child);
          }
        }
      } else if (entity is File) {
        fileCount++;
        bytes += await entity.length();
        final date = (await entity.stat()).modified;
        final currentModified = modified;
        if (currentModified == null || date.isAfter(currentModified)) {
          modified = date;
        }
      }
    }

    try {
      for (final entity in entities) {
        await measure(entity, countDirectory: entity is! Directory);
      }
      if (!mounted) return;
      final itemCount =
          '$folderCount folder${folderCount == 1 ? '' : 's'}, '
          '$fileCount file${fileCount == 1 ? '' : 's'}';
      if (entities.length == 1) {
        final item = entities.first;
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Properties'),
            content: Text(
              'Name: ${_displayName(item.path)}\nPath: ${item.path}\nItem count: $itemCount\nTotal size: ${formatBytes(bytes)}\nLast modified: ${modified == null ? 'Unavailable' : '${_dateLabel(modified!)} ${_timeLabel(modified!)}'}',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      } else {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Properties'),
            content: Text(
              '${entities.length} selected items\nItem count: $itemCount\nTotal size: ${formatBytes(bytes)}',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      }
      if (mounted) _message('Properties shown');
    } catch (_) {
      if (mounted) {
        _message(
          'Cannot read properties: permission denied or item unavailable',
        );
      }
    }
  }

  Future<void> _renameSelected() async {
    if (_selected.length > 1) {
      await _batchRenameSelected();
      return;
    }
    if (_selected.length != 1) {
      _message('Rename requires exactly one selected item');
      return;
    }
    final item = _items.where((e) => _selected.contains(e.path)).firstOrNull;
    if (item == null) {
      _message('Cannot rename: selected item is unavailable');
      return;
    }
    if (!await _isEntityAvailable(item.path)) {
      _message('Cannot rename: selected item is unavailable');
      return;
    }
    final name = await _promptForAvailableName(
      title: 'Rename',
      parentPath: item.parent.path,
      initialName: _displayName(item.path),
      allowedExistingPath: item.path,
    );
    if (name == null || !mounted) return;
    final target =
        '${item.parent.path}${item.parent.path.endsWith(Platform.pathSeparator) ? '' : Platform.pathSeparator}$name';
    if (target == item.path) return;
    try {
      if (item is File) {
        await item.rename(target);
      } else if (item is Directory) {
        await item.rename(target);
      } else {
        if (mounted) _message('Cannot rename: this item type is unsupported');
        return;
      }
      FileChangeNotifier.instance.publish([
        FileChange(
          kind: FileChangeKind.renamed,
          oldPath: item.path,
          newPath: target,
        ),
      ]);
      setState(() {
        _selected.clear();
        _selectionMode = false;
      });
      if (mounted) _message('Renamed to $name');
    } on FileSystemException catch (e) {
      if (mounted) {
        _message(
          e.osError?.errorCode == 13
              ? 'Permission denied'
              : 'Cannot rename: ${e.message}',
        );
      }
    }
  }

  Future<void> _batchRenameSelected() async {
    final selectedByPath = {for (final item in _items) item.path: item};
    final selectionOrder = _selected
        .map((path) => selectedByPath[path])
        .whereType<FileSystemEntity>()
        .toList();
    if (selectionOrder.length != _selected.length || _dir == null) {
      _message(
        'Cannot batch rename: one or more selected items are unavailable',
      );
      return;
    }

    final order = await _chooseBatchRenameOrder();
    if (!mounted || order == null) return;
    final scope = await _chooseBatchRenameScope();
    if (!mounted || scope == null) return;

    final baseName = await _promptBatchText(
      title: 'Batch rename',
      label: 'Base name',
      help: 'The item number is appended to this name in the chosen order.',
    );
    if (!mounted || baseName == null) return;
    if (baseName.trim().isEmpty || !_isValidNewName(baseName)) {
      _message('Cannot batch rename: enter a valid base name');
      return;
    }

    String? extension;
    if (scope == _BatchRenameScope.nameAndExtension) {
      extension = await _promptBatchText(
        title: 'New extension',
        label: 'Extension',
        help: 'Enter an extension such as jpg. Do not include the leading dot.',
      );
      if (!mounted || extension == null) return;
      extension = extension.trim().replaceFirst(RegExp(r'^\.'), '');
      if (extension.isEmpty ||
          extension.contains('/') ||
          extension.contains('\\')) {
        _message('Cannot batch rename: enter a valid extension');
        return;
      }
    }

    final orderedItems = order == _BatchRenameOrder.selection
        ? selectionOrder
        : _items.where((item) => _selected.contains(item.path)).toList();
    final entries = <_BatchRenameEntry>[];
    for (var index = 0; index < orderedItems.length; index++) {
      final item = orderedItems[index];
      final oldName = _displayName(item.path);
      final fileExtension = item is File
          ? scope == _BatchRenameScope.nameOnly
                ? _fileExtension(oldName)
                : '.$extension'
          : '';
      entries.add(
        _BatchRenameEntry(
          source: item,
          oldName: oldName,
          targetName: '$baseName${index + 1}$fileExtension',
        ),
      );
    }

    while (mounted) {
      final collisions = await _findBatchRenameCollisions(entries);
      final decision = await _showBatchRenamePreview(entries, collisions);
      if (!mounted || decision == null) return;
      if (collisions.isNotEmpty) {
        if (decision != true) return;
        final resolved = await _resolveBatchRenameCollisions(
          entries,
          collisions,
        );
        if (!mounted || !resolved) return;
        continue;
      }
      if (decision != true) return;
      await _applyBatchRename(entries);
      return;
    }
  }

  Future<_BatchRenameOrder?> _chooseBatchRenameOrder() =>
      showDialog<_BatchRenameOrder>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Number items in'),
          content: const Text(
            'Choose the order used to assign numbers across files and folders.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _BatchRenameOrder.selection),
              child: const Text('Selection order'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _BatchRenameOrder.currentSort),
              child: const Text('Current sort order'),
            ),
          ],
        ),
      );

  Future<_BatchRenameScope?>
  _chooseBatchRenameScope() => showDialog<_BatchRenameScope>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Rename scope'),
      content: const Text(
        'Choose whether files keep their extensions or receive a new extension.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.pop(dialogContext, _BatchRenameScope.nameOnly),
          child: const Text('Name only'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.pop(dialogContext, _BatchRenameScope.nameAndExtension),
          child: const Text('Name and extension'),
        ),
      ],
    ),
  );

  Future<String?> _promptBatchText({
    required String title,
    required String label,
    required String help,
  }) => showNameEntryDialog(
    context,
    title: title,
    fieldLabel: label,
    actionLabel: 'Continue',
    extensionNote: help,
  );

  Future<List<_BatchRenameCollision>> _findBatchRenameCollisions(
    List<_BatchRenameEntry> entries,
  ) async {
    final activeEntries = entries.where((entry) => !entry.skipped).toList();
    final selectedPaths = activeEntries
        .map((entry) => entry.source.path)
        .toSet();
    final collisions = <_BatchRenameCollision>[];
    final plannedNames = <String, _BatchRenameEntry>{};

    for (final entry in activeEntries) {
      final prior = plannedNames.entries.where(
        (planned) => _sameFileName(planned.key, entry.targetName),
      );
      if (prior.isNotEmpty) {
        collisions.add(
          _BatchRenameCollision(
            entry: entry,
            occupantName: prior.first.value.oldName,
            isDuplicatePlan: true,
          ),
        );
        continue;
      }
      plannedNames[entry.targetName] = entry;

      final targetPath = _targetPath(_dir!.path, entry.targetName);
      final existing = await _entityAtPath(targetPath);
      if (existing == null || selectedPaths.contains(existing.path)) continue;
      if (entry.overwrite) continue;
      collisions.add(
        _BatchRenameCollision(
          entry: entry,
          occupantName: _displayName(existing.path),
        ),
      );
    }
    return collisions;
  }

  Future<bool?> _showBatchRenamePreview(
    List<_BatchRenameEntry> entries,
    List<_BatchRenameCollision> collisions,
  ) => showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(
        collisions.isEmpty
            ? 'Review batch rename'
            : '${collisions.length} name collision${collisions.length == 1 ? '' : 's'} found',
      ),
      content: SizedBox(
        width: 460,
        height: 360,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (collisions.isNotEmpty)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text(
                  'Nothing has been renamed. Resolve collisions or cancel the whole batch.',
                ),
              ),
            Expanded(
              child: Scrollbar(
                controller: _batchRenamePreviewController,
                thumbVisibility: true,
                interactive: true,
                child: ListView.builder(
                  controller: _batchRenamePreviewController,
                  itemCount: entries.length,
                  itemBuilder: (context, index) {
                    final entry = entries[index];
                    final collision = collisions
                        .where((item) => identical(item.entry, entry))
                        .firstOrNull;
                    final detail = entry.skipped
                        ? 'Skipped'
                        : collision != null
                        ? collision.isDuplicatePlan
                              ? 'Also assigned to ${collision.occupantName}'
                              : 'Conflicts with ${collision.occupantName}'
                        : entry.overwrite
                        ? 'Will overwrite existing item'
                        : null;
                    return ListTile(
                      dense: true,
                      title: Text(
                        '${entry.oldName}  →  ${entry.skipped ? 'Skip' : entry.targetName}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: detail == null ? null : Text(detail),
                      textColor: collision == null
                          ? null
                          : Theme.of(context).colorScheme.error,
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(collisions.isEmpty ? 'Cancel' : 'Cancel whole rename'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(
            collisions.isEmpty ? 'Rename items' : 'Resolve collisions',
          ),
        ),
      ],
    ),
  );

  Future<bool> _resolveBatchRenameCollisions(
    List<_BatchRenameEntry> entries,
    List<_BatchRenameCollision> collisions,
  ) async {
    final allCanOverwrite = collisions.every(
      (collision) => !collision.isDuplicatePlan,
    );
    final choice = await showDialog<_BatchCollisionChoice>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('${collisions.length} collisions need a decision'),
        content: SizedBox(
          width: 420,
          height: 280,
          child: Scrollbar(
            controller: _batchRenameCollisionController,
            thumbVisibility: true,
            interactive: true,
            child: ListView(
              controller: _batchRenameCollisionController,
              children: collisions
                  .map(
                    (collision) => ListTile(
                      dense: true,
                      title: Text(
                        '${collision.entry.oldName}  →  ${collision.entry.targetName}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        collision.isDuplicatePlan
                            ? 'Duplicates another generated name'
                            : 'Already exists: ${collision.occupantName}',
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.pop(dialogContext, _BatchCollisionChoice.cancel),
            child: const Text('Cancel whole rename'),
          ),
          if (collisions.length > 1) ...[
            if (allCanOverwrite)
              TextButton(
                onPressed: () => Navigator.pop(
                  dialogContext,
                  _BatchCollisionChoice.overwrite,
                ),
                child: const Text('Overwrite all'),
              ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _BatchCollisionChoice.rename),
              child: const Text('Choose names for all'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _BatchCollisionChoice.skip),
              child: const Text('Skip all'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(
                dialogContext,
                _BatchCollisionChoice.resolveOneByOne,
              ),
              child: const Text('Resolve individually'),
            ),
          ] else ...[
            if (!collisions.single.isDuplicatePlan)
              TextButton(
                onPressed: () => Navigator.pop(
                  dialogContext,
                  _BatchCollisionChoice.overwrite,
                ),
                child: const Text('Overwrite'),
              ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _BatchCollisionChoice.rename),
              child: const Text('Choose a different name'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _BatchCollisionChoice.skip),
              child: const Text('Skip item'),
            ),
          ],
        ],
      ),
    );
    if (!mounted || choice == null || choice == _BatchCollisionChoice.cancel) {
      return false;
    }

    switch (choice) {
      case _BatchCollisionChoice.cancel:
        return false;
      case _BatchCollisionChoice.overwrite:
        for (final collision in collisions) {
          if (collision.isDuplicatePlan) return false;
          collision.entry.overwrite = true;
        }
      case _BatchCollisionChoice.skip:
        for (final collision in collisions) {
          collision.entry.skipped = true;
        }
      case _BatchCollisionChoice.rename:
        for (final collision in collisions) {
          final accepted = await _chooseDifferentBatchName(
            collision.entry,
            entries,
          );
          if (!accepted) return false;
        }
      case _BatchCollisionChoice.resolveOneByOne:
        for (final collision in collisions) {
          if (collision.entry.skipped) continue;
          final itemChoice = await _chooseSingleBatchCollision(collision);
          if (!mounted ||
              itemChoice == null ||
              itemChoice == _BatchCollisionChoice.cancel) {
            return false;
          }
          switch (itemChoice) {
            case _BatchCollisionChoice.overwrite:
              if (collision.isDuplicatePlan) return false;
              collision.entry.overwrite = true;
            case _BatchCollisionChoice.rename:
              if (!await _chooseDifferentBatchName(collision.entry, entries)) {
                return false;
              }
            case _BatchCollisionChoice.skip:
              collision.entry.skipped = true;
            case _BatchCollisionChoice.cancel:
            case _BatchCollisionChoice.resolveOneByOne:
              return false;
          }
        }
    }
    return true;
  }

  Future<_BatchCollisionChoice?> _chooseSingleBatchCollision(
    _BatchRenameCollision collision,
  ) => showDialog<_BatchCollisionChoice>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('Name already exists: ${collision.entry.targetName}'),
      content: Text(
        collision.isDuplicatePlan
            ? 'Another selected item has the same generated name.'
            : 'This name is used by ${collision.occupantName}.',
      ),
      actions: [
        TextButton(
          onPressed: () =>
              Navigator.pop(dialogContext, _BatchCollisionChoice.cancel),
          child: const Text('Cancel whole rename'),
        ),
        if (!collision.isDuplicatePlan)
          TextButton(
            onPressed: () =>
                Navigator.pop(dialogContext, _BatchCollisionChoice.overwrite),
            child: const Text('Overwrite'),
          ),
        TextButton(
          onPressed: () =>
              Navigator.pop(dialogContext, _BatchCollisionChoice.rename),
          child: const Text('Choose a different name'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.pop(dialogContext, _BatchCollisionChoice.skip),
          child: const Text('Skip item'),
        ),
      ],
    ),
  );

  Future<bool> _chooseDifferentBatchName(
    _BatchRenameEntry entry,
    List<_BatchRenameEntry> entries,
  ) async {
    while (mounted) {
      final name = await _promptBatchText(
        title: 'Choose a different name',
        label: 'New name for ${entry.oldName}',
        help: 'Enter the complete new name, including its extension if needed.',
      );
      if (!mounted || name == null) return false;
      if (!_isValidNewName(name) || name.trim().isEmpty) {
        _message('Cannot rename: enter a valid name');
        continue;
      }
      final targetPath = _targetPath(_dir!.path, name);
      final collidesWithPlan = entries.any(
        (other) =>
            !identical(other, entry) &&
            !other.skipped &&
            _sameFileName(other.targetName, name),
      );
      final existing = await _entityAtPath(targetPath);
      final selectedSourcePaths = entries
          .map((item) => item.source.path)
          .toSet();
      final collidesWithOutside =
          existing != null && !selectedSourcePaths.contains(existing.path);
      if (collidesWithPlan || collidesWithOutside) {
        _message(
          collidesWithPlan
              ? 'Cannot use "$name": another item is assigned that name.'
              : 'Cannot use "$name": it already exists in this folder.',
        );
        continue;
      }
      entry.targetName = name;
      entry.overwrite = false;
      return true;
    }
    return false;
  }

  Future<void> _applyBatchRename(List<_BatchRenameEntry> entries) async {
    final active = entries.where((entry) => !entry.skipped).toList();
    final stagedPaths = <_BatchRenameEntry, String>{};
    final results = <_BatchRenameResult>[];
    final selectedPaths = entries.map((entry) => entry.source.path).toSet();

    for (final entry in active) {
      try {
        final temporaryPath = await _uniqueSiblingPath(
          _dir!.path,
          'batch-rename',
        );
        await entry.source.rename(temporaryPath);
        stagedPaths[entry] = temporaryPath;
      } on FileSystemException catch (error) {
        results.add(
          _BatchRenameResult(
            entry: entry,
            status: 'Failed',
            error: error.message,
          ),
        );
      } catch (error) {
        results.add(
          _BatchRenameResult(entry: entry, status: 'Failed', error: '$error'),
        );
      }
    }

    for (final entry in active) {
      final temporaryPath = stagedPaths[entry];
      if (temporaryPath == null) continue;
      final targetPath = _targetPath(_dir!.path, entry.targetName);
      String? backupPath;
      try {
        final existing = await _entityAtPath(targetPath);
        if (existing != null) {
          if (!entry.overwrite || selectedPaths.contains(existing.path)) {
            throw FileSystemException(
              'The destination became occupied during batch rename',
              targetPath,
            );
          }
          backupPath = await _uniqueSiblingPath(_dir!.path, 'batch-overwrite');
          await existing.rename(backupPath);
        }
        await _renamePath(temporaryPath, targetPath);
        stagedPaths.remove(entry);
        if (backupPath != null) {
          try {
            await _deletePath(backupPath);
          } catch (error) {
            results.add(
              _BatchRenameResult(
                entry: entry,
                status: 'Renamed; cleanup warning',
                error: 'Could not remove overwritten item backup: $error',
              ),
            );
            continue;
          }
        }
        results.add(_BatchRenameResult(entry: entry, status: 'Renamed'));
      } on FileSystemException catch (error) {
        if (backupPath != null) {
          try {
            await _renamePath(backupPath, targetPath);
          } catch (restoreError) {
            results.add(
              _BatchRenameResult(
                entry: entry,
                status: 'Failed; restore failed',
                error:
                    '${error.message}; could not restore overwritten item: $restoreError',
              ),
            );
            continue;
          }
        }
        results.add(
          _BatchRenameResult(
            entry: entry,
            status: 'Failed',
            error: error.message,
          ),
        );
      } catch (error) {
        if (backupPath != null) {
          try {
            await _renamePath(backupPath, targetPath);
          } catch (restoreError) {
            results.add(
              _BatchRenameResult(
                entry: entry,
                status: 'Failed; restore failed',
                error:
                    '$error; could not restore overwritten item: $restoreError',
              ),
            );
            continue;
          }
        }
        results.add(
          _BatchRenameResult(entry: entry, status: 'Failed', error: '$error'),
        );
      }
    }

    for (final entry in entries.where((item) => item.skipped)) {
      results.add(_BatchRenameResult(entry: entry, status: 'Skipped'));
    }
    for (final entry in stagedPaths.keys.toList()) {
      try {
        final originalPath = entry.source.path;
        if (await FileSystemEntity.type(originalPath, followLinks: false) ==
            FileSystemEntityType.notFound) {
          await _renamePath(stagedPaths[entry]!, originalPath);
        }
      } catch (_) {}
    }

    if (_dir != null && mounted) {
      final successfulSources = results
          .where((result) => result.status.startsWith('Renamed'))
          .map((result) => result.entry.source.path)
          .toSet();
      FileChangeNotifier.instance.publish([
        for (final result in results.where(
          (result) => result.status.startsWith('Renamed'),
        ))
          FileChange(
            kind: FileChangeKind.renamed,
            oldPath: result.entry.source.path,
            newPath: _targetPath(_dir!.path, result.entry.targetName),
          ),
      ]);
      setState(() {
        _selected.removeWhere(successfulSources.contains);
        if (_selected.isEmpty) _selectionMode = false;
      });
      await _loadRoot(_dir!.path, forceRefresh: true);
    }
    if (mounted) await _showBatchRenameResults(results);
  }

  Future<void> _showBatchRenameResults(
    List<_BatchRenameResult> results,
  ) => showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Batch rename results'),
      content: SizedBox(
        width: 460,
        height: 360,
        child: Scrollbar(
          controller: _batchRenameResultsController,
          thumbVisibility: true,
          interactive: true,
          child: ListView.builder(
            controller: _batchRenameResultsController,
            itemCount: results.length,
            itemBuilder: (context, index) {
              final result = results[index];
              return ListTile(
                dense: true,
                title: Text(
                  '${result.entry.oldName}  →  ${result.status == 'Skipped' ? 'Skipped' : result.entry.targetName}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: result.error == null ? null : Text(result.error!),
                leading: Icon(
                  result.status.startsWith('Renamed')
                      ? Icons.check_circle_outline
                      : result.status == 'Skipped'
                      ? Icons.skip_next
                      : Icons.error_outline,
                ),
              );
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('Close'),
        ),
      ],
    ),
  );

  Future<void> _showCreateMenu() async {
    if (_menuKey.currentContext == null) {
      _message('Create menu is unavailable');
      return;
    }
    final choice = await showContentMenuFromPopupEntries<String>(
      context: context,
      anchorKey: _menuKey,
      entries: const [
        PopupMenuItem(value: 'file', child: Text('File')),
        PopupMenuItem(value: 'folder', child: Text('Folder')),
      ],
    );
    if (!mounted || choice == null) return;
    if (_dir == null) {
      _message('Cannot create: current folder is unavailable');
      return;
    }
    if (choice == 'file') {
      await _createFile();
    } else {
      await _createFolder();
    }
  }

  Future<String?> _promptForNewName({
    required String title,
    required String extensionNote,
    String initialName = '',
  }) async {
    return showNameEntryDialog(
      context,
      title: title,
      extensionNote: extensionNote,
      initialName: initialName,
    );
  }

  Future<String?> _promptForAvailableName({
    required String title,
    required String parentPath,
    required String initialName,
    String? allowedExistingPath,
  }) async {
    final name = await _promptForNewName(
      title: title,
      extensionNote: '',
      initialName: initialName,
    );
    if (!mounted || name == null) return null;
    if (!_isValidNewName(name)) {
      _message('Cannot rename: enter a valid name');
      return null;
    }
    final target =
        '$parentPath${parentPath.endsWith(Platform.pathSeparator) ? '' : Platform.pathSeparator}$name';
    if (target != allowedExistingPath &&
        await FileSystemEntity.type(target, followLinks: false) !=
            FileSystemEntityType.notFound) {
      _message('Cannot rename: a file with this name already exists');
      return null;
    }
    return name;
  }

  bool _isValidNewName(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\\');

  Future<void> _createFile() async {
    final name = await _promptForNewName(
      title: 'Create File',
      extensionNote:
          'If you do not specify an extension, the file will be created as a .txt file.',
    );
    if (!mounted || name == null) return;
    if (!_isValidNewName(name)) {
      _message('Cannot create file: enter a valid file name');
      return;
    }

    final hasExtension =
        name.lastIndexOf('.') > 0 && name.lastIndexOf('.') < name.length - 1;
    final fileName = hasExtension ? name : '$name.txt';
    final file = File('${_dir!.path}${Platform.pathSeparator}$fileName');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      if (mounted) {
        _message(
          'A file named "$fileName" already exists in this folder. Choose a different name.',
        );
      }
      return;
    }
    try {
      await file.create(exclusive: true);
      FileChangeNotifier.instance.publish([
        FileChange(kind: FileChangeKind.created, path: file.path),
      ]);
      if (mounted) _message('Created file $fileName');
    } on FileSystemException catch (error) {
      if (mounted) {
        _message(
          error.osError?.errorCode == 13
              ? 'Permission denied'
              : 'Cannot create file: ${error.message}',
        );
      }
    }
  }

  Future<void> _createFolder() async {
    final name = await _promptForNewName(
      title: 'Create Folder',
      extensionNote: '',
    );
    if (!mounted || name == null) return;
    if (!_isValidNewName(name)) {
      _message('Cannot create folder: enter a valid folder name');
      return;
    }

    final directory = Directory('${_dir!.path}${Platform.pathSeparator}$name');
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      if (mounted) {
        _message(
          'A folder named "$name" already exists in this folder. Choose a different name.',
        );
      }
      return;
    }
    try {
      await directory.create();
      FileChangeNotifier.instance.publish([
        FileChange(kind: FileChangeKind.created, path: directory.path),
      ]);
      if (mounted) _message('Created folder $name');
    } on FileSystemException catch (error) {
      if (mounted) {
        _message(
          error.osError?.errorCode == 13
              ? 'Permission denied'
              : 'Cannot create folder: ${error.message}',
        );
      }
    }
  }

  bool _hasSelectedPendingCopySource() {
    if (_copySession.sources.isEmpty ||
        !_copySession.isPanelVisibleFor(widget.copySessionOwner)) {
      return false;
    }
    final pendingPaths = _copySession.sources
        .map((source) => _normalizedPath(source.path))
        .toSet();
    return _selected.any((path) {
      final selectedPath = _normalizedPath(path);
      return pendingPaths.any(
        (pendingPath) => Platform.isWindows
            ? pendingPath.toLowerCase() == selectedPath.toLowerCase()
            : pendingPath == selectedPath,
      );
    });
  }

  List<PopupMenuEntry<String>> _menuItems() {
    if (_selectionMode && _selected.isNotEmpty) {
      final allItemsSelected =
          _displayItems.isNotEmpty &&
          _displayItems.every((item) => _selected.contains(item.path));
      final entries = <PopupMenuEntry<String>>[
        if (_selected.length == 2)
          const PopupMenuItem(value: 'compare', child: Text('Compare')),
        PopupMenuItem(
          value: 'select_all',
          child: Text(allItemsSelected ? 'Unselect All' : 'Select All'),
        ),
        if (_selectedCompressionItems().length == _selected.length)
          const PopupMenuItem(value: 'compress', child: Text('Compress')),
        const PopupMenuItem(value: 'share', child: Text('Share')),
        const PopupMenuItem(value: 'rename', child: Text('Rename')),
        PopupMenuItem(
          value: 'copy',
          enabled: _copySession.sources.isEmpty,
          child: const Text('Copy'),
        ),
        PopupMenuItem(
          value: 'cut',
          enabled: _copySession.sources.isEmpty,
          child: const Text('Cut'),
        ),
        PopupMenuItem(
          value: 'delete',
          enabled: !_hasSelectedPendingCopySource(),
          child: const Text('Delete'),
        ),
        const PopupMenuItem(value: 'properties', child: Text('Properties')),
      ];
      final selectedArchiveFiles = _selectedArchiveFiles();
      if (selectedArchiveFiles.length == _selected.length) {
        entries.insertAll(0, const [
          PopupMenuItem(value: 'extract_here', child: Text('Extract here')),
          PopupMenuItem(value: 'extract_to', child: Text('Extract to...')),
        ]);
      }
      if (_selected.length == 1) {
        final selectedPath = _selected.first;
        final selectedItem = _items
            .where((item) => item.path == selectedPath)
            .firstOrNull;
        if (selectedItem != null) {
          final isInQuickAccess =
              ref
                  .read(quickAccessProvider)
                  .asData
                  ?.value
                  .any((item) => item.path == selectedPath) ??
              false;
          entries.insert(
            0,
            PopupMenuItem(
              value: 'quick_access',
              child: Text(
                isInQuickAccess
                    ? 'Remove from Quick Access'
                    : 'Add to Quick Access',
              ),
            ),
          );
        }
        if (selectedItem is File) {
          entries.insert(
            1,
            const PopupMenuItem(value: 'open_as', child: Text('Open as')),
          );
        }
      }
      return entries;
    }
    return [
      const PopupMenuItem(value: 'select', child: Text('Select')),
      const PopupMenuItem(value: 'select_all', child: Text('Select All')),
      const PopupMenuItem(value: 'sort', child: Text('Sort by')),
      if (!widget.imageOnly)
        const PopupMenuItem(value: 'create', child: Text('Create')),
    ];
  }

  void _handleMenu(String value) {
    switch (value) {
      case 'compare':
        final itemsByPath = {for (final item in _items) item.path: item};
        final selectedItems = _selected
            .map((path) => itemsByPath[path])
            .whereType<FileSystemEntity>()
            .toList(growable: false);
        if (selectedItems.length != 2) {
          _message('One or more selected items are no longer available.');
          break;
        }
        final left = selectedItems[0];
        final right = selectedItems[1];
        if ((left is Directory) != (right is Directory) ||
            left is! File && left is! Directory ||
            right is! File && right is! Directory) {
          _message('Select two files or two folders.');
          break;
        }
        TabsManager.instance.openComparerTab(
          left: left is Directory
              ? ComparerSource.folder(left.path)
              : ComparerSource.file(left.path),
          right: right is Directory
              ? ComparerSource.folder(right.path)
              : ComparerSource.file(right.path),
        );
        break;
      case 'select':
        setState(() => _selectionMode = true);
        _message('Selection mode enabled');
        break;
      case 'select_all':
        final allItemsSelected =
            _displayItems.isNotEmpty &&
            _displayItems.every((item) => _selected.contains(item.path));
        setState(() {
          if (allItemsSelected) {
            _selected.clear();
            _selectionMode = false;
          } else {
            _selectionMode = true;
            _selected.addAll(_displayItems.map((e) => e.path));
          }
        });
        _message(
          allItemsSelected
              ? 'Selection cleared'
              : '${_displayItems.length} items selected',
        );
        break;
      case 'hidden':
        final showHidden = !ref.read(appSettingsProvider).showHiddenFiles;
        ref
            .read(appSettingsProvider.notifier)
            .setShowHiddenFiles(showHidden)
            .then((_) {
              if (mounted) {
                _message(
                  showHidden
                      ? 'Show hidden files enabled'
                      : 'Show hidden files disabled',
                );
              }
            })
            .catchError((Object error) {
              if (mounted) _message('Could not save setting: $error');
            });
        break;
      case 'sort':
        _showSortMenu();
        break;
      case 'create':
        _showCreateMenu();
        break;
      case 'properties':
        _showFolderProperties(
          _selectionMode
              ? _items.where((e) => _selected.contains(e.path)).toList()
              : (_dir == null ? [] : [_dir!]),
        );
        break;
      case 'quick_access':
        _toggleSelectedQuickAccess();
        break;
      case 'share':
        unawaited(_shareSelectedFiles());
        break;
      case 'delete':
        if (_hasSelectedPendingCopySource()) {
          _message('Cannot delete an item with a pending copy or move');
          break;
        }
        _deleteSelected();
        break;
      case 'rename':
        _renameSelected();
        break;
      case 'open_as':
        _showOpenAsCategories();
        break;
      case 'extract_here':
        if (_dir != null) {
          unawaited(_extractSelectedArchives(_dir!.path));
        }
        break;
      case 'extract_to':
        unawaited(_extractSelectedArchivesToPickedFolder());
        break;
      case 'compress':
        unawaited(_compressSelectedItems());
        break;
      case 'copy':
      case 'cut':
        final itemsByPath = {for (final item in _items) item.path: item};
        final sources = _selected
            .map((path) => itemsByPath[path])
            .whereType<FileSystemEntity>()
            .toList();
        final isCut = value == 'cut';
        if (sources.isEmpty) {
          _message(
            '${isCut ? 'Cut' : 'Copy'} is not available: no items are selected',
          );
          break;
        }

        setState(() {
          _selected.clear();
          _selectionMode = false;
        });
        _copySession.setSources(sources, cut: isCut);
        break;
    }
  }

  Future<void> _shareSelectedFiles() async {
    final selectedItems = _items
        .where((item) => _selected.contains(item.path))
        .toList(growable: false);
    if (selectedItems.length != _selected.length) {
      _message('Cannot share: one or more selected items are unavailable');
      return;
    }
    if (selectedItems.any((item) => item is! File)) {
      _message('Cannot share folders. Select files only.');
      return;
    }

    try {
      await ref
          .read(shareRepositoryProvider)
          .shareFiles(
            selectedItems.cast<File>().map((file) => file.path).toList(),
          );
      if (!mounted) return;
      setState(() {
        _selected.clear();
        _selectionMode = false;
      });
    } on PlatformException catch (error) {
      if (mounted) {
        _message(
          'Could not share selected files: ${error.message ?? error.code}',
        );
      }
    } catch (error) {
      if (mounted) _message('Could not share selected files: $error');
    }
  }

  List<File> _selectedArchiveFiles() {
    final selectedItems = _items
        .where((item) => _selected.contains(item.path))
        .toList(growable: false);
    if (selectedItems.length != _selected.length ||
        selectedItems.any((item) => item is! File)) {
      return const [];
    }
    final files = selectedItems.cast<File>();
    if (files.any((file) => _categoryForFile(file) != 'Archives')) {
      return const [];
    }
    return files;
  }

  List<FileSystemEntity> _selectedCompressionItems() {
    final selectedItems = _items
        .where((item) => _selected.contains(item.path))
        .toList(growable: false);
    if (selectedItems.length != _selected.length ||
        selectedItems.any((item) => item is! File && item is! Directory)) {
      return const [];
    }
    return selectedItems;
  }

  Future<void> _compressSelectedItems() async {
    final directory = _dir;
    final items = _selectedCompressionItems();
    if (directory == null || items.isEmpty) {
      _message('Compress is not available: select files or folders first');
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final outcome = await showDialog<ArchiveCompressionOutcome>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ArchiveCompressionDialog(
        sourcePaths: items.map((item) => item.path).toList(growable: false),
        destinationPath: directory.path,
        onBackgroundComplete: (result) async {
          final outputParent = result.outputPath.replaceFirst(
            RegExp(r'[/\\][^/\\]+$'),
            '',
          );
          if (result.error == null &&
              !result.cancelled &&
              result.outputPath.isNotEmpty) {
            FileChangeNotifier.instance.publish([
              FileChange(kind: FileChangeKind.created, path: result.outputPath),
            ]);
          }
          String? refreshError;
          try {
            await StorageTabState.refreshMountedDirectories({
              directory.path,
              outputParent,
            });
          } catch (error) {
            refreshError = 'Could not refresh after compression: $error';
          }
          final message = [
            if (result.error != null) result.error!,
            if (result.error == null)
              result.cancelled
                  ? 'Compression cancelled'
                  : 'Compression complete: ${_displayName(result.outputPath)}',
            ?refreshError,
          ].join('\n');
          messenger.showSnackBar(SnackBar(content: Text(message)));
        },
      ),
    );
    if (!mounted || outcome == null) return;
    if (outcome.runningInBackground) {
      setState(() {
        _selected.clear();
        _selectionMode = false;
      });
      return;
    }
    final outputParent = outcome.outputPath.replaceFirst(
      RegExp(r'[/\\][^/\\]+$'),
      '',
    );
    if (!outcome.cancelled && outcome.outputPath.isNotEmpty) {
      FileChangeNotifier.instance.publish([
        FileChange(kind: FileChangeKind.created, path: outcome.outputPath),
      ]);
    }
    await StorageTabState.refreshMountedDirectories({
      directory.path,
      outputParent,
    });
    if (!mounted || outcome.cancelled) return;
    setState(() {
      _selected.clear();
      _selectionMode = false;
    });
  }

  Future<void> _extractSelectedArchivesToPickedFolder() async {
    final destination = await showDialog<String>(
      context: context,
      builder: (_) => const ArchiveFolderPickerDialog(),
    );
    if (!mounted || destination == null) return;
    await _extractSelectedArchives(destination);
  }

  Future<void> _extractSelectedArchives(String destination) async {
    final archives = _selectedArchiveFiles();
    if (archives.isEmpty) return;
    setState(() {
      _selected.clear();
      _selectionMode = false;
    });
    void openArchive(int index) {
      if (index >= archives.length) return;
      final archive = archives[index];
      TabsManager.instance.openArchiveManagerTab(
        archive.path,
        allowDuplicate: true,
        autoExtractTo: destination,
        closeAfterAutoExtraction: true,
        onAutoExtractionComplete: () async {
          await StorageTabState.refreshMountedDirectories({
            destination,
            archive.parent.path,
          });
          openArchive(index + 1);
        },
      );
    }

    openArchive(0);
  }

  Future<void> _toggleSelectedQuickAccess() async {
    if (_selected.length != 1) return;
    final entity = _items
        .where((item) => item.path == _selected.single)
        .firstOrNull;
    if (entity == null) {
      _message('The selected item is no longer available');
      return;
    }
    try {
      final items = ref.read(quickAccessProvider).asData?.value ?? const [];
      final wasSaved = items.any((item) => item.path == entity.path);
      await ref
          .read(quickAccessProvider.notifier)
          .toggle(
            QuickAccessItem(
              path: entity.path,
              name: _displayName(entity.path),
              isDirectory: entity is Directory,
            ),
          );
      if (!mounted) return;
      setState(() {
        _selected.clear();
        _selectionMode = false;
      });
      _message(
        wasSaved
            ? 'Removed ${_displayName(entity.path)} from Quick Access'
            : 'Added ${_displayName(entity.path)} to Quick Access',
      );
    } catch (error) {
      if (mounted) _message('Could not update Quick Access: $error');
    }
  }

  Future<void> _showOpenAsCategories() async {
    if (_selected.length != 1) return;
    final path = _selected.single;
    final item = _items.where((entry) => entry.path == path).firstOrNull;
    if (item is! File) {
      _message('Open as is available for one selected file');
      return;
    }
    final category = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(
          open_with_label.shortenOpenWithHeading(
            'Open as ${_displayName(item.path)}',
          ),
        ),
        children: [
          for (final choice in const [
            ('Text', Icons.description_outlined),
            ('Image', Icons.image_outlined),
            ('Audio', Icons.audiotrack_outlined),
            ('Video', Icons.video_file_outlined),
            ('Archives', Icons.folder_zip_outlined),
            ('Documents', Icons.picture_as_pdf_outlined),
            ('Others', Icons.insert_drive_file_outlined),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, choice.$1),
              child: Row(
                children: [
                  Icon(choice.$2),
                  const SizedBox(width: 12),
                  Text(choice.$1),
                ],
              ),
            ),
        ],
      ),
    );
    if (!mounted || category == null) return;
    await _showOpenWithApplications(
      item,
      category,
      checkSavedDefault: false,
      forceCategory: true,
    );
  }

  String _categoryForFile(File file) {
    final extension = _fileExtension(_displayName(file.path)).toLowerCase();
    return FileTypeCategory.categoryForExtension(
          extension,
          categories: ref.read(fileTypeCategoriesProvider),
        ) ??
        'Others';
  }

  Future<void> _showOpenWithApplications(
    File file,
    String category, {
    bool checkSavedDefault = true,
    bool allowBuiltInHandlers = true,
    bool forceCategory = false,
  }) async {
    final extension = _fileExtension(_displayName(file.path));
    final shouldCheckSavedDefault = checkSavedDefault && !forceCategory;
    final detected = forceCategory ? await _sniffContent(file.path) : null;
    if (!mounted) return;
    if (forceCategory && detected == null) return;
    var includeOfficeApps = false;
    if (forceCategory && detected != null) {
      final isTextMismatch =
          (category == 'Text' && !detected.isText) ||
          (category != 'Text' && category != 'Others' && detected.isText);
      if (isTextMismatch) {
        final openAnyway = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            content: const Text(
              'This file does not look like text. Open anyway?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Open anyway'),
              ),
            ],
          ),
        );
        if (!mounted || openAnyway != true) return;
      } else if (category != 'Others' &&
          category != 'Text' &&
          detected.category != category) {
        final detectedCategory = detected.category!;
        final mismatchChoice = await showDialog<_DocumentMismatchChoice>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            content: Text(
              'This file is ${detected.description}, not ${_categoryDescription(category)}.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(
                  dialogContext,
                  _DocumentMismatchChoice.cancel,
                ),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(
                  dialogContext,
                  _DocumentMismatchChoice.openDetected,
                ),
                child: Text('Open as ${detected.name}'),
              ),
              if (category == 'Documents')
                FilledButton(
                  onPressed: () => Navigator.pop(
                    dialogContext,
                    _DocumentMismatchChoice.continueAsDocument,
                  ),
                  child: const Text('Continue as Document'),
                ),
            ],
          ),
        );
        if (!mounted ||
            mismatchChoice == null ||
            mismatchChoice == _DocumentMismatchChoice.cancel) {
          return;
        }
        if (mismatchChoice == _DocumentMismatchChoice.openDetected) {
          await _showOpenWithApplications(
            file,
            detectedCategory,
            checkSavedDefault: false,
            forceCategory: true,
          );
          return;
        }
        includeOfficeApps =
            mismatchChoice == _DocumentMismatchChoice.continueAsDocument;
      }
    }

    final contentMimeType = forceCategory
        ? detected?.mimeType ?? _genericMimeType(category)
        : null;
    final isDelimitedText =
        contentMimeType == 'text/csv' ||
        contentMimeType == 'text/tab-separated-values';
    if (!forceCategory && extension.toLowerCase() == '.pptx') {
      await openPptxFile(
        context,
        ref,
        path: file.path,
        name: _displayName(file.path),
        excludeBuiltIn: !allowBuiltInHandlers,
        useSavedDefaultApps: shouldCheckSavedDefault
            ? ref.read(appSettingsProvider).useSavedDefaultApps
            : false,
        mimeTypeOverride: contentMimeType,
        allowSaveDefault: !forceCategory,
      );
      return;
    }
    if (!forceCategory && extension.toLowerCase() == '.docx') {
      await openDocxFile(
        context,
        ref,
        path: file.path,
        name: _displayName(file.path),
        excludeBuiltIn: !allowBuiltInHandlers,
        useSavedDefaultApps: shouldCheckSavedDefault
            ? ref.read(appSettingsProvider).useSavedDefaultApps
            : false,
        mimeTypeOverride: contentMimeType,
        allowSaveDefault: !forceCategory,
      );
      return;
    }
    if ((forceCategory && isDelimitedText) ||
        (!forceCategory &&
            (extension.toLowerCase() == '.csv' ||
                extension.toLowerCase() == '.tsv' ||
                extension.toLowerCase() == '.xlsx'))) {
      await openSpreadsheetFile(
        context,
        ref,
        path: file.path,
        name: _displayName(file.path),
        excludeBuiltIn: !allowBuiltInHandlers,
        useSavedDefaultApps: shouldCheckSavedDefault
            ? ref.read(appSettingsProvider).useSavedDefaultApps
            : false,
        mimeTypeOverride: contentMimeType,
        allowSaveDefault: !forceCategory,
      );
      return;
    }
    if (forceCategory && category == 'Documents') {
      if (contentMimeType ==
          'application/vnd.openxmlformats-officedocument.wordprocessingml.document') {
        await openDocxFile(
          context,
          ref,
          path: file.path,
          name: _displayName(file.path),
          useSavedDefaultApps: false,
          mimeTypeOverride: contentMimeType,
          allowSaveDefault: false,
        );
        return;
      }
      if (contentMimeType ==
          'application/vnd.openxmlformats-officedocument.presentationml.presentation') {
        await openPptxFile(
          context,
          ref,
          path: file.path,
          name: _displayName(file.path),
          useSavedDefaultApps: false,
          mimeTypeOverride: contentMimeType,
          allowSaveDefault: false,
        );
        return;
      }
      if (contentMimeType ==
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet') {
        await openSpreadsheetFile(
          context,
          ref,
          path: file.path,
          name: _displayName(file.path),
          useSavedDefaultApps: false,
          mimeTypeOverride: contentMimeType,
          allowSaveDefault: false,
        );
        return;
      }
      if (contentMimeType == 'application/pdf') {
        await openPdfFile(
          context,
          ref,
          path: file.path,
          name: _displayName(file.path),
          useSavedDefaultApps: false,
          mimeTypeOverride: contentMimeType,
          allowSaveDefault: false,
        );
        return;
      }
    }
    if (forceCategory && category == 'Video') {
      await openVideoFile(
        context,
        ref,
        path: file.path,
        name: _displayName(file.path),
        playlist: [
          VideoPlayerItem(path: file.path, name: _displayName(file.path)),
        ],
        currentIndex: 0,
        useSavedDefaultApps: false,
        mimeTypeOverride: contentMimeType,
        allowSaveDefault: false,
        returnToVideoTabAfterPlayback: false,
        autoAdvanceOnCompletion: false,
      );
      return;
    }
    if (!forceCategory && extension.toLowerCase() == '.pdf') {
      await openPdfFile(
        context,
        ref,
        path: file.path,
        name: _displayName(file.path),
        excludeBuiltIn: !allowBuiltInHandlers,
        useSavedDefaultApps:
            shouldCheckSavedDefault &&
            ref.read(appSettingsProvider).useSavedDefaultApps,
      );
      return;
    }
    if (!forceCategory && category == 'Video') {
      final videoExtensions = ref
          .read(fileTypeCategoriesProvider)
          .firstWhere(
            (entry) => entry.name == 'Video',
            orElse: () => const FileTypeCategory(name: 'Video', extensions: []),
          )
          .extensions
          .map(FileTypeCategory.normalizeExtension)
          .toSet();
      final playlist = _items
          .whereType<File>()
          .where(
            (entry) => videoExtensions.contains(
              FileTypeCategory.normalizeExtension(
                _fileExtension(_displayName(entry.path)),
              ),
            ),
          )
          .map(
            (entry) => VideoPlayerItem(
              path: entry.path,
              name: _displayName(entry.path),
            ),
          )
          .toList(growable: false);
      await openVideoFile(
        context,
        ref,
        path: file.path,
        name: _displayName(file.path),
        playlist: playlist,
        currentIndex: playlist.indexWhere((entry) => entry.path == file.path),
        mimeTypeOverride: contentMimeType,
        returnToVideoTabAfterPlayback: false,
        autoAdvanceOnCompletion: false,
      );
      return;
    }
    var effectiveCategory = category;
    if (!forceCategory &&
        shouldCheckSavedDefault &&
        extension.isNotEmpty &&
        ref.read(appSettingsProvider).useSavedDefaultApps) {
      final DefaultFileApp? savedDefault;
      try {
        savedDefault = await ref
            .read(defaultFileAppsProvider.notifier)
            .find(extension, category: effectiveCategory);
      } catch (error) {
        if (mounted) _message('Could not load saved default apps: $error');
        return;
      }
      if (savedDefault != null) {
        final selectedActivityName = savedDefault.activityName;
        if (savedDefault.isTextEditor) {
          TabsManager.instance.openTextEditor(file.path);
          return;
        }
        if (savedDefault.isImageViewer) {
          TabsManager.instance.openImageViewer(
            file.path,
            imagePaths: _visibleImagePaths(),
          );
          return;
        }
        if (savedDefault.isVideoPlayer) {
          if (!mounted) return;
          await openVideoFile(
            context,
            ref,
            path: file.path,
            name: _displayName(file.path),
            returnToVideoTabAfterPlayback: false,
            autoAdvanceOnCompletion: false,
          );
          return;
        }
        if (savedDefault.isAudioPlayer) {
          openAudioFile(
            ref,
            path: file.path,
            queuePaths: _audioQueuePathsFor(file.path),
            initialMode: AudioPlayMode.singleTrack,
          );
          return;
        }
        if (savedDefault.isArchiveManager) {
          TabsManager.instance.openArchiveManagerTab(file.path);
          return;
        }
        final packageName = savedDefault.packageName;
        final repository = ref.read(openWithRepositoryProvider);
        if (packageName != null && packageName.isNotEmpty) {
          try {
            final availableApps = await repository.listApps(
              path: file.path,
              category: savedDefault.category == 'Others'
                  ? effectiveCategory
                  : savedDefault.category,
            );
            final availableApp = availableApps
                .where(
                  (app) =>
                      app.packageName == packageName &&
                      (selectedActivityName == null ||
                          app.activityName == selectedActivityName),
                )
                .firstOrNull;
            if (availableApp != null) {
              await repository.openFile(
                path: file.path,
                category: savedDefault.category == 'Others'
                    ? effectiveCategory
                    : savedDefault.category,
                packageName: packageName,
                activityName: selectedActivityName,
                mimeType: availableApp.mimeType,
              );
              return;
            }
          } on PlatformException catch (error) {
            if (error.code != 'APP_UNAVAILABLE') {
              if (mounted) {
                _message(
                  error.message ?? 'Could not open ${_displayName(file.path)}',
                );
              }
              return;
            }
          } catch (error) {
            if (mounted) {
              _message('Could not open ${_displayName(file.path)}: $error');
            }
            return;
          }
        }
        try {
          await ref.read(defaultFileAppsProvider.notifier).delete(extension);
        } catch (error) {
          if (mounted) {
            _message('Could not clear the unavailable default app: $error');
          }
          return;
        }
        if (!mounted) return;
        _message(
          'The app previously used to open $extension files is no longer available',
        );
        effectiveCategory = savedDefault.category;
      }
    }

    final List<OpenWithApp> listedApps;
    try {
      final repository = ref.read(openWithRepositoryProvider);
      if (includeOfficeApps) {
        final appGroups = await Future.wait(
          _officeMimeTypes.entries.map(
            (entry) => repository.listApps(
              path: file.path,
              category: 'Documents',
              mimeType: entry.key,
            ),
          ),
        );
        listedApps = [
          for (var index = 0; index < appGroups.length; index++)
            for (final app in appGroups[index])
              OpenWithApp(
                name:
                    '${app.name} (${_officeMimeTypes.values.elementAt(index)})',
                packageName: app.packageName,
                mimeType: app.mimeType,
                applicationName: app.applicationName,
                activityName: app.activityName,
                iconBytes: app.iconBytes,
              ),
        ];
      } else {
        listedApps = await repository.listApps(
          path: file.path,
          category: effectiveCategory,
          mimeType: contentMimeType,
        );
      }
    } on PlatformException catch (error) {
      if (mounted) {
        _message(error.message ?? 'Could not find applications for this file');
      }
      return;
    } catch (error) {
      if (mounted) {
        _message('Could not find applications for this file: $error');
      }
      return;
    }
    if (!mounted) return;
    final apps = forceCategory && contentMimeType != null && !includeOfficeApps
        ? listedApps
              .map(
                (app) => OpenWithApp(
                  name: app.name,
                  packageName: app.packageName,
                  mimeType: contentMimeType,
                  applicationName: app.applicationName,
                  activityName: app.activityName,
                  iconBytes: app.iconBytes,
                ),
              )
              .toList(growable: false)
        : listedApps;
    final canUseTextEditor =
        allowBuiltInHandlers &&
        extension.toLowerCase() != '.apk' &&
        (effectiveCategory == 'Text' ||
            effectiveCategory == 'Others' ||
            (effectiveCategory == 'Documents' &&
                _categoryForFile(file) == 'Text'));
    final canUseImageViewer =
        allowBuiltInHandlers &&
        extension.toLowerCase() != '.apk' &&
        (effectiveCategory == 'Image' || effectiveCategory == 'Others');
    final canUseArchiveManager =
        allowBuiltInHandlers && effectiveCategory == 'Archives';
    final canUseAudioPlayer =
        allowBuiltInHandlers && effectiveCategory == 'Audio';
    Uint8List? audioPlayerIcon;
    if (canUseAudioPlayer) {
      try {
        audioPlayerIcon = await ref
            .read(openWithRepositoryProvider)
            .getOwnApplicationIcon();
      } catch (error) {
        if (mounted) _message('Could not load the built-in app icon: $error');
        return;
      }
      if (!mounted) return;
    }
    if (apps.isEmpty &&
        !canUseTextEditor &&
        !canUseImageViewer &&
        !canUseArchiveManager &&
        !canUseAudioPlayer) {
      _message(
        'No installed applications can open this file as $effectiveCategory',
      );
      return;
    }

    final selection = await showDialog<_OpenWithSelection>(
      context: context,
      builder: (dialogContext) {
        var saveAsDefault = false;
        return StatefulBuilder(
          builder: (context, setDialogState) => SimpleDialog(
            title: Text('Open as $effectiveCategory'),
            children: [
              if (canUseAudioPlayer)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(
                    dialogContext,
                    _OpenWithSelection(
                      app: OpenWithApp(
                        name: 'Audio Player (built-in)',
                        packageName: DefaultFileApp.audioPlayerHandlerId,
                        mimeType: 'audio/*',
                        iconBytes: audioPlayerIcon,
                      ),
                      saveAsDefault: saveAsDefault,
                      isAudioPlayer: true,
                    ),
                  ),
                  child: Row(
                    children: [
                      audioPlayerIcon == null
                          ? _builtInAppIcon()
                          : ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: Image.memory(
                                audioPlayerIcon,
                                width: 32,
                                height: 32,
                                fit: BoxFit.contain,
                              ),
                            ),
                      const SizedBox(width: 12),
                      const Text('Audio Player (built-in)'),
                    ],
                  ),
                ),
              if (canUseArchiveManager)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(
                    dialogContext,
                    _OpenWithSelection(
                      app: OpenWithApp(
                        name: 'Archive Manager (built-in)',
                        packageName: DefaultFileApp.archiveManagerHandlerId,
                        mimeType: 'application/x-archive',
                      ),
                      saveAsDefault: saveAsDefault,
                      isArchiveManager: true,
                    ),
                  ),
                  child: Row(
                    children: [
                      _builtInAppIcon(),
                      const SizedBox(width: 12),
                      const Text('Archive Manager (built-in)'),
                    ],
                  ),
                ),
              if (canUseImageViewer)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(
                    dialogContext,
                    _OpenWithSelection(
                      app: OpenWithApp(
                        name: 'Image Viewer (built-in)',
                        packageName: DefaultFileApp.imageViewerHandlerId,
                        mimeType: 'image/*',
                      ),
                      saveAsDefault: saveAsDefault,
                      isImageViewer: true,
                    ),
                  ),
                  child: Row(
                    children: [
                      _builtInAppIcon(),
                      const SizedBox(width: 12),
                      const Text('Image Viewer (built-in)'),
                    ],
                  ),
                ),
              if (canUseTextEditor)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(
                    dialogContext,
                    _OpenWithSelection(
                      app: OpenWithApp(
                        name: 'Text Editor (built-in)',
                        packageName: DefaultFileApp.textEditorHandlerId,
                        mimeType: 'text/plain',
                      ),
                      isTextEditor: true,
                      saveAsDefault: saveAsDefault,
                    ),
                  ),
                  child: Row(
                    children: [
                      _builtInAppIcon(),
                      const SizedBox(width: 12),
                      const Text('Text Editor (built-in)'),
                    ],
                  ),
                ),
              for (final app in apps)
                OpenWithAppOption(
                  app: app,
                  label: open_with_label.shortenOpenWithAppName(app.name),
                  onTap: () => Navigator.pop(
                    dialogContext,
                    _OpenWithSelection(app: app, saveAsDefault: saveAsDefault),
                  ),
                ),
              if (!forceCategory && extension.isNotEmpty)
                CheckboxListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                  activeColor: const Color(0xFF0055FF),
                  title: Text(
                    effectiveCategory == 'Others'
                        ? 'Always use this app for $extension files'
                        : 'Always use this app for all ${effectiveCategory.toLowerCase()} files',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF0055FF),
                    ),
                  ),
                  value: saveAsDefault,
                  onChanged: (value) =>
                      setDialogState(() => saveAsDefault = value ?? false),
                ),
            ],
          ),
        );
      },
    );
    if (!mounted || selection == null) return;

    if (!forceCategory && selection.saveAsDefault && extension.isNotEmpty) {
      final isBuiltIn =
          selection.isTextEditor ||
          selection.isImageViewer ||
          selection.isArchiveManager ||
          selection.isAudioPlayer;
      final defaultApp = isBuiltIn
          ? DefaultFileApp(
              extension: extension,
              handlerId: selection.isTextEditor
                  ? DefaultFileApp.textEditorHandlerId
                  : selection.isImageViewer
                  ? DefaultFileApp.imageViewerHandlerId
                  : selection.isAudioPlayer
                  ? DefaultFileApp.audioPlayerHandlerId
                  : DefaultFileApp.archiveManagerHandlerId,
              category: effectiveCategory,
              mimeType: selection.isTextEditor
                  ? 'text/plain'
                  : selection.isImageViewer
                  ? 'image/*'
                  : selection.isAudioPlayer
                  ? 'audio/*'
                  : 'application/x-archive',
            )
          : DefaultFileApp(
              extension: extension,
              handlerId: 'external',
              category: effectiveCategory,
              mimeType: selection.app!.mimeType,
              packageName: selection.app!.packageName,
              displayName: selection.app!.name,
              activityName: selection.app!.activityName,
            );
      try {
        await ref.read(defaultFileAppsProvider.notifier).save(defaultApp);
      } catch (error) {
        if (mounted) _message('Could not save the default app: $error');
      }
    }

    if (selection.isTextEditor) {
      TabsManager.instance.openTextEditor(
        file.path,
        allowDuplicate: forceCategory && detected?.category != 'Text',
        allowNonText: forceCategory && effectiveCategory == 'Text',
      );
      return;
    }
    if (selection.isImageViewer) {
      TabsManager.instance.openImageViewer(
        file.path,
        imagePaths: forceCategory ? [file.path] : _visibleImagePaths(),
      );
      return;
    }
    if (selection.isAudioPlayer) {
      openAudioFile(
        ref,
        path: file.path,
        queuePaths: forceCategory
            ? [file.path]
            : _audioQueuePathsFor(file.path),
        initialMode: AudioPlayMode.singleTrack,
        allowExtensionOverride: forceCategory,
      );
      return;
    }
    if (selection.isArchiveManager) {
      TabsManager.instance.openArchiveManagerTab(file.path);
      return;
    }
    final selectedApp = selection.app;
    if (selectedApp == null) return;
    try {
      await ref
          .read(openWithRepositoryProvider)
          .openFile(
            path: file.path,
            category: effectiveCategory,
            packageName: selectedApp.packageName,
            activityName: selectedApp.activityName,
            mimeType: selectedApp.mimeType,
          );
    } on PlatformException catch (error) {
      if (mounted) {
        _message(error.message ?? 'Could not open ${_displayName(file.path)}');
      }
    } catch (error) {
      if (mounted) {
        _message('Could not open ${_displayName(file.path)}: $error');
      }
    }
  }

  Future<DetectedFileContent?> _sniffContent(String path) async {
    try {
      return await ref.read(sniffFileContentProvider)(path);
    } catch (error) {
      if (mounted) _message('Could not inspect file content: $error');
      return null;
    }
  }

  void _cancelCopyMode() {
    if (_copySession.sources.isEmpty || _copySession.isPasting) return;
    _copySession.clear();
  }

  Future<void> _pasteCopiedItems() async {
    if (_dir == null ||
        _copySession.sources.isEmpty ||
        _copySession.isPasting) {
      return;
    }
    _pasteChanges.clear();
    final destinationDirectory = _dir!;
    final availableSources = <FileSystemEntity>[];
    for (final source in _copySession.sources) {
      if (await _isEntityAvailable(source.path)) availableSources.add(source);
    }
    final sources = availableSources.where((source) {
      if (!_copySession.isCut) return true;
      final targetPath = _targetPath(
        destinationDirectory.path,
        _displayName(source.path),
      );
      return normalizeSortPath(source.path) != normalizeSortPath(targetPath);
    }).toList();
    if (availableSources.isEmpty) {
      _copySession.clear();
      _message('The selected items are no longer available');
      return;
    }
    if (sources.length != _copySession.sources.length) {
      if (sources.isEmpty) {
        _copySession.clear();
        _message('The cut items are already in this folder');
        return;
      }
      _copySession.setSources(sources, cut: true);
    }
    _copySession.setPasteOwner(widget.copySessionOwner);
    _copySession.setPasting(true);

    final nonConflicting = <FileSystemEntity>[];
    final conflicts = <_CopyConflict>[];
    for (final source in sources) {
      final targetPath = _targetPath(
        destinationDirectory.path,
        _displayName(source.path),
      );
      try {
        if (await FileSystemEntity.type(targetPath, followLinks: false) !=
            FileSystemEntityType.notFound) {
          conflicts.add(_CopyConflict(source: source, targetPath: targetPath));
        } else {
          nonConflicting.add(source);
        }
      } catch (_) {
        nonConflicting.add(source);
      }
    }

    _copySession.setConflicts(
      destination: destinationDirectory,
      nonConflicting: nonConflicting,
      conflicts: conflicts,
    );
    if (conflicts.isEmpty) {
      _copySession.setPasting(true);
      await _copyNonConflictingItems();
      await _completePaste();
    }
  }

  Future<void> _chooseNonConflictingItems(bool include) async {
    _copySession.includeNonConflicting(include);
    if (include) {
      _copySession.setPasting(true);
      await _copyNonConflictingItems();
      _copySession.setPasting(false);
    }
    _copySession.setStep(
      _copySession.conflicts.length > 1
          ? _CopyPanelStep.chooseConflictScope
          : _CopyPanelStep.resolveConflict,
    );
  }

  Future<void> _chooseConflictScope(_CopyConflictMode mode) async {
    _copySession.setPasting(false);
    _copySession.navigateTo(_CopyPanelStep.resolveConflict);
    _copySession._mode = mode;
    _copySession._conflictIndex = 0;
    _copySession.notifyChanged();
  }

  void _showConflictCancelChoices() {
    _copySession.setPasting(false);
    if (_copySession.conflicts.length <= 1) {
      _copySession.finishPaste(retainFailures: false);
      return;
    }
    final atInitialPrompt =
        _copySession.step == _CopyPanelStep.chooseConflictScope;
    _copySession.setCancelMode(
      atInitialPrompt
          ? _CopyCancelMode.initial
          : _copySession.mode == _CopyConflictMode.separate
          ? _CopyCancelMode.separate
          : _copySession.mode == _CopyConflictMode.applyAll
          ? _CopyCancelMode.uniform
          : _CopyCancelMode.initial,
    );
  }

  void _goBackFromConflictPrompt() {
    if (_copySession.step == _CopyPanelStep.chooseNonConflicting) {
      _copySession.setCancelMode(_CopyCancelMode.initial);
      return;
    }
    if (_copySession.step == _CopyPanelStep.resolveConflict &&
        _copySession.mode == _CopyConflictMode.separate &&
        _copySession.conflicts.isNotEmpty) {
      _copySession.showScopeForRemainingConflicts();
      return;
    }
    _copySession.goBack();
  }

  void _chooseApplyAllRenameTarget(_CopyConflictAction action) {
    _copySession._applyAllRenameAction = action;
    _copySession.navigateTo(_CopyPanelStep.chooseApplyAllRenameMethod);
  }

  void _chooseApplyAllRenameMethod({required bool series}) {
    final action = _copySession.applyAllRenameAction;
    if (action == null) return;
    _copySession._applyAllRenameSeries = series;
    if (series) {
      _copySession.navigateTo(_CopyPanelStep.chooseApplyAllSeriesStyle);
      return;
    }
    unawaited(_applyConflictActionToAll(action));
  }

  Future<void> _chooseApplyAllSeriesStyle(_ApplyAllSeriesStyle style) async {
    final action = _copySession.applyAllRenameAction;
    if (action == null) return;
    _copySession._applyAllSeriesStyle = style;
    await _applyConflictActionToAll(action);
  }

  Future<void> _chooseConflictAction(_CopyConflictAction action) async {
    if (_copySession.mode == _CopyConflictMode.applyAll) {
      if (action == _CopyConflictAction.renameExisting ||
          action == _CopyConflictAction.renameNew) {
        _copySession.navigateTo(_CopyPanelStep.chooseApplyAllRenameTarget);
        return;
      }
      await _applyConflictActionToAll(action);
      return;
    }
    final conflict = _copySession.currentConflict;
    if (conflict == null) return;
    if (action == _CopyConflictAction.renameExisting ||
        action == _CopyConflictAction.renameNew) {
      _copySession.setPasting(false);
      _copySession.navigateTo(_CopyPanelStep.chooseRename);
      return;
    }
    _copySession.setPasting(true);
    await _applyConflictAction(conflict, action);
    await _advanceOrCompleteConflict();
  }

  Future<void> _chooseRenameAction(_CopyConflictAction action) async {
    if (action != _CopyConflictAction.renameExisting &&
        action != _CopyConflictAction.renameNew) {
      return;
    }
    _copySession.setPasting(false);
    if (_copySession.mode == _CopyConflictMode.applyAll) {
      await _applyConflictActionToAll(action);
      return;
    }
    final conflict = _copySession.currentConflict;
    if (conflict == null) return;
    final destination = _copySession.destination;
    if (destination == null) return;
    final renameExisting = action == _CopyConflictAction.renameExisting;
    final initialPath = renameExisting
        ? conflict.targetPath
        : conflict.source.path;
    final name = await _promptForAvailableName(
      title: renameExisting ? 'Rename existing item' : 'Rename incoming item',
      parentPath: destination.path,
      initialName: _displayName(initialPath),
      allowedExistingPath: conflict.targetPath,
    );
    if (!mounted || name == null) return;
    if (renameExisting && name == _displayName(conflict.targetPath)) {
      _message(
        'Cannot rename: enter a different name to free the original name',
      );
      return;
    }
    if (!renameExisting && name == _displayName(conflict.source.path)) {
      _message('Cannot rename: enter a different name for the incoming item');
      return;
    }
    _copySession.setPasting(true);
    await _applyConflictAction(conflict, action, renameTo: name);
    await _advanceOrCompleteConflict();
  }

  Future<void> _applyConflictActionToAll(_CopyConflictAction action) async {
    final destination = _copySession.destination;
    if (destination == null) return;
    final names = <_CopyConflict, String>{};
    var renumberedSeriesItems = 0;
    if (action == _CopyConflictAction.renameExisting ||
        action == _CopyConflictAction.renameNew) {
      final conflicts = _copySession.conflicts;
      final isSeries =
          _copySession.applyAllRenameAction == action &&
          _copySession._applyAllRenameSeries;
      if (isSeries) {
        final style = _copySession._applyAllSeriesStyle;
        final baseName = style == _ApplyAllSeriesStyle.useNewBaseName
            ? await _promptForNewName(
                title: 'Rename series',
                extensionNote:
                    'Items will be named with numbers in selection order, keeping each file extension.',
              )
            : null;
        if (!mounted ||
            (style == _ApplyAllSeriesStyle.useNewBaseName &&
                baseName == null)) {
          return;
        }
        if (baseName != null && !_isValidNewName(baseName)) {
          _message('Cannot rename: enter a valid base name');
          return;
        }

        var sharedSuffix = 1;
        for (final conflict in conflicts) {
          final isExisting = action == _CopyConflictAction.renameExisting;
          final entity = await _entityAtPath(
            isExisting ? conflict.targetPath : conflict.source.path,
          );
          if (entity == null) {
            _message('Cannot rename: an item is no longer available');
            return;
          }
          final itemName = _displayName(
            isExisting ? conflict.targetPath : conflict.source.path,
          );
          final extension = entity is File ? _fileExtension(itemName) : '';
          final itemBase = extension.isEmpty
              ? itemName
              : itemName.substring(0, itemName.length - extension.length);
          var foundName = false;
          var skippedProposedName = false;
          final firstSuffix = style == _ApplyAllSeriesStyle.keepItemNames
              ? 1
              : sharedSuffix;
          for (var suffix = firstSuffix; suffix <= 9999; suffix++) {
            final stem = baseName ?? itemBase;
            final candidate = '$stem$suffix$extension';
            final path = _targetPath(destination.path, candidate);
            final alreadyPlanned = names.values.any(
              (plannedName) => _sameFileName(plannedName, candidate),
            );
            final exists =
                await FileSystemEntity.type(path, followLinks: false) !=
                FileSystemEntityType.notFound;
            if (alreadyPlanned || exists) {
              if (style == _ApplyAllSeriesStyle.useNewBaseName) {
                skippedProposedName = true;
              }
              continue;
            }
            names[conflict] = candidate;
            foundName = true;
            if (style == _ApplyAllSeriesStyle.useNewBaseName) {
              sharedSuffix = suffix + 1;
              if (skippedProposedName) renumberedSeriesItems++;
            }
            break;
          }
          if (!foundName) {
            _message(
              style == _ApplyAllSeriesStyle.keepItemNames
                  ? 'Cannot rename "$itemName" with this method: all numbered names through 9999 are already in use.'
                  : 'Cannot rename all items: numbered names through 9999 are exhausted. No items were renamed.',
            );
            return;
          }
        }
      } else {
        for (final conflict in conflicts) {
          final renameExisting = action == _CopyConflictAction.renameExisting;
          final initialPath = renameExisting
              ? conflict.targetPath
              : conflict.source.path;
          final name = await _promptForAvailableName(
            title: renameExisting
                ? 'Rename existing item'
                : 'Rename incoming item',
            parentPath: destination.path,
            initialName: _displayName(initialPath),
            allowedExistingPath: conflict.targetPath,
          );
          if (!mounted || name == null) return;
          if (renameExisting && name == _displayName(conflict.targetPath)) {
            _message(
              'Cannot rename: enter a different name to free the original name',
            );
            return;
          }
          if (!renameExisting && name == _displayName(conflict.source.path)) {
            _message(
              'Cannot rename: enter a different name for the incoming item',
            );
            return;
          }
          final path = _targetPath(destination.path, name);
          if (names.values.any((existingName) => existingName == name)) {
            _message('Cannot rename: a file with this name already exists');
            return;
          }
          names[conflict] = name;
          // Existing destination entries are checked by the shared prompt; this
          // additional check prevents two incoming entries selecting one name.
          if (await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.notFound) {
            final isTheCurrentExistingItem =
                renameExisting && path == conflict.targetPath;
            if (!isTheCurrentExistingItem) {
              _message('Cannot rename: a file with this name already exists');
              return;
            }
          }
        }
      }
    }

    _copySession.setPasting(true);
    for (final conflict in _copySession.conflicts) {
      await _applyConflictAction(conflict, action, renameTo: names[conflict]);
    }
    await _copyNonConflictingItems();
    final completionNote = renumberedSeriesItems == 0
        ? null
        : '$renumberedSeriesItems item${renumberedSeriesItems == 1 ? '' : 's'} had proposed names that already existed; later numbers were used.';
    await _completePaste(additionalMessage: completionNote);
  }

  bool _sameFileName(String left, String right) => Platform.isWindows
      ? left.toLowerCase() == right.toLowerCase()
      : left == right;

  String _fileExtension(String name) {
    final dotIndex = name.lastIndexOf('.');
    if (dotIndex <= 0 || dotIndex == name.length - 1) return '';
    return name.substring(dotIndex);
  }

  Future<void> _applyConflictAction(
    _CopyConflict conflict,
    _CopyConflictAction action, {
    String? renameTo,
  }) async {
    try {
      final destination = _copySession.destination!;
      var resolvedTargetPath = conflict.targetPath;
      switch (action) {
        case _CopyConflictAction.replace:
          await _replaceWithIncoming(conflict);
        case _CopyConflictAction.renameExisting:
          if (renameTo == null) return;
          await _renameExistingAndCopy(conflict, renameTo);
        case _CopyConflictAction.renameNew:
          if (renameTo == null) return;
          resolvedTargetPath = _targetPath(destination.path, renameTo);
          await _copyIncomingToPath(
            conflict.source,
            resolvedTargetPath,
            destination,
          );
      }
      if (_copySession.isCut) {
        await _moveCutSourceAfterTargetExists(
          conflict.source,
          resolvedTargetPath,
        );
        _pasteChanges.add(
          FileChange(
            kind: FileChangeKind.renamed,
            oldPath: conflict.source.path,
            newPath: resolvedTargetPath,
          ),
        );
      } else {
        _pasteChanges.add(
          FileChange(kind: FileChangeKind.modified, path: resolvedTargetPath),
        );
      }
      _copySession.setPastedCount(_copySession.pastedCount + 1);
    } on FileSystemException catch (error) {
      _copySession.addFailedSource(conflict.source);
      debugPrint(
        'Failed to resolve ${_copySession.isCut ? 'move' : 'copy'} '
        'conflict for ${conflict.source.path}: ${error.message}',
      );
    } catch (error) {
      _copySession.addFailedSource(conflict.source);
      debugPrint(
        'Failed to resolve ${_copySession.isCut ? 'move' : 'copy'} '
        'conflict for ${conflict.source.path}: $error',
      );
    }
  }

  Future<void> _advanceOrCompleteConflict() async {
    if (_copySession.mode == _CopyConflictMode.single ||
        _copySession.conflictIndex + 1 >= _copySession.conflicts.length) {
      _copySession.setPasting(true);
      await _copyNonConflictingItems();
      await _completePaste();
      return;
    }
    _copySession.setPasting(false);
    _copySession.advanceConflict();
  }

  Future<void> _chooseCancelOutcome({required bool cancelAll}) async {
    switch (_copySession.cancelMode) {
      case _CopyCancelMode.initial:
      case _CopyCancelMode.uniform:
        if (cancelAll) {
          _copySession.finishPaste(retainFailures: false);
          return;
        }
        _copySession.setPasting(true);
        await _copyNonConflictingItems();
        await _completePaste();
      case _CopyCancelMode.separate:
        if (cancelAll) {
          _copySession.setPasting(true);
          await _copyNonConflictingItems();
          await _completePaste();
          return;
        }
        await _advanceOrCompleteConflict();
    }
  }

  Future<void> _copyNonConflictingItems() async {
    if (!_copySession._includeNonConflicting) return;
    final destination = _copySession.destination;
    if (destination == null) return;
    for (final source in List<FileSystemEntity>.of(
      _copySession.nonConflicting,
    )) {
      try {
        final targetPath = _targetPath(
          destination.path,
          _displayName(source.path),
        );
        await _copyIncomingToPath(source, targetPath, destination);
        if (_copySession.isCut) {
          await _moveCutSourceAfterTargetExists(source, targetPath);
          _pasteChanges.add(
            FileChange(
              kind: FileChangeKind.renamed,
              oldPath: source.path,
              newPath: targetPath,
            ),
          );
        } else {
          _pasteChanges.add(
            FileChange(kind: FileChangeKind.created, path: targetPath),
          );
        }
        _copySession.setPastedCount(_copySession.pastedCount + 1);
        _copySession.markSourceCompleted(source);
      } on FileSystemException catch (error) {
        _copySession.addFailedSource(source);
        debugPrint(
          'Failed to ${_copySession.isCut ? 'move' : 'copy'} '
          '${source.path}: ${error.message}',
        );
      } catch (error) {
        _copySession.addFailedSource(source);
        debugPrint(
          'Failed to ${_copySession.isCut ? 'move' : 'copy'} '
          '${source.path}: $error',
        );
      }
    }
  }

  Future<void> _moveCutSourceAfterTargetExists(
    FileSystemEntity source,
    String targetPath,
  ) async {
    final targetType = await FileSystemEntity.type(
      targetPath,
      followLinks: false,
    );
    if (targetType == FileSystemEntityType.notFound) {
      throw FileSystemException(
        'The destination item was not created; the cut source was kept',
        targetPath,
      );
    }
    await _deletePath(source.path);
  }

  Future<void> _completePaste({String? additionalMessage}) async {
    final pastedCount = _copySession.pastedCount;
    final failedCount = _copySession.failedSources.length;
    final isCut = _copySession.isCut;
    FileChangeNotifier.instance.publish(_pasteChanges);
    _pasteChanges.clear();
    await _refreshDirectories(_pasteRefreshDirectories());
    if (!mounted) return;
    _copySession.finishPaste();
    final completedAction = isCut ? 'Moved' : 'Pasted';
    final completionMessage = failedCount == 0
        ? '$completedAction $pastedCount item${pastedCount == 1 ? '' : 's'}'
        : '$completedAction $pastedCount item${pastedCount == 1 ? '' : 's'}; '
              '$failedCount could not be ${isCut ? 'moved' : 'copied'}';
    _message(
      additionalMessage == null
          ? completionMessage
          : '$completionMessage. $additionalMessage',
    );
  }

  Set<String> _pasteRefreshDirectories() => {
    ..._copySession._sourceDirectories,
    if (_copySession.destination != null) _copySession.destination!.path,
  };

  Future<void> _refreshDirectories(Iterable<String> directoryPaths) async {
    FileChangeNotifier.instance.publish(
      directoryPaths.map(FileChange.refreshFolder),
    );
  }

  void _onFileChangeEvent(FileChangeEvent event) {
    final currentPath = _dir?.path;
    if (currentPath == null || !mounted) return;
    final normalizedCurrent = _normalizedPath(currentPath);
    final affectedCurrentFolder = event.affectedFolders.any(
      (path) => _normalizedPath(path) == normalizedCurrent,
    );
    final affectedCategoryDescendant =
        _isCategoryTab &&
        event.affectedFolders.any(
          (path) => _normalizedPath(path).startsWith('$normalizedCurrent/'),
        );
    final renamedOrDeletedCurrentFolder = event.changes.any((change) {
      final path = change.kind == FileChangeKind.renamed
          ? change.oldPath
          : change.kind == FileChangeKind.deleted
          ? change.path
          : null;
      if (path == null) return false;
      final normalizedChanged = _normalizedPath(path);
      return normalizedCurrent == normalizedChanged ||
          normalizedCurrent.startsWith('$normalizedChanged/');
    });
    if (!affectedCurrentFolder &&
        !affectedCategoryDescendant &&
        !renamedOrDeletedCurrentFolder) {
      return;
    }

    for (final change in event.changes) {
      if (change.kind == FileChangeKind.renamed &&
          change.oldPath != null &&
          change.newPath != null &&
          _selected.remove(change.oldPath)) {
        _selected.add(change.newPath!);
      } else if (change.kind == FileChangeKind.deleted && change.path != null) {
        _selected.removeWhere(
          (path) =>
              _normalizedPath(path) == _normalizedPath(change.path!) ||
              _normalizedPath(
                path,
              ).startsWith('${_normalizedPath(change.path!)}/'),
        );
      }
    }
    _pendingFileChanges.addAll(event.changes);
    if (!_applyingFileChanges) {
      unawaited(_drainFileChangeEvents(currentPath));
    }
  }

  Future<void> _drainFileChangeEvents(String currentPath) async {
    _applyingFileChanges = true;
    try {
      while (mounted && _pendingFileChanges.isNotEmpty) {
        final changes = List<FileChange>.of(_pendingFileChanges);
        _pendingFileChanges.clear();
        final event = FileChangeEvent(changes);
        var pathToRefresh = _dir?.path ?? currentPath;
        final normalizedLivePath = _normalizedPath(pathToRefresh);
        final shouldRefreshLivePath =
            event.affectedFolders.any(
              (path) => _normalizedPath(path) == normalizedLivePath,
            ) ||
            (_isCategoryTab &&
                event.affectedFolders.any(
                  (path) =>
                      _normalizedPath(path).startsWith('$normalizedLivePath/'),
                )) ||
            event.changes.any((change) {
              final disappearedPath = change.kind == FileChangeKind.deleted
                  ? change.path
                  : change.kind == FileChangeKind.renamed
                  ? change.oldPath
                  : null;
              if (disappearedPath == null) return false;
              final normalizedDisappeared = _normalizedPath(disappearedPath);
              return normalizedLivePath == normalizedDisappeared ||
                  normalizedLivePath.startsWith('$normalizedDisappeared/');
            });
        if (!shouldRefreshLivePath) continue;
        if (!await Directory(pathToRefresh).exists()) {
          pathToRefresh = await _nearestExistingPath(
            pathToRefresh,
            _anchorPath ?? currentPath,
          );
        }
        if (!mounted) return;
        final affectedPaths = {
          ...event.affectedFolders.map(_normalizedPath),
          ...event.changedPaths.map(_normalizedPath),
        };
        bool invalidatesCachePath(String path) {
          final normalized = _normalizedPath(path);
          return affectedPaths.any(
            (affected) =>
                normalized == affected ||
                normalized.startsWith('$affected/') ||
                affected.startsWith('$normalized/'),
          );
        }

        _directoryCache.removeWhere((key, _) {
          final cachePath = key.replaceFirst(
            RegExp(r'^(image|document|audio|archive)Storage:'),
            '',
          );
          return invalidatesCachePath(cachePath);
        });
        _folderSnapshots.removeWhere((key, _) => invalidatesCachePath(key));
        _subfolderCache.removeWhere((path, _) => invalidatesCachePath(path));
        _statCache.removeWhere((path, _) => invalidatesCachePath(path));
        _itemCountCache.removeWhere(
          (key, _) => invalidatesCachePath(_itemCountCachePath(key)),
        );
        _subfolderCache.remove(pathToRefresh);
        _statCache.remove(pathToRefresh);
        final refreshKey = _directoryCacheKey(pathToRefresh);
        final currentRefresh = _fileChangeRefreshes[refreshKey];
        if (currentRefresh != null) {
          await currentRefresh;
          if (mounted) {
            await _loadRoot(pathToRefresh, markCacheUsed: false);
          }
          continue;
        }
        final refresh = _loadRoot(
          pathToRefresh,
          forceRefresh: true,
          targetedChange: true,
          markCacheUsed: false,
        );
        _fileChangeRefreshes[refreshKey] = refresh;
        try {
          await refresh;
        } finally {
          if (identical(_fileChangeRefreshes[refreshKey], refresh)) {
            _fileChangeRefreshes.remove(refreshKey);
          }
        }
      }
    } finally {
      _applyingFileChanges = false;
      if (mounted && _pendingFileChanges.isNotEmpty) {
        unawaited(_drainFileChangeEvents(_dir?.path ?? currentPath));
      }
    }
  }

  String _targetPath(String directoryPath, String name) =>
      '$directoryPath${directoryPath.endsWith(Platform.pathSeparator) ? '' : Platform.pathSeparator}$name';

  Future<void> _copyIncomingToPath(
    FileSystemEntity source,
    String targetPath,
    Directory destinationDirectory,
  ) async {
    final sourcePath = normalizeSortPath(source.path);
    final destinationPath = normalizeSortPath(destinationDirectory.path);
    if (source is Directory &&
        (destinationPath == sourcePath ||
            destinationPath.startsWith('$sourcePath/'))) {
      throw FileSystemException(
        'A folder cannot be copied into itself or one of its descendants',
        source.path,
      );
    }
    await _copyEntityToPath(source, targetPath);
  }

  Future<void> _copyEntityToPath(
    FileSystemEntity source,
    String targetPath,
  ) async {
    if (await FileSystemEntity.type(targetPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException(
        'An item with this name already exists',
        targetPath,
      );
    }

    if (source is File) {
      try {
        await source.copy(targetPath);
      } catch (_) {
        final partialFile = File(targetPath);
        if (await partialFile.exists()) await partialFile.delete();
        rethrow;
      }
      return;
    }
    if (source is Directory) {
      final targetDirectory = Directory(targetPath);
      await targetDirectory.create();
      try {
        await for (final child in source.list(followLinks: false)) {
          if (child is File || child is Directory) {
            await _copyEntityToPath(
              child,
              _targetPath(targetPath, _displayName(child.path)),
            );
          } else {
            throw FileSystemException(
              'Symbolic links cannot be copied',
              child.path,
            );
          }
        }
      } catch (_) {
        if (await targetDirectory.exists()) {
          await targetDirectory.delete(recursive: true);
        }
        rethrow;
      }
      return;
    }
    throw FileSystemException('This item type cannot be copied', source.path);
  }

  Future<void> _replaceWithIncoming(_CopyConflict conflict) async {
    final destination = _copySession.destination!;
    final stagedPath = await _stageIncoming(conflict.source, destination);
    final existing = await _entityAtPath(conflict.targetPath);
    if (existing == null) {
      await _renamePath(stagedPath, conflict.targetPath);
      return;
    }
    final backupPath = await _uniqueSiblingPath(destination.path, 'backup');
    var movedExisting = false;
    try {
      await existing.rename(backupPath);
      movedExisting = true;
      await _renamePath(stagedPath, conflict.targetPath);
    } catch (_) {
      try {
        if (movedExisting) {
          await _renamePath(backupPath, conflict.targetPath);
        }
      } finally {
        await _deletePath(stagedPath);
      }
      rethrow;
    }
    try {
      await _deletePath(backupPath);
    } catch (error) {
      debugPrint('Could not remove replaced-item backup $backupPath: $error');
    }
  }

  Future<void> _renameExistingAndCopy(
    _CopyConflict conflict,
    String newExistingName,
  ) async {
    final destination = _copySession.destination!;
    final stagedPath = await _stageIncoming(conflict.source, destination);
    final existing = await _entityAtPath(conflict.targetPath);
    if (existing == null) {
      await _renamePath(stagedPath, conflict.targetPath);
      return;
    }
    final renamedExistingPath = _targetPath(destination.path, newExistingName);
    if (await FileSystemEntity.type(renamedExistingPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await _deletePath(stagedPath);
      throw FileSystemException(
        'An item with this name already exists',
        renamedExistingPath,
      );
    }
    var movedExisting = false;
    try {
      await existing.rename(renamedExistingPath);
      movedExisting = true;
      await _renamePath(stagedPath, conflict.targetPath);
    } catch (_) {
      try {
        if (movedExisting) {
          await _renamePath(renamedExistingPath, conflict.targetPath);
        }
      } finally {
        await _deletePath(stagedPath);
      }
      rethrow;
    }
  }

  Future<String> _stageIncoming(
    FileSystemEntity source,
    Directory destination,
  ) async {
    final stagedPath = await _uniqueSiblingPath(destination.path, 'incoming');
    try {
      await _copyIncomingToPath(source, stagedPath, destination);
    } catch (_) {
      await _deletePath(stagedPath);
      rethrow;
    }
    return stagedPath;
  }

  Future<String> _uniqueSiblingPath(String parentPath, String label) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      final path = _targetPath(
        parentPath,
        '.modi-$label-${DateTime.now().microsecondsSinceEpoch}-$attempt',
      );
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return path;
      }
    }
    throw FileSystemException(
      'Cannot create a temporary copy path',
      parentPath,
    );
  }

  Future<FileSystemEntity?> _entityAtPath(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    return switch (type) {
      FileSystemEntityType.file => File(path),
      FileSystemEntityType.directory => Directory(path),
      FileSystemEntityType.link => Link(path),
      _ => null,
    };
  }

  Future<void> _deletePath(String path) async {
    final entity = await _entityAtPath(path);
    if (entity != null) {
      await entity.delete(recursive: entity is Directory);
    }
  }

  Future<void> _renamePath(String sourcePath, String targetPath) async {
    final source = await _entityAtPath(sourcePath);
    if (source == null) {
      throw FileSystemException('Item is no longer available', sourcePath);
    }
    await source.rename(targetPath);
  }

  Future<void> _deleteSelected() async {
    final items = _items.where((e) => _selected.contains(e.path)).toList();
    if (items.isEmpty) {
      _message('Delete is not available: no items are selected');
      return;
    }
    var folderCount = 0;
    var fileCount = 0;
    var totalBytes = 0;
    final visited = <String>{};
    Future<void> measure(FileSystemEntity entity) async {
      if (!visited.add(entity.path)) return;
      if (entity is Directory) {
        folderCount++;
        await for (final child in entity.list(followLinks: false)) {
          if (child is File || child is Directory) await measure(child);
        }
      } else if (entity is File) {
        fileCount++;
        totalBytes += await entity.length();
      }
    }

    try {
      final missingItems = <FileSystemEntity>[];
      for (final item in items) {
        if (!await _isEntityAvailable(item.path)) missingItems.add(item);
      }
      if (missingItems.isNotEmpty) {
        _message('Cannot delete: a selected item is no longer available');
        return;
      }
      for (final item in items) {
        await measure(item);
      }
    } on FileSystemException catch (error) {
      _message('Cannot calculate deletion size: ${error.message}');
      return;
    }
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirm deletion'),
        content: Text(
          'Delete $folderCount folder${folderCount == 1 ? '' : 's'} and '
          '$fileCount file${fileCount == 1 ? '' : 's'}?\n'
          'Total size of selected items: ${formatBytes(totalBytes)}.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('No'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Yes'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    var deleted = 0;
    final deletedPaths = <String>[];
    String? failure;
    for (final item in items) {
      try {
        await item.delete(recursive: item is Directory);
        deleted++;
        deletedPaths.add(item.path);
      } on FileSystemException catch (e) {
        failure ??= e.osError?.errorCode == 13
            ? 'Permission denied'
            : e.message;
      }
    }
    FileChangeNotifier.instance.publish([
      for (final path in deletedPaths)
        FileChange(kind: FileChangeKind.deleted, path: path),
    ]);
    setState(() {
      _selected.clear();
      _selectionMode = false;
    });
    _message(
      deleted > 0
          ? '$deleted item${deleted == 1 ? '' : 's'} deleted${failure == null ? '' : '; $failure'}'
          : 'Delete failed: ${failure ?? 'items could not be removed'}',
    );
  }

  String _displayName(String path) {
    if (_anchorPath != null && path == _anchorPath) {
      return widget.displayName ?? _storageDisplayName(path);
    }

    final normalizedPath = path.replaceAll('\\', '/');
    final trimmedPath = normalizedPath.endsWith('/')
        ? normalizedPath.substring(0, normalizedPath.length - 1)
        : normalizedPath;
    final separatorIndex = trimmedPath.lastIndexOf('/');
    return separatorIndex >= 0
        ? trimmedPath.substring(separatorIndex + 1)
        : trimmedPath;
  }

  List<MapEntry<String, String>> _breadcrumbSegments() {
    final currentPath = _dir?.path;
    if (currentPath == null) return const [];
    final root = _drivePathFor(currentPath);
    final normalizedRoot = _normalizedPath(root);
    final normalizedCurrent = _normalizedPath(currentPath);
    if (normalizedCurrent != normalizedRoot &&
        !normalizedCurrent.startsWith('$normalizedRoot/')) {
      return [MapEntry(root, _storageDisplayName(root))];
    }

    final result = <MapEntry<String, String>>[
      MapEntry(root, _storageDisplayName(root)),
    ];
    final relativePath = normalizedCurrent == normalizedRoot
        ? ''
        : normalizedCurrent.substring(normalizedRoot.length + 1);
    var path = root;
    for (final segment
        in relativePath.split('/').where((part) => part.isNotEmpty)) {
      path = path.endsWith(Platform.pathSeparator)
          ? '$path$segment'
          : '$path${Platform.pathSeparator}$segment';
      result.add(MapEntry(path, segment));
    }
    return result;
  }

  void _openBreadcrumbPath(String path) {
    final currentPath = _dir?.path;
    if (currentPath == null) return;
    if (_normalizedPath(path) == _normalizedPath(currentPath)) {
      setState(() => _showBreadcrumbPath = false);
      return;
    }
    _breadcrumbReturnPaths.add(currentPath);
    _beginScrollRestore(
      _ListScrollRestore(
        itemPath: _immediateChildPath(path, currentPath),
        fallbackOffset: _lastKnownScrollOffsets[_normalizedPath(path)] ?? 0,
      ),
    );
    _reportCurrentLocation(path);
    setState(() => _showBreadcrumbPath = false);
    _loadRoot(path);
  }

  String? _immediateChildPath(String ancestorPath, String descendantPath) {
    var child = Directory(descendantPath);
    final ancestor = _normalizedPath(ancestorPath);
    while (_normalizedPath(child.parent.path) != ancestor) {
      if (_normalizedPath(child.parent.path) == _normalizedPath(child.path)) {
        return null;
      }
      child = child.parent;
    }
    return child.path;
  }

  Widget _breadcrumbTitle() {
    return _BreadcrumbTitle(
      segments: _breadcrumbSegments(),
      onTap: _openBreadcrumbPath,
    );
  }

  String _storageDisplayName(String path) {
    final normalized = path
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'/+$'), '');
    final lower = normalized.toLowerCase();

    if (lower == '/storage/emulated/0' ||
        lower == '/storage/self/primary' ||
        lower == '/sdcard') {
      return 'Internal Storage';
    }

    final name = normalized.split('/').last;
    if (name.isEmpty) return 'External Storage';

    // Android commonly mounts removable media as /storage/XXXX-XXXX.  The
    // identifier is not a useful display label, so use a friendly fallback.
    final isMountId = RegExp(
      r'^[0-9a-f]{4,}[-_][0-9a-f]{4,}$',
      caseSensitive: false,
    ).hasMatch(name);
    if (isMountId) return 'External Storage';

    // Some devices expose the volume label in the mount-point name.
    final readable = name.replaceAll(RegExp(r'[_-]+'), ' ').trim();
    if (readable.isEmpty || readable.toLowerCase() == 'storage') {
      return 'External Storage';
    }
    return readable
        .split(RegExp(r'\s+'))
        .map(
          (word) => word.isEmpty
              ? word
              : '${word[0].toUpperCase()}${word.substring(1)}',
        )
        .join(' ');
  }

  Widget? buildCopyPanel() {
    if (!_copySession.isPanelVisibleFor(widget.copySessionOwner)) return null;
    final sources = _copySession.sources;
    if (sources.isEmpty) return null;
    final isUnavailable = _dir == null || _copySession.isPasting;
    final theme = Theme.of(context);

    Widget button(
      String label,
      VoidCallback? onPressed, {
      bool destructive = false,
    }) {
      return Expanded(
        child: TextButton(
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            minimumSize: const Size(0, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            foregroundColor: destructive ? theme.colorScheme.error : null,
          ),
          onPressed: onPressed,
          child: Text(
            label,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        ),
      );
    }

    Widget actionPanel({
      required String message,
      required List<Widget> actions,
    }) {
      return SizedBox(
        height: _copySession.panelHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Column(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ),
              Row(children: actions),
            ],
          ),
        ),
      );
    }

    final Widget panelContent;
    switch (_copySession.step) {
      case _CopyPanelStep.standard:
        final actionName = _copySession.isCut ? 'Move' : 'Copy';
        panelContent = SizedBox(
          height: _copySession.panelHeight,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: MarqueeText(
                    '$actionName: ${sources.whereType<Directory>().length} folders and ${sources.whereType<File>().length} files',
                    style: theme.textTheme.bodySmall?.copyWith(fontSize: 12),
                    styleMode: MarqueeStyle.pauseAndLoop,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: Row(
                    children: [
                      Expanded(
                        child: TextButton(
                          style: TextButton.styleFrom(
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(0, 36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: isUnavailable ? null : _pasteCopiedItems,
                          child: isUnavailable
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Text(
                                  'Paste',
                                  style: TextStyle(fontSize: 12),
                                ),
                        ),
                      ),
                      Expanded(
                        child: TextButton(
                          style: TextButton.styleFrom(
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(0, 36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            foregroundColor: theme.colorScheme.error,
                          ),
                          onPressed: _copySession.isPasting
                              ? null
                              : _cancelCopyMode,
                          child: const Text(
                            'Cancel',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      case _CopyPanelStep.chooseNonConflicting:
        final conflictCount = _copySession.conflicts.length;
        final nonConflictCount = sources.length - conflictCount;
        panelContent = actionPanel(
          message:
              '$conflictCount item${conflictCount == 1 ? '' : 's'} already ${conflictCount == 1 ? 'exists' : 'exist'}, paste the non-conflicting $nonConflictCount item${nonConflictCount == 1 ? '' : 's'}?',
          actions: [
            button(
              'Yes',
              _copySession.isPasting
                  ? null
                  : () => _chooseNonConflictingItems(true),
            ),
            button(
              'No',
              _copySession.isPasting
                  ? null
                  : () => _chooseNonConflictingItems(false),
            ),
            button(
              'Back',
              _copySession.isPasting ? null : _goBackFromConflictPrompt,
            ),
          ],
        );
      case _CopyPanelStep.chooseConflictScope:
        final conflictCount = _copySession.conflicts.length;
        final folderCount = _copySession.conflicts
            .where((conflict) => conflict.source is Directory)
            .length;
        final fileCount = _copySession.conflicts
            .where((conflict) => conflict.source is File)
            .length;
        final renameParts = <String>[];
        if (folderCount > 0) {
          renameParts.add('$folderCount folder${folderCount == 1 ? '' : 's'}');
        }
        if (fileCount > 0) {
          renameParts.add('$fileCount file${fileCount == 1 ? '' : 's'}');
        }
        final renameSummary = renameParts.isEmpty
            ? ''
            : ' Rename ${renameParts.join(' and ')}?';
        final summaryMessage =
            '$conflictCount item${conflictCount == 1 ? '' : 's'} already ${conflictCount == 1 ? 'exists' : 'exist'}.$renameSummary';

        panelContent = actionPanel(
          message: summaryMessage,
          actions: [
            button(
              'Apply to all ${_copySession.conflicts.length}',
              () => _chooseConflictScope(_CopyConflictMode.applyAll),
            ),
            button(
              'Choose separately',
              () => _chooseConflictScope(_CopyConflictMode.separate),
            ),
            button('Back', _goBackFromConflictPrompt),
          ],
        );
      case _CopyPanelStep.resolveConflict:
        final conflict = _copySession.currentConflict;
        final name = conflict == null ? '' : _displayName(conflict.targetPath);
        final isMultiConflictFlow = _copySession.startedWithMultipleConflicts;
        final incomingItemName = _copySession.isCut
            ? 'moved item'
            : 'copied item';
        panelContent = actionPanel(
          message:
              "'$name' already exists here. Replace it with the $incomingItemName, rename the $incomingItemName, or cancel this single conflict.",
          actions: [
            button(
              'Replace',
              _copySession.isPasting
                  ? null
                  : () => _chooseConflictAction(_CopyConflictAction.replace),
            ),
            button(
              'Rename',
              _copySession.isPasting
                  ? null
                  : () => _chooseConflictAction(_CopyConflictAction.renameNew),
            ),
            button(
              isMultiConflictFlow ? 'Back' : 'Cancel',
              _copySession.isPasting
                  ? null
                  : (isMultiConflictFlow
                        ? _goBackFromConflictPrompt
                        : _showConflictCancelChoices),
              destructive: !isMultiConflictFlow,
            ),
          ],
        );
      case _CopyPanelStep.chooseRename:
        final conflict = _copySession.currentConflict;
        final name = conflict == null ? '' : _displayName(conflict.targetPath);
        panelContent = actionPanel(
          message:
              "Rename '$name' to keep both items. Choose whether to rename the existing item or the incoming item.",
          actions: [
            button(
              'Rename existing',
              () => _chooseRenameAction(_CopyConflictAction.renameExisting),
            ),
            button(
              'Rename new',
              () => _chooseRenameAction(_CopyConflictAction.renameNew),
            ),
            button('Back', _goBackFromConflictPrompt),
          ],
        );
      case _CopyPanelStep.chooseApplyAllRenameTarget:
        panelContent = actionPanel(
          message: 'Choose which items to rename for all conflicts.',
          actions: [
            button(
              'Rename existing (old)',
              () => _chooseApplyAllRenameTarget(
                _CopyConflictAction.renameExisting,
              ),
            ),
            button(
              'Rename new items',
              () => _chooseApplyAllRenameTarget(_CopyConflictAction.renameNew),
            ),
            button('Back', _goBackFromConflictPrompt),
          ],
        );
      case _CopyPanelStep.chooseApplyAllRenameMethod:
        panelContent = actionPanel(
          message: 'Choose how to name the items.',
          actions: [
            button('Rename in series', () {
              _chooseApplyAllRenameMethod(series: true);
            }),
            button('Rename manually', () {
              _chooseApplyAllRenameMethod(series: false);
            }),
            button('Back', _goBackFromConflictPrompt),
          ],
        );
      case _CopyPanelStep.chooseApplyAllSeriesStyle:
        panelContent = actionPanel(
          message: 'Choose how to create the numbered names.',
          actions: [
            button(
              'Use each item name',
              () => _chooseApplyAllSeriesStyle(
                _ApplyAllSeriesStyle.keepItemNames,
              ),
            ),
            button(
              'Use a new name',
              () => _chooseApplyAllSeriesStyle(
                _ApplyAllSeriesStyle.useNewBaseName,
              ),
            ),
            button('Back', _goBackFromConflictPrompt),
          ],
        );
      case _CopyPanelStep.cancelChoice:
        final cancelMode = _copySession.cancelMode;
        final isSeparate = cancelMode == _CopyCancelMode.separate;
        final isInitial = cancelMode == _CopyCancelMode.initial;
        panelContent = actionPanel(
          message: isSeparate
              ? 'Choose how much of this paste to cancel'
              : 'Choose how much of this paste to cancel',
          actions: [
            button(
              isSeparate ? 'Cancel this and remaining' : 'Cancel all',
              () => _chooseCancelOutcome(cancelAll: true),
              destructive: true,
            ),
            button(
              isSeparate
                  ? 'Cancel only this'
                  : isInitial
                  ? 'Paste non-conflicting'
                  : 'Cancel conflicts only',
              () => _chooseCancelOutcome(cancelAll: false),
              destructive: !isSeparate,
            ),
            button('Back', _goBackFromConflictPrompt),
          ],
        );
    }

    return SafeArea(
      top: false,
      child: Material(
        elevation: 8,
        color: theme.colorScheme.surfaceContainerHigh,
        child: panelContent,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen<AsyncValue<List<SortRule>>>(sortRulesProvider, (previous, next) {
      final rules = next.asData?.value;
      if (rules != null) _applyEffectiveSort(rules);
    });
    ref.listen<bool>(foldersFirstProvider, (previous, next) {
      if (_dir != null) _applyEffectiveSort(_currentRules());
    });
    ref.listen<List<FileTypeCategory>>(fileTypeCategoriesProvider, (
      previous,
      next,
    ) {
      if (!_isCategoryTab || _dir == null) return;
      _imageContentCache.removeWhere((key, _) => key.startsWith('documents:'));
      _imageContentCache.removeWhere((key, _) => key.startsWith('audio:'));
      _imageContentCache.clear();
      _itemCountCache.clear();
      if (ref.read(appSettingsProvider).includeOtherDrivesInCategoryPages &&
          _dir != null &&
          _normalizedPath(_dir!.path) ==
              _normalizedPath(_categoryInitialPath ?? '')) {
        unawaited(_refreshCategoryDriveOptions(_allCategoryDrives));
      } else if (_dir != null) {
        _loadRoot(_dir!.path, forceRefresh: true);
      }
    });
    ref.listen<AppSettings>(appSettingsProvider, (previous, next) {
      if (_isCategoryTab &&
          previous?.includeOtherDrivesInCategoryPages !=
              next.includeOtherDrivesInCategoryPages) {
        unawaited(_refreshCategoryDriveOptions(_allCategoryDrives));
      }
      if (previous?.showHiddenFiles != next.showHiddenFiles ||
          previous?.showNomediaFiles != next.showNomediaFiles ||
          previous?.blacklistedPaths != next.blacklistedPaths ||
          previous?.whitelistedPaths != next.whitelistedPaths ||
          (_isCategoryTab &&
              previous?.hideAndroidFoldersInCategoryPages !=
                  next.hideAndroidFoldersInCategoryPages)) {
        _directoryCache.clear();
        _imageContentCache.clear();
        _subfolderCache.clear();
        _itemCountCache.clear();
        if (_isCategoryTab &&
            next.includeOtherDrivesInCategoryPages &&
            _dir != null &&
            _normalizedPath(_dir!.path) ==
                _normalizedPath(_categoryInitialPath ?? '')) {
          unawaited(_refreshCategoryDriveOptions(_allCategoryDrives));
        } else if (_dir != null) {
          _loadRoot(_dir!.path, forceRefresh: true);
        }
      }
    });
    ref.listen<AsyncValue<List<StorageDevice>>>(
      availableStorageDevicesProvider,
      (_, next) {
        final devices = next.asData?.value;
        if (devices == null || !_isCategoryTab || !mounted) return;
        unawaited(_refreshCategoryDriveOptions(devices));
      },
    );
    final settings = ref.watch(appSettingsProvider);
    final visibleSelectionCount = _displayItems
        .where((item) => _selected.contains(item.path))
        .length;
    final toolbarHeight =
        (kToolbarHeight * 0.80 + (settings.textSizeOffset - 1) * 2)
            .clamp(40, kToolbarHeight)
            .toDouble();
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: toolbarHeight,
        leading: _showBreadcrumbPath
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Close path',
                onPressed: () => setState(() => _showBreadcrumbPath = false),
              )
            : _selectionMode
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () {
                  setState(() {
                    _selectionMode = false;
                    _selected.clear();
                  });
                },
              )
            : Consumer(
                builder: (context, ref, _) {
                  return IconButton(
                    icon: const Icon(Icons.menu),
                    onPressed: () =>
                        ref.read(settingsPanelProvider.notifier).toggle(),
                  );
                },
              ),
        title: _selectionMode
            ? Text(
                '$visibleSelectionCount/${_displayItems.length} selected',
                style: const TextStyle(fontSize: 19),
              )
            : _showBreadcrumbPath
            ? _breadcrumbTitle()
            : SizedBox(
                width: double.infinity,
                child: InkWell(
                  onTap: _dir == null || _showCategoryDrivePicker
                      ? null
                      : () => setState(() => _showBreadcrumbPath = true),
                  child: SizedBox(
                    height: kToolbarHeight * 0.8,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: MarqueeText(
                        _showCategoryDrivePicker
                            ? widget.displayName ?? 'Category'
                            : _dir == null
                            ? 'Storage'
                            : _displayName(_dir!.path),
                        style: const TextStyle(fontSize: 19),
                        styleMode: MarqueeStyle.pauseAndLoop,
                      ),
                    ),
                  ),
                ),
              ),
        actions: [
          if (!_selectionMode)
            ValueListenableBuilder<bool>(
              valueListenable: _refreshingNotifier,
              builder: (context, refreshing, _) => IconButton(
                tooltip: refreshing ? 'Refreshing...' : 'Refresh',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed:
                    (_dir == null && !_showCategoryDrivePicker) || refreshing
                    ? null
                    : _refreshCurrentPage,
                icon: Icon(
                  Icons.refresh,
                  color: refreshing ? Theme.of(context).disabledColor : null,
                ),
              ),
            ),
          if (!_selectionMode)
            SearchActionButton(
              sessionId: widget.searchSessionId,
              scope: _searchScope(),
              onResultSelected: (result) async {
                if (!mounted) return;
                if (result.isDirectory) {
                  _breadcrumbReturnPaths.clear();
                  _beginTopScrollReset(result.path);
                  _reportCurrentLocation(result.path);
                  await _loadRoot(result.path);
                } else {
                  await _openFileWithDetectedCategory(File(result.path));
                }
              },
              key: const ValueKey('storage-search-action'),
            ),
          ContentSizedMenuButton<String>(
            builder: (context, openMenu) => IconButton(
              key: _menuKey,
              tooltip: 'More options',
              padding: EdgeInsets.zero,
              onPressed: openMenu,
              icon: const Icon(Icons.more_vert),
            ),
            onOpened: () {
              if (_showBreadcrumbPath) {
                setState(() => _showBreadcrumbPath = false);
              }
            },
            onSelected: _handleMenu,
            itemBuilder: (_) => _menuItems(),
          ),
        ],
      ),
      body: Listener(
        onPointerDown: (_) {
          _activePointerCount++;
          if (_showBreadcrumbPath) {
            setState(() => _showBreadcrumbPath = false);
          }
        },
        onPointerUp: (_) {
          if (_activePointerCount > 0) _activePointerCount--;
          _scheduleFolderRefreshApply();
          _scheduleCategoryRefreshApply();
        },
        onPointerCancel: (_) {
          if (_activePointerCount > 0) _activePointerCount--;
          _scheduleFolderRefreshApply();
          _scheduleCategoryRefreshApply();
        },
        child: _showCategoryDrivePicker
            ? _buildCategoryDrivePicker()
            : _dir == null
            ? const Center(child: CircularProgressIndicator())
            : LayoutBuilder(
                builder: (context, constraints) {
                  final isGrid = settings.defaultViewMode == 'grid';
                  final spacingScale = fontScaledSpacing(context, 1);
                  if (isGrid) {
                    final crossAxisExtent = constraints.maxWidth - 16;
                    _gridColumnCount =
                        (crossAxisExtent / ((220 + 8) * spacingScale))
                            .ceil()
                            .clamp(1, 1000)
                            .toInt();
                  }
                  final list = ValueListenableBuilder<int>(
                    valueListenable: _itemsRevision,
                    builder: (context, _, _) => isGrid
                        ? GridView.builder(
                            controller: _listScrollController,
                            padding: const EdgeInsets.all(8),
                            gridDelegate:
                                SliverGridDelegateWithMaxCrossAxisExtent(
                                  maxCrossAxisExtent: 220 * spacingScale,
                                  mainAxisExtent: 70.4 * spacingScale,
                                  crossAxisSpacing: 8 * spacingScale,
                                  mainAxisSpacing: 8 * spacingScale,
                                ),
                            itemCount: _displayItems.length,
                            itemBuilder: (context, index) {
                              final item = _displayItems[index];
                              final key = _itemKeys.putIfAbsent(
                                item.path,
                                GlobalKey.new,
                              );
                              return KeyedSubtree(
                                key: key,
                                child: _buildStorageItem(
                                  item,
                                  settings,
                                  grid: true,
                                ),
                              );
                            },
                          )
                        : ListView.builder(
                            controller: _listScrollController,
                            itemExtent:
                                (_detailsEnabled(settings) ? 56 : 44) *
                                spacingScale,
                            itemCount: _displayItems.length,
                            itemBuilder: (context, index) {
                              final item = _displayItems[index];
                              final key = _itemKeys.putIfAbsent(
                                item.path,
                                GlobalKey.new,
                              );
                              return KeyedSubtree(
                                key: key,
                                child: _buildStorageItem(item, settings),
                              );
                            },
                          ),
                  );
                  final restoring = _pendingScrollRestore != null;
                  return NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      if (notification is ScrollStartNotification) {
                        _isListScrolling = true;
                      } else if (notification is ScrollEndNotification) {
                        _isListScrolling = false;
                        final pending = _pendingScanResult;
                        if (pending != null &&
                            _dir != null &&
                            _normalizedPath(_dir!.path) ==
                                _normalizedPath(pending.directory.path)) {
                          _pendingScanResult = null;
                          setState(() {
                            _dir = pending.directory;
                            _items = pending.items;
                          });
                          _copySession.notifyChanged();
                        }
                        _scheduleCategoryRefreshApply();
                      }
                      return false;
                    },
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        IgnorePointer(
                          ignoring: restoring,
                          child: Opacity(
                            opacity: restoring ? 0 : 1,
                            child: Scrollbar(
                              controller: _listScrollController,
                              thumbVisibility: true,
                              interactive: true,
                              child: list,
                            ),
                          ),
                        ),
                        if (restoring)
                          const Center(child: CircularProgressIndicator()),
                      ],
                    ),
                  );
                },
              ),
      ),
    );
  }

  Widget _buildStorageItem(
    FileSystemEntity entity,
    AppSettings settings, {
    bool grid = false,
  }) {
    final name = _displayName(entity.path);
    final detailsEnabled = _detailsEnabled(settings);
    final leading = _selectionMode
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _selected.contains(entity.path)
                    ? Icons.check_box
                    : Icons.check_box_outline_blank,
              ),
              const SizedBox(width: 8),
              _storageItemLeading(entity),
            ],
          )
        : _storageItemLeading(entity);
    final text = _storageItemText(entity, name, settings, detailsEnabled);

    final content = StorageEntryRow(
      leading: leading,
      content: text,
      selected: _selected.contains(entity.path),
      detailsEnabled: detailsEnabled,
      grid: grid,
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) {
        _longPressTriggered = false;
        _pressTimer?.cancel();
        _pressTimer = Timer(selectionLongPressDelay, () {
          _pressTimer = null;
          if (!mounted) return;
          setState(() {
            _selectionMode = true;
            _selected.add(entity.path);
            _longPressTriggered = true;
          });
        });
      },
      onTapUp: (_) {
        _pressTimer?.cancel();
        _pressTimer = null;
        if (!_longPressTriggered) unawaited(_openEntity(entity));
      },
      onTapCancel: () {
        _pressTimer?.cancel();
        _pressTimer = null;
        _longPressTriggered = false;
      },
      child: content,
    );
  }

  bool _detailsEnabled(AppSettings settings) =>
      (settings.defaultViewMode != 'grid' &&
          (settings.showModifiedDate || settings.showModifiedTime)) ||
      settings.showFolderItemCount ||
      settings.showFileSize;

  Widget _storageItemLeading(FileSystemEntity entity) {
    final extension = entity is File
        ? _fileExtension(_displayName(entity.path)).toLowerCase()
        : '';
    if (entity is File &&
        FileTypeCategory.categoryForExtension(
              extension,
              categories: ref.read(fileTypeCategoriesProvider),
            ) ==
            'Image') {
      return GestureDetector(
        onTap: _selectionMode
            ? null
            : () => unawaited(_openImageThumbnail(entity)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            width: 36,
            height: 36,
            child: ImageFilePreview(
              path: entity.path,
              fit: BoxFit.cover,
              loadingBuilder: (_) =>
                  FileTypeIcon(extension: extension, size: 24),
              errorBuilder: (_, _, _) =>
                  FileTypeIcon(extension: extension, size: 24),
            ),
          ),
        ),
      );
    }
    final drive = _storageRootPaths
        .where(
          (root) => _normalizedPath(
            entity.path,
          ).startsWith('${_normalizedPath(root)}/'),
        )
        .fold<String?>(null, (best, root) {
          if (best == null || root.length > best.length) return root;
          return best;
        });
    final normalizedPath = _normalizedPath(entity.path);
    final relativePath = drive == null
        ? null
        : normalizedPath.substring(_normalizedPath(drive).length + 1);
    return FileTypeIcon(
      extension: extension,
      isFolder: entity is Directory,
      path: entity is File ? entity.path : null,
      driveId: drive == null ? null : _storageIdsByRoot[_normalizedPath(drive)],
      relativePath: relativePath,
      size: 24,
      thumbnailSize: 36,
    );
  }

  Widget _storageItemText(
    FileSystemEntity entity,
    String name,
    AppSettings settings,
    bool detailsEnabled,
  ) {
    final displayName = displayFileName(
      name,
      showExtension: settings.showFileExtension,
      isDirectory: entity is Directory,
    );
    final canShowDateTime = settings.defaultViewMode != 'grid';
    final mutedStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontSize: (Theme.of(context).textTheme.titleMedium?.fontSize ?? 16) - 4,
    );
    final itemNameStyle = Theme.of(context).textTheme.titleMedium?.copyWith(
      fontSize: (Theme.of(context).textTheme.titleMedium?.fontSize ?? 16) + 1,
    );
    if (!detailsEnabled) {
      return _storageItemName(displayName, itemNameStyle);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _storageItemName(displayName, itemNameStyle),
        const SizedBox(height: 2),
        Row(
          children: [
            Expanded(
              child: entity is Directory && settings.showFolderItemCount
                  ? _metadataText(
                      _itemCountFor(entity, settings),
                      (count) => '$count ${count == 1 ? 'item' : 'items'}',
                      mutedStyle,
                      alignment: Alignment.centerLeft,
                    )
                  : entity is File && settings.showFileSize
                  ? _metadataText(
                      _statFor(entity),
                      (stat) => formatBytes(stat.size),
                      mutedStyle,
                      alignment: Alignment.centerLeft,
                    )
                  : const SizedBox.shrink(),
            ),
            if (canShowDateTime && settings.showModifiedTime)
              Expanded(
                child: _metadataText(
                  _statFor(entity),
                  (stat) => _timeLabel(stat.modified),
                  mutedStyle,
                  alignment: Alignment.center,
                ),
              ),
            if (canShowDateTime && settings.showModifiedDate)
              Expanded(
                child: _metadataText(
                  _statFor(entity),
                  (stat) => _dateLabel(stat.modified),
                  mutedStyle,
                  alignment: Alignment.centerRight,
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _storageItemName(String name, TextStyle? style) {
    return MarqueeText(
      name,
      style: style,
      textAlign: TextAlign.left,
      styleMode: MarqueeStyle.pauseAndLoop,
      isActive: MarqueeVisibility.isVisibleOf(context),
    );
  }

  Widget _metadataText<T>(
    Future<T> future,
    String Function(T value) label,
    TextStyle? style, {
    Alignment alignment = Alignment.centerRight,
  }) => Align(
    alignment: alignment,
    child: FutureBuilder<T>(
      future: future,
      builder: (context, snapshot) => Text(
        snapshot.hasError
            ? 'Unavailable'
            : !snapshot.hasData
            ? '…'
            : label(snapshot.requireData),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    ),
  );

  Future<FileStat> _statFor(FileSystemEntity entity) {
    final cached = _statCache.remove(entity.path);
    if (cached != null) {
      _statCache[entity.path] = cached;
      return cached;
    }
    final request = entity.stat();
    _putBounded(_statCache, entity.path, request, 5000);
    return request;
  }

  void _invalidateMetadataCache(String directoryPath) {
    final normalized = _normalizedPath(directoryPath);
    _imageContentCache.clear();
    _folderSnapshots.removeWhere((key, _) {
      final candidate = _normalizedPath(key);
      return candidate == normalized || candidate.startsWith('$normalized/');
    });
    _directoryCache.removeWhere((key, _) {
      final candidate = _normalizedPath(
        key.startsWith('imageStorage:')
            ? key.substring('imageStorage:'.length)
            : key.startsWith('documentStorage:')
            ? key.substring('documentStorage:'.length)
            : key,
      );
      return candidate == normalized ||
          candidate.startsWith('$normalized${Platform.pathSeparator}');
    });
    _statCache.removeWhere((path, _) {
      final candidate = _normalizedPath(path);
      return candidate == normalized || candidate.startsWith('$normalized/');
    });
    _itemCountCache.removeWhere(
      (key, _) => _normalizedPath(_itemCountCachePath(key)) == normalized,
    );
  }

  String _itemCountCachePath(String key) {
    for (final prefix in const [
      'all:',
      'images:',
      'documents:',
      'audio:',
      'archives:',
    ]) {
      if (key.startsWith(prefix)) return key.substring(prefix.length);
    }
    return key;
  }

  Future<int> _itemCountFor(Directory directory, AppSettings settings) {
    final category = widget.audioOnly
        ? 'audio'
        : widget.archiveOnly
        ? 'archives'
        : widget.documentOnly
        ? 'documents'
        : widget.imageOnly
        ? 'images'
        : 'all';
    final countCacheKey = '$category:${directory.path}';
    if (_itemCountCache.containsKey(countCacheKey)) {
      final cached = _itemCountCache.remove(countCacheKey)!;
      _itemCountCache[countCacheKey] = cached;
      return cached;
    }
    final request = _computeItemCount(directory, settings);
    _putBounded(_itemCountCache, countCacheKey, request, 5000);
    return request;
  }

  Future<int> _computeItemCount(
    Directory directory,
    AppSettings settings,
  ) async {
    if (!settings.showNomediaFiles &&
        await _isInsideNoMediaDirectory(directory)) {
      return 0;
    }
    final children = await directory.list(followLinks: false).toList();
    final visibleChildren = children.where((child) {
      if (!_isInSharedScanScope(child.path)) return false;
      final name = _displayName(child.path);
      if (name == '.nomedia' && !settings.showNomediaFiles) return false;
      return _isPathVisible(
        child.path,
        isDirectory: child is Directory,
        showHiddenFiles: name == '.nomedia' ? true : settings.showHiddenFiles,
      );
    });

    if (!_isCategoryTab) {
      return visibleChildren.length;
    }

    final documentExtensions = widget.documentOnly
        ? (ref
                      .read(fileTypeCategoriesProvider)
                      .where((category) => category.name == 'Documents')
                      .firstOrNull
                      ?.extensions ??
                  FileTypeCategory.documentsExtensions)
              .toSet()
        : const <String>{};
    final archiveExtensions = widget.archiveOnly
        ? _categoryExtensions('Archives')
        : const <String>{};
    final audioExtensions = widget.audioOnly
        ? (ref
                      .read(fileTypeCategoriesProvider)
                      .where((category) => category.name == 'Audio')
                      .firstOrNull
                      ?.extensions
                      .map(FileTypeCategory.normalizeExtension) ??
                  const <String>[])
              .toSet()
        : const <String>{};
    var count = 0;
    for (final child in visibleChildren) {
      if (child is File) {
        final extension = _fileExtension(
          _displayName(child.path),
        ).toLowerCase();
        final matches = widget.documentOnly
            ? documentExtensions.contains(extension)
            : widget.audioOnly
            ? audioExtensions.contains(extension)
            : widget.archiveOnly
            ? archiveExtensions.contains(extension)
            : _isImageFile(child);
        if (matches) count++;
      } else if (child is Directory) {
        final containsMatch = widget.documentOnly
            ? await _containsDocument(child, documentExtensions)
            : widget.audioOnly
            ? await _containsCategoryAudio(child, audioExtensions)
            : widget.archiveOnly
            ? await _containsCategoryFiles(child, archiveExtensions)
            : await _containsImage(child);
        if (containsMatch) count++;
      }
    }
    return count;
  }

  Future<bool> _isInsideNoMediaDirectory(Directory directory) async {
    final path = _normalizedPath(directory.path);
    final root = _storageRootPaths
        .map(_normalizedPath)
        .where(
          (candidate) => path == candidate || path.startsWith('$candidate/'),
        )
        .fold<String?>(
          null,
          (current, candidate) =>
              current == null || candidate.length > current.length
              ? candidate
              : current,
        );
    if (root == null || path == root) return false;

    var current = directory;
    while (_normalizedPath(current.path) != root) {
      if (await File(
        '${current.path}${Platform.pathSeparator}.nomedia',
      ).exists()) {
        return true;
      }
      final parent = current.parent;
      if (_normalizedPath(parent.path) == _normalizedPath(current.path)) break;
      current = parent;
    }
    return false;
  }

  String _normalizedPath(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');

  String _dateLabel(DateTime modified) =>
      '${modified.year.toString().padLeft(4, '0')}-'
      '${modified.month.toString().padLeft(2, '0')}-'
      '${modified.day.toString().padLeft(2, '0')}';

  String _timeLabel(DateTime modified) => formatClockTime(
    modified,
    use24HourTime: ref.read(appSettingsProvider).use24HourTime,
  );

  @override
  bool get wantKeepAlive => true;
}

class _BreadcrumbTitle extends StatefulWidget {
  const _BreadcrumbTitle({required this.segments, required this.onTap});

  final List<MapEntry<String, String>> segments;
  final ValueChanged<String> onTap;

  @override
  State<_BreadcrumbTitle> createState() => _BreadcrumbTitleState();
}

class _BreadcrumbTitleState extends State<_BreadcrumbTitle> {
  late List<TapGestureRecognizer> _recognizers;

  @override
  void initState() {
    super.initState();
    _recognizers = _createRecognizers();
  }

  @override
  void didUpdateWidget(covariant _BreadcrumbTitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    final segmentsChanged = oldWidget.segments.length != widget.segments.length
        ? true
        : List.generate(
            oldWidget.segments.length,
            (index) =>
                oldWidget.segments[index].key != widget.segments[index].key ||
                oldWidget.segments[index].value != widget.segments[index].value,
          ).contains(true);
    if (segmentsChanged) {
      _disposeRecognizers();
      _recognizers = _createRecognizers();
    }
  }

  List<TapGestureRecognizer> _createRecognizers() => [
    for (final segment in widget.segments)
      TapGestureRecognizer()..onTap = () => widget.onTap(segment.key),
  ];

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final segments = widget.segments;
    final textSpan = TextSpan(
      style: const TextStyle(fontSize: 16),
      children: [
        for (var index = 0; index < segments.length; index++) ...[
          if (index > 0) const TextSpan(text: ' / '),
          TextSpan(
            text: segments[index].value,
            recognizer: _recognizers[index],
          ),
        ],
      ],
    );
    final label = segments.map((segment) => segment.value).join(' / ');
    return SizedBox(
      height: kToolbarHeight * 0.8,
      width: double.infinity,
      child: Center(
        child: MarqueeText(
          label,
          textSpan: textSpan,
          style: const TextStyle(fontSize: 16),
          styleMode: MarqueeStyle.pauseAndLoop,
          isManuallyScrollable: true,
        ),
      ),
    );
  }
}

String _encodeCompressedCategoryDirectories(Map<String, Object?> value) =>
    base64Encode(gzip.encode(utf8.encode(jsonEncode(value))));

Map<String, Object?> _decodeCompressedCategoryDirectories(String encoded) {
  final decoded = jsonDecode(utf8.decode(gzip.decode(base64Decode(encoded))));
  if (decoded is! Map) {
    throw const FormatException('Cached category directories are invalid');
  }
  return Map<String, Object?>.from(decoded);
}

Map<String, Object?> _snapshotFolderListing(Map<String, Object?> arguments) {
  final directoryPath = arguments['directoryPath']! as String;
  final entries = <Map<String, Object?>>[];
  var complete = true;
  int directoryModified;
  try {
    directoryModified = Directory(
      directoryPath,
    ).statSync().modified.millisecondsSinceEpoch;
  } on FileSystemException {
    directoryModified = 0;
    complete = false;
  }
  for (final rawEntry in arguments['entries']! as List) {
    final item = Map<String, Object?>.from(rawEntry as Map);
    final path = item['path']! as String;
    final isDirectory = item['isDirectory']! as bool;
    try {
      final stat = (isDirectory ? Directory(path) : File(path)).statSync();
      item['size'] = stat.size;
      item['modified'] = stat.modified.millisecondsSinceEpoch;
    } on FileSystemException {
      complete = false;
    }
    entries.add(item);
  }
  return {
    'directoryModified': directoryModified,
    'entries': entries,
    'complete': complete,
  };
}

Future<Map<String, Object?>> scanCategoryDirectoryTree(
  Map<String, Object?> arguments,
) async {
  final rootPath = arguments['rootPath']! as String;
  final normalizedRootPath = arguments['normalizedRootPath']! as String;
  final driveRootPath = arguments['driveRootPath']! as String;
  final extensions = (arguments['extensions']! as List).cast<String>().toSet();
  final showHiddenFiles = arguments['showHiddenFiles']! as bool;
  final showNomediaFiles = arguments['showNomediaFiles']! as bool;
  final hideAndroidFolders = arguments['hideAndroidFolders']! as bool;
  final blacklistedPaths = (arguments['blacklistedPaths'] as List? ?? const [])
      .cast<String>();
  final whitelistedPaths = (arguments['whitelistedPaths'] as List? ?? const [])
      .cast<String>();
  final directories = <String, List<Map<String, Object?>>>{};
  final errors = <String>[];

  String normalize(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');

  String displayName(String path) {
    final normalized = path.replaceAll('\\', '/');
    return normalized.split('/').where((part) => part.isNotEmpty).lastOrNull ??
        path;
  }

  String extension(String name) {
    final separator = name.lastIndexOf('.');
    return separator < 0 ? '' : name.substring(separator).toLowerCase();
  }

  Map<String, Object?> entrySnapshot(
    FileSystemEntity entry, {
    required bool isDirectory,
  }) {
    try {
      final stat = entry.statSync();
      return {
        'path': entry.path,
        'isDirectory': isDirectory,
        'size': stat.size,
        'modified': stat.modified.millisecondsSinceEpoch,
      };
    } on FileSystemException {
      return {'path': entry.path, 'isDirectory': isDirectory};
    }
  }

  Future<bool> scanDirectory(Directory directory) async {
    final normalizedDirectory = normalize(directory.path);
    if (normalizedDirectory != normalizedRootPath &&
        !normalizedDirectory.startsWith('$normalizedRootPath/')) {
      return false;
    }
    if (!FileVisibility.shouldShow(
      path: directory.path,
      isDirectory: true,
      showHiddenFiles: showHiddenFiles,
      blacklistedPaths: blacklistedPaths,
      whitelistedPaths: whitelistedPaths,
    )) {
      return false;
    }
    try {
      final entries = await directory.list(followLinks: false).toList();
      final hasNoMedia =
          normalizedDirectory != driveRootPath &&
          entries.any((entry) => displayName(entry.path) == '.nomedia');
      if (!showNomediaFiles && hasNoMedia) {
        directories[directory.path] = const [];
        return false;
      }

      final visible = <Map<String, Object?>>[];
      var containsCategoryFile = false;
      for (final entry in entries) {
        final name = displayName(entry.path);
        if (entry is File) {
          if (!FileVisibility.shouldShow(
            path: entry.path,
            isDirectory: false,
            showHiddenFiles: name == '.nomedia' && showNomediaFiles
                ? true
                : showHiddenFiles,
            blacklistedPaths: blacklistedPaths,
            whitelistedPaths: whitelistedPaths,
          )) {
            continue;
          }
          final inScope = SharedStorageScanScope.shouldIncludeRelativePath(
            normalize(entry.path).substring(driveRootPath.length + 1),
          );
          final relativePath = normalize(
            entry.path,
          ).substring(driveRootPath.length + 1);
          if (inScope &&
              !(hideAndroidFolders &&
                  SharedStorageScanScope.isInsideAndroidFolder(relativePath)) &&
              extensions.contains(extension(name))) {
            visible.add(entrySnapshot(entry, isDirectory: false));
            containsCategoryFile = true;
          } else if (name == '.nomedia' && showNomediaFiles) {
            visible.add(entrySnapshot(entry, isDirectory: false));
          }
          continue;
        }
        if (entry is! Directory) continue;
        if (!FileVisibility.shouldShow(
          path: entry.path,
          isDirectory: true,
          showHiddenFiles: showHiddenFiles,
          blacklistedPaths: blacklistedPaths,
          whitelistedPaths: whitelistedPaths,
        )) {
          continue;
        }
        final relativePath = normalize(
          entry.path,
        ).substring(driveRootPath.length + 1);
        if (!SharedStorageScanScope.shouldDescendIntoRelativePath(
              relativePath,
            ) ||
            (hideAndroidFolders &&
                SharedStorageScanScope.isInsideAndroidFolder(relativePath))) {
          continue;
        }
        try {
          if (await scanDirectory(entry)) {
            visible.add(entrySnapshot(entry, isDirectory: true));
            containsCategoryFile = true;
          }
        } on FileSystemException catch (error) {
          errors.add('${entry.path}: $error');
        }
      }

      directories[directory.path] = visible;
      return containsCategoryFile;
    } on FileSystemException catch (error) {
      if (normalizedDirectory == normalizedRootPath) rethrow;
      errors.add('${directory.path}: $error');
      directories[directory.path] = const [];
      return false;
    }
  }

  try {
    final hasCategoryFiles = await scanDirectory(Directory(rootPath));
    return {
      'directories': directories,
      'errors': errors,
      'hasCategoryFiles': hasCategoryFiles,
    };
  } on FileSystemException catch (error) {
    return {
      'directories': directories,
      'errors': errors,
      'hasCategoryFiles': false,
      'rootError': error.message,
    };
  }
}

Map<String, Object?> _quickCheckFolderListing(Map<String, Object?> arguments) {
  final path = arguments['path']! as String;
  final previousDirectoryModified =
      arguments['previousDirectoryModified'] as int?;
  final fingerprintEntryLimit = arguments['fingerprintEntryLimit']! as int;
  final oldEntries = (arguments['oldEntries']! as Map).map(
    (key, value) =>
        MapEntry(key as String, Map<String, Object?>.from(value as Map)),
  );
  try {
    final directory = Directory(path);
    final directoryStat = directory.statSync();
    final entries = directory.listSync(followLinks: false);
    final directoryModified = directoryStat.modified.millisecondsSinceEpoch;
    if (entries.length > fingerprintEntryLimit) {
      return {
        'directoryModified': directoryModified,
        'isLargeFolder': true,
        'changed':
            previousDirectoryModified != null &&
            directoryModified != previousDirectoryModified,
      };
    }

    final currentEntries = <String, Map<String, Object?>>{};
    for (final entry in entries) {
      final stat = entry.statSync();
      currentEntries[entry.path] = {
        'path': entry.path,
        'isDirectory': entry is Directory,
        'size': stat.size,
        'modified': stat.modified.millisecondsSinceEpoch,
      };
    }
    if (currentEntries.length != oldEntries.length) {
      return {
        'directoryModified': directoryModified,
        'isLargeFolder': false,
        'changed': true,
      };
    }
    for (final entry in currentEntries.entries) {
      final oldEntry = oldEntries[entry.key];
      final current = entry.value;
      if (oldEntry == null ||
          oldEntry['isDirectory'] != current['isDirectory'] ||
          oldEntry['size'] != current['size'] ||
          oldEntry['modified'] != current['modified']) {
        return {
          'directoryModified': directoryModified,
          'isLargeFolder': false,
          'changed': true,
        };
      }
    }
    return {
      'directoryModified': directoryModified,
      'isLargeFolder': false,
      'changed': false,
    };
  } on FileSystemException {
    return {'directoryModified': null, 'isLargeFolder': false, 'changed': true};
  }
}

Future<Map<String, Object?>> _scanAndDiffFolderListing(
  Map<String, Object?> arguments,
) async {
  final path = arguments['path']! as String;
  final showHiddenFiles = arguments['showHiddenFiles']! as bool;
  final showNomediaFiles = arguments['showNomediaFiles']! as bool;
  final blacklistedPaths = (arguments['blacklistedPaths'] as List? ?? const [])
      .cast<String>();
  final whitelistedPaths = (arguments['whitelistedPaths'] as List? ?? const [])
      .cast<String>();
  final storageRoots = (arguments['storageRoots'] as List? ?? const [])
      .cast<String>();
  final rawOldEntries = arguments['oldEntries'] as Map? ?? const {};
  final oldEntries = <String, Map<String, Object?>>{
    for (final entry in rawOldEntries.entries)
      entry.key as String: Map<String, Object?>.from(entry.value as Map),
  };

  String normalize(String value) =>
      value.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
  String nameOf(String value) =>
      value.split(RegExp(r'[/\\]')).where((part) => part.isNotEmpty).last;

  bool isInsideNoMediaDirectory() {
    final normalizedPath = normalize(path);
    final root = storageRoots
        .map(normalize)
        .where(
          (candidate) =>
              normalizedPath == candidate ||
              normalizedPath.startsWith('$candidate/'),
        )
        .fold<String?>(
          null,
          (current, candidate) =>
              current == null || candidate.length > current.length
              ? candidate
              : current,
        );
    if (root == null || normalizedPath == root) return false;
    var current = Directory(path);
    while (normalize(current.path) != root) {
      if (File(
        '${current.path}${Platform.pathSeparator}.nomedia',
      ).existsSync()) {
        return true;
      }
      final parent = current.parent;
      if (normalize(parent.path) == normalize(current.path)) break;
      current = parent;
    }
    return false;
  }

  try {
    final directory = Directory(path);
    if (!directory.existsSync()) {
      return {
        'directoryExists': false,
        'directoryModified': 0,
        'added': const <Map<String, Object?>>[],
        'removed': const <String>[],
        'updated': const <Map<String, Object?>>[],
        'renamed': const <Map<String, Object?>>[],
      };
    }

    final directoryStat = directory.statSync();
    final newEntries = <String, Map<String, Object?>>{};
    final insideNoMedia = !showNomediaFiles && isInsideNoMediaDirectory();
    final entries = await directory.list(followLinks: false).toList();
    for (final entry in entries) {
      final isDirectory = entry is Directory;
      final name = nameOf(entry.path);
      final visible =
          !insideNoMedia &&
          (name == '.nomedia'
              ? showNomediaFiles
              : FileVisibility.shouldShow(
                  path: entry.path,
                  isDirectory: isDirectory,
                  showHiddenFiles: showHiddenFiles,
                  blacklistedPaths: blacklistedPaths,
                  whitelistedPaths: whitelistedPaths,
                ));
      try {
        final stat = entry.statSync();
        newEntries[entry.path] = {
          'path': entry.path,
          'isDirectory': isDirectory,
          'size': stat.size,
          'modified': stat.modified.millisecondsSinceEpoch,
          'visible': visible,
        };
      } on FileSystemException {
        newEntries[entry.path] = {
          'path': entry.path,
          'isDirectory': isDirectory,
          'visible': visible,
        };
      }
    }

    final removed = oldEntries.keys
        .where((itemPath) => !newEntries.containsKey(itemPath))
        .toList(growable: false);
    final added = newEntries.keys
        .where((itemPath) => !oldEntries.containsKey(itemPath))
        .toList(growable: false);
    final renamed = <Map<String, Object?>>[];
    final consumedAdded = <String>{};
    final consumedRemoved = <String>{};
    for (final newPath in added) {
      final newItem = newEntries[newPath]!;
      final matches = removed
          .where((oldPath) {
            final oldItem = oldEntries[oldPath]!;
            return oldItem['isDirectory'] == newItem['isDirectory'] &&
                oldItem['size'] == newItem['size'] &&
                oldItem['modified'] == newItem['modified'];
          })
          .toList(growable: false);
      final matchingAdds = added.where((candidate) {
        final candidateItem = newEntries[candidate]!;
        return candidateItem['isDirectory'] == newItem['isDirectory'] &&
            candidateItem['size'] == newItem['size'] &&
            candidateItem['modified'] == newItem['modified'];
      }).length;
      if (matches.length == 1 && matchingAdds == 1) {
        consumedAdded.add(newPath);
        consumedRemoved.add(matches.single);
        renamed.add({'oldPath': matches.single, 'item': newItem});
      }
    }
    final updated = <Map<String, Object?>>[];
    for (final itemPath in oldEntries.keys.toSet().intersection(
      newEntries.keys.toSet(),
    )) {
      final oldItem = oldEntries[itemPath]!;
      final newItem = newEntries[itemPath]!;
      if (oldItem['isDirectory'] != newItem['isDirectory'] ||
          oldItem['size'] != newItem['size'] ||
          oldItem['modified'] != newItem['modified'] ||
          oldItem['visible'] != newItem['visible']) {
        updated.add(newItem);
      }
    }
    return {
      'directoryExists': true,
      'directoryModified': directoryStat.modified.millisecondsSinceEpoch,
      'added': added
          .where((itemPath) => !consumedAdded.contains(itemPath))
          .map((itemPath) => newEntries[itemPath]!)
          .toList(growable: false),
      'removed': removed
          .where((itemPath) => !consumedRemoved.contains(itemPath))
          .toList(growable: false),
      'updated': updated,
      'renamed': renamed,
    };
  } on FileSystemException catch (error) {
    return {'error': error.message};
  }
}

Future<Map<String, Object?>> _scanAndDiffCategoryDirectoryTree(
  Map<String, Object?> arguments,
) async {
  final scanResult = await scanCategoryDirectoryTree(
    Map<String, Object?>.from(arguments['scanArguments']! as Map),
  );
  if (scanResult['rootError'] != null) return scanResult;
  final oldDirectories = _categoryRefreshDirectories(
    arguments['oldDirectories']! as Map,
  );
  final newDirectories = _categoryRefreshDirectories(
    scanResult['directories']! as Map,
  );
  final changedDirectories = <Map<String, Object?>>[];
  for (final path in {...oldDirectories.keys, ...newDirectories.keys}) {
    final oldItems = _categoryRefreshItemsByPath(oldDirectories[path] ?? []);
    final newItems = _categoryRefreshItemsByPath(newDirectories[path] ?? []);
    final removed = oldItems.keys.where((item) => !newItems.containsKey(item));
    final added = newItems.keys.where((item) => !oldItems.containsKey(item));
    final renamed = <Map<String, Object?>>[];
    final consumedAdded = <String>{};
    final consumedRemoved = <String>{};
    for (final newPath in added) {
      final newItem = newItems[newPath]!;
      final matches = removed
          .where((oldPath) {
            final oldItem = oldItems[oldPath]!;
            return oldItem['isDirectory'] == newItem['isDirectory'] &&
                oldItem['size'] == newItem['size'] &&
                oldItem['modified'] == newItem['modified'];
          })
          .toList(growable: false);
      final matchingAdds = added.where((candidate) {
        final candidateItem = newItems[candidate]!;
        return candidateItem['isDirectory'] == newItem['isDirectory'] &&
            candidateItem['size'] == newItem['size'] &&
            candidateItem['modified'] == newItem['modified'];
      }).length;
      if (matches.length == 1 && matchingAdds == 1) {
        consumedAdded.add(newPath);
        consumedRemoved.add(matches.single);
        renamed.add({'oldPath': matches.single, 'item': newItem});
      }
    }
    final updated = <Map<String, Object?>>[];
    for (final itemPath in oldItems.keys.toSet().intersection(
      newItems.keys.toSet(),
    )) {
      final oldItem = oldItems[itemPath]!;
      final newItem = newItems[itemPath]!;
      if (oldItem['isDirectory'] != newItem['isDirectory'] ||
          oldItem['size'] != newItem['size'] ||
          oldItem['modified'] != newItem['modified']) {
        updated.add(newItem);
      }
    }
    final addedItems = added
        .where((item) => !consumedAdded.contains(item))
        .map((item) => newItems[item]!)
        .toList(growable: false);
    final removedItems = removed
        .where((item) => !consumedRemoved.contains(item))
        .toList(growable: false);
    final directoryExists = newDirectories.containsKey(path);
    if (addedItems.isEmpty &&
        removedItems.isEmpty &&
        updated.isEmpty &&
        renamed.isEmpty &&
        oldDirectories.containsKey(path) == directoryExists) {
      continue;
    }
    changedDirectories.add({
      'path': path,
      'directoryExists': directoryExists,
      'added': addedItems,
      'removed': removedItems,
      'updated': updated,
      'renamed': renamed,
    });
  }
  return {
    'directories': changedDirectories,
    'errors': scanResult['errors'],
    'hasCategoryFiles': scanResult['hasCategoryFiles'],
  };
}

Map<String, List<Map<String, Object?>>> _categoryRefreshDirectories(
  Map rawDirectories,
) => {
  for (final entry in rawDirectories.entries)
    entry.key as String: (entry.value as List)
        .map((item) => Map<String, Object?>.from(item as Map))
        .toList(growable: false),
};

Map<String, Map<String, Object?>> _categoryRefreshItemsByPath(
  List<Map<String, Object?>> items,
) => {for (final item in items) item['path']! as String: item};

List<String> _sortCategoryRefreshEntries(Map<String, Object?> arguments) {
  final items = (arguments['items'] as List)
      .map((item) => Map<String, Object?>.from(item as Map))
      .toList();
  final field = arguments['field'] as String;
  final ascending = arguments['ascending'] as bool;
  final foldersFirst = arguments['foldersFirst'] as bool;
  String nameOf(Map<String, Object?> item) {
    final path = item['path']! as String;
    return path.split(RegExp(r'[/\\]')).where((part) => part.isNotEmpty).last;
  }

  items.sort((left, right) {
    final leftDirectory = left['isDirectory'] as bool;
    final rightDirectory = right['isDirectory'] as bool;
    if (foldersFirst && leftDirectory != rightDirectory) {
      return leftDirectory ? -1 : 1;
    }
    final leftName = nameOf(left);
    final rightName = nameOf(right);
    int comparison;
    switch (field) {
      case 'Date modified':
        comparison = ((left['modified'] as int?) ?? 0).compareTo(
          (right['modified'] as int?) ?? 0,
        );
        break;
      case 'Size':
        comparison = ((left['size'] as int?) ?? 0).compareTo(
          (right['size'] as int?) ?? 0,
        );
        break;
      case 'Type':
        comparison = leftName
            .split('.')
            .last
            .toLowerCase()
            .compareTo(rightName.split('.').last.toLowerCase());
        break;
      default:
        comparison = compareStorageNames(leftName, rightName);
    }
    return ascending ? comparison : -comparison;
  });
  return items.map((item) => item['path']! as String).toList(growable: false);
}
