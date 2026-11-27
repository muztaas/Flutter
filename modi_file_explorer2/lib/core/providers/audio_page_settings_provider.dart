import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/entities/audio_play_mode.dart';

class AudioPageSettings {
  const AudioPageSettings({
    this.viewMode = 'folders',
    this.layout = 'list',
    this.sortField = 'title',
    this.sortAscending = true,
    this.showFileExtension = true,
    this.showSize = true,
    this.showLength = true,
    this.showDate = false,
    this.showPath = false,
    this.showHiddenFiles = false,
    this.recognizeNomedia = true,
    this.scrollLongNames = true,
    this.nameCharacterLimit = 1000,
    this.defaultPlayMode = AudioPlayMode.folder,
    this.autoPlayOnOpen = true,
    this.allowBackgroundPlayback = true,
    this.exitPlayerAfterPlayback = false,
    this.repeatOverridesAutoExit = true,
  });

  final String viewMode;
  final String layout;
  final String sortField;
  final bool sortAscending;
  final bool showFileExtension;
  final bool showSize;
  final bool showLength;
  final bool showDate;
  final bool showPath;
  final bool showHiddenFiles;
  final bool recognizeNomedia;
  final bool scrollLongNames;
  final int nameCharacterLimit;
  final AudioPlayMode defaultPlayMode;
  final bool autoPlayOnOpen;
  final bool allowBackgroundPlayback;
  final bool exitPlayerAfterPlayback;
  final bool repeatOverridesAutoExit;

  AudioPageSettings copyWith({
    String? viewMode,
    String? layout,
    String? sortField,
    bool? sortAscending,
    bool? showFileExtension,
    bool? showSize,
    bool? showLength,
    bool? showDate,
    bool? showPath,
    bool? showHiddenFiles,
    bool? recognizeNomedia,
    bool? scrollLongNames,
    int? nameCharacterLimit,
    AudioPlayMode? defaultPlayMode,
    bool? autoPlayOnOpen,
    bool? allowBackgroundPlayback,
    bool? exitPlayerAfterPlayback,
    bool? repeatOverridesAutoExit,
  }) => AudioPageSettings(
    viewMode: viewMode ?? this.viewMode,
    layout: layout ?? this.layout,
    sortField: sortField ?? this.sortField,
    sortAscending: sortAscending ?? this.sortAscending,
    showFileExtension: showFileExtension ?? this.showFileExtension,
    showSize: showSize ?? this.showSize,
    showLength: showLength ?? this.showLength,
    showDate: showDate ?? this.showDate,
    showPath: showPath ?? this.showPath,
    showHiddenFiles: showHiddenFiles ?? this.showHiddenFiles,
    recognizeNomedia: recognizeNomedia ?? this.recognizeNomedia,
    scrollLongNames: scrollLongNames ?? this.scrollLongNames,
    nameCharacterLimit: nameCharacterLimit ?? this.nameCharacterLimit,
    defaultPlayMode: defaultPlayMode ?? this.defaultPlayMode,
    autoPlayOnOpen: autoPlayOnOpen ?? this.autoPlayOnOpen,
    allowBackgroundPlayback:
        allowBackgroundPlayback ?? this.allowBackgroundPlayback,
    exitPlayerAfterPlayback:
        exitPlayerAfterPlayback ?? this.exitPlayerAfterPlayback,
    repeatOverridesAutoExit:
        repeatOverridesAutoExit ?? this.repeatOverridesAutoExit,
  );
}

class AudioPageSettingsController extends StateNotifier<AudioPageSettings> {
  AudioPageSettingsController() : super(const AudioPageSettings()) {
    ready = _load();
  }

  late final Future<void> ready;

  Future<void> _load() async {
    final preferences = await SharedPreferences.getInstance();
    const limits = {1000, 250, 200, 150, 125, 100, 75, 50};
    final playMode = preferences.getString('audio.playMode');
    state = AudioPageSettings(
      viewMode: _valid(preferences.getString('audio.page.viewMode'), const {
        'folders',
        'allFolders',
        'files',
      }, 'folders'),
      layout: _valid(preferences.getString('audio.page.layout'), const {
        'list',
        'grid',
      }, 'list'),
      sortField: _valid(preferences.getString('audio.page.sortField'), const {
        'title',
        'date',
        'size',
      }, 'title'),
      sortAscending: preferences.getBool('audio.page.sortAscending') ?? true,
      showFileExtension:
          preferences.getBool('audio.page.showFileExtension') ?? true,
      showSize: preferences.getBool('audio.page.showSize') ?? true,
      showLength: preferences.getBool('audio.page.showLength') ?? true,
      showDate: preferences.getBool('audio.page.showDate') ?? false,
      showPath: preferences.getBool('audio.page.showPath') ?? false,
      showHiddenFiles:
          preferences.getBool('audio.page.showHiddenFiles') ?? false,
      recognizeNomedia:
          preferences.getBool('audio.page.recognizeNomedia') ?? true,
      scrollLongNames:
          preferences.getBool('audio.page.scrollLongNames') ?? true,
      nameCharacterLimit:
          limits.contains(preferences.getInt('audio.page.nameCharacterLimit'))
          ? preferences.getInt('audio.page.nameCharacterLimit')!
          : 1000,
      defaultPlayMode:
          AudioPlayMode.values
              .where(
                (mode) =>
                    mode != AudioPlayMode.playlist && mode.name == playMode,
              )
              .firstOrNull ??
          AudioPlayMode.folder,
      autoPlayOnOpen: preferences.getBool('audio.page.autoPlayOnOpen') ?? true,
      allowBackgroundPlayback:
          preferences.getBool('audio.page.allowBackgroundPlayback') ?? true,
      exitPlayerAfterPlayback:
          preferences.getBool('audio.page.exitPlayerAfterPlayback') ?? false,
      repeatOverridesAutoExit:
          preferences.getBool('audio.page.repeatOverridesAutoExit') ?? true,
    );
  }

  Future<void> update(AudioPageSettings next) async {
    final previous = state;
    state = next;
    final preferences = await SharedPreferences.getInstance();
    final results = await Future.wait([
      preferences.setString('audio.page.viewMode', next.viewMode),
      preferences.setString('audio.page.layout', next.layout),
      preferences.setString('audio.page.sortField', next.sortField),
      preferences.setBool('audio.page.sortAscending', next.sortAscending),
      preferences.setBool(
        'audio.page.showFileExtension',
        next.showFileExtension,
      ),
      preferences.setBool('audio.page.showSize', next.showSize),
      preferences.setBool('audio.page.showLength', next.showLength),
      preferences.setBool('audio.page.showDate', next.showDate),
      preferences.setBool('audio.page.showPath', next.showPath),
      preferences.setBool('audio.page.showHiddenFiles', next.showHiddenFiles),
      preferences.setBool('audio.page.recognizeNomedia', next.recognizeNomedia),
      preferences.setBool('audio.page.scrollLongNames', next.scrollLongNames),
      preferences.setInt(
        'audio.page.nameCharacterLimit',
        next.nameCharacterLimit,
      ),
      preferences.setString('audio.playMode', next.defaultPlayMode.name),
      preferences.setBool('audio.page.autoPlayOnOpen', next.autoPlayOnOpen),
      preferences.setBool(
        'audio.page.allowBackgroundPlayback',
        next.allowBackgroundPlayback,
      ),
      preferences.setBool(
        'audio.page.exitPlayerAfterPlayback',
        next.exitPlayerAfterPlayback,
      ),
      preferences.setBool(
        'audio.page.repeatOverridesAutoExit',
        next.repeatOverridesAutoExit,
      ),
    ]);
    if (results.any((saved) => !saved)) {
      state = previous;
      throw StateError('At least one Audio setting could not be saved.');
    }
  }

  static String _valid(String? value, Set<String> valid, String fallback) =>
      valid.contains(value) ? value! : fallback;
}

final audioPageSettingsProvider =
    StateNotifierProvider<AudioPageSettingsController, AudioPageSettings>(
      (ref) => AudioPageSettingsController(),
    );
