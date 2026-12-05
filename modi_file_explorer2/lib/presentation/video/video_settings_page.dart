import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/video_providers.dart';
import 'widgets/video_sort_picker.dart';

class VideoSettingsPage extends ConsumerWidget {
  const VideoSettingsPage({super.key, this.openPlayerSection = false});

  final bool openPlayerSection;
  static final _playerSectionKey = GlobalKey();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (openPlayerSection) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final sectionContext = _playerSectionKey.currentContext;
        if (sectionContext != null) {
          Scrollable.ensureVisible(
            sectionContext,
            duration: const Duration(milliseconds: 250),
            alignment: 0.1,
          );
        }
      });
    }
    final settings = ref.watch(videoPageSettingsProvider);
    final controller = ref.read(videoPageSettingsProvider.notifier);

    Future<void> update(VideoPageSettings next) async {
      try {
        await controller.update(next);
      } catch (error) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save Video settings: $error')),
        );
      }
    }

    return Scrollbar(
      thumbVisibility: true,
      interactive: true,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          ExpansionTile(
            initiallyExpanded: true,
            title: const Text('List'),
            children: [
              ListTile(
                title: const Text('View mode'),
                subtitle: Wrap(
                  spacing: 4,
                  children: [
                    _Choice(
                      label: 'Folders',
                      selected: settings.viewMode == 'folders',
                      onTap: () =>
                          update(settings.copyWith(viewMode: 'folders')),
                    ),
                    _Choice(
                      label: 'All folders',
                      selected: settings.viewMode == 'allFolders',
                      onTap: () =>
                          update(settings.copyWith(viewMode: 'allFolders')),
                    ),
                    _Choice(
                      label: 'Files',
                      selected: settings.viewMode == 'files',
                      onTap: () => update(settings.copyWith(viewMode: 'files')),
                    ),
                  ],
                ),
              ),
              ListTile(
                title: const Text('Layout'),
                subtitle: Wrap(
                  spacing: 4,
                  children: [
                    _Choice(
                      label: 'List',
                      selected: settings.layout == 'list',
                      onTap: () => update(settings.copyWith(layout: 'list')),
                    ),
                    _Choice(
                      label: 'Grid',
                      selected: settings.layout == 'grid',
                      onTap: () => update(settings.copyWith(layout: 'grid')),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: VideoSortPicker(
                  field: settings.sortField,
                  ascending: settings.sortAscending,
                  onChanged: (field, ascending) => update(
                    settings.copyWith(
                      sortField: field,
                      sortAscending: ascending,
                    ),
                  ),
                ),
              ),
            ],
          ),
          ExpansionTile(
            title: const Text('Display'),
            children: [
              for (final field in _videoFields)
                SwitchListTile.adaptive(
                  title: Text(field.label),
                  value: field.value(settings),
                  onChanged: (value) => update(field.set(settings, value)),
                ),
              SwitchListTile.adaptive(
                title: const Text('Display length over thumbnail'),
                value: settings.displayLengthOverThumbnail,
                onChanged: (value) => update(
                  settings.copyWith(displayLengthOverThumbnail: value),
                ),
              ),
              SwitchListTile.adaptive(
                title: const Text('Show path bar'),
                value: settings.showPathBar,
                onChanged: (value) =>
                    update(settings.copyWith(showPathBar: value)),
              ),
              ListTile(
                title: const Text('Video player scrubber color'),
                subtitle: Wrap(
                  spacing: 4,
                  children: [
                    _Choice(
                      label: 'Blue',
                      selected:
                          settings.scrubberColor == VideoScrubberColor.blue,
                      onTap: () => update(
                        settings.copyWith(
                          scrubberColor: VideoScrubberColor.blue,
                        ),
                      ),
                    ),
                    _Choice(
                      label: 'Red',
                      selected:
                          settings.scrubberColor == VideoScrubberColor.red,
                      onTap: () => update(
                        settings.copyWith(
                          scrubberColor: VideoScrubberColor.red,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              SwitchListTile.adaptive(
                title: const Text('Scroll long names'),
                value: settings.scrollLongNames,
                onChanged: (value) =>
                    update(settings.copyWith(scrollLongNames: value)),
              ),
              _SettingsDropdownRow<int>(
                title: 'Name character limit',
                value: settings.nameCharacterLimit,
                enabled: !settings.scrollLongNames,
                items: const [
                  DropdownMenuItem(value: 1000, child: Text('Full / 1000')),
                  DropdownMenuItem(value: 250, child: Text('250')),
                  DropdownMenuItem(value: 200, child: Text('200')),
                  DropdownMenuItem(value: 150, child: Text('150')),
                  DropdownMenuItem(value: 125, child: Text('125')),
                  DropdownMenuItem(value: 100, child: Text('100')),
                  DropdownMenuItem(value: 75, child: Text('75')),
                  DropdownMenuItem(value: 50, child: Text('50')),
                ],
                onChanged: settings.scrollLongNames
                    ? null
                    : (value) {
                        if (value != null) {
                          update(settings.copyWith(nameCharacterLimit: value));
                        }
                      },
              ),
            ],
          ),
          ExpansionTile(
            title: const Text('General'),
            children: [
              SwitchListTile.adaptive(
                title: const Text('Show hidden files and folders'),
                value: settings.showHiddenFilesAndFolders,
                onChanged: (value) =>
                    update(settings.copyWith(showHiddenFilesAndFolders: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Recognize .nomedia'),
                value: settings.recognizeNomedia,
                onChanged: (value) =>
                    update(settings.copyWith(recognizeNomedia: value)),
              ),
            ],
          ),
          ExpansionTile(
            key: _playerSectionKey,
            title: const Text('Player'),
            initiallyExpanded: openPlayerSection,
            children: [
              _SettingsDropdownRow<VideoPlayerOrientation>(
                title: 'Playback orientation',
                value: settings.playerOrientation,
                items: const [
                  DropdownMenuItem(
                    value: VideoPlayerOrientation.defaultOrientation,
                    child: Text('Default'),
                  ),
                  DropdownMenuItem(
                    value: VideoPlayerOrientation.landscape,
                    child: Text('Landscape'),
                  ),
                  DropdownMenuItem(
                    value: VideoPlayerOrientation.portrait,
                    child: Text('Portrait'),
                  ),
                ],
                onChanged: (value) {
                  if (value != null) {
                    update(settings.copyWith(playerOrientation: value));
                  }
                },
              ),
              SwitchListTile.adaptive(
                title: const Text('Allow background audio'),
                value: settings.allowBackgroundAudio,
                onChanged: (value) =>
                    update(settings.copyWith(allowBackgroundAudio: value)),
              ),
              ExpansionTile(
                title: const Text('Playlist'),
                initiallyExpanded: openPlayerSection,
                children: [
                  SwitchListTile.adaptive(
                    title: const Text('Play next video automatically'),
                    value: settings.playNextVideoAutomatically,
                    onChanged: (value) => update(
                      settings.copyWith(playNextVideoAutomatically: value),
                    ),
                  ),
                  _SettingsDropdownRow<VideoPlaylistEndBehavior>(
                    title: 'When a playlist video ends',
                    value: settings.playlistEndBehavior,
                    items: const [
                      DropdownMenuItem(
                        value: VideoPlaylistEndBehavior.usePlayerSettings,
                        child: Text('Use player settings'),
                      ),
                      DropdownMenuItem(
                        value: VideoPlaylistEndBehavior.playNextAutomatically,
                        child: Text('Continue to next video automatically'),
                      ),
                      DropdownMenuItem(
                        value: VideoPlaylistEndBehavior.pauseAtCurrentEnd,
                        child: Text('Pause at current video end'),
                      ),
                      DropdownMenuItem(
                        value: VideoPlaylistEndBehavior.pauseAtNextStart,
                        child: Text('Pause at next video start'),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        update(settings.copyWith(playlistEndBehavior: value));
                      }
                    },
                  ),
                  _SettingsDropdownRow<VideoListPlaybackBehavior>(
                    title: 'When playing through the list',
                    value: settings.listPlaybackBehavior,
                    items: const [
                      DropdownMenuItem(
                        value: VideoListPlaybackBehavior.keepList,
                        child: Text('Keep the list as it is'),
                      ),
                      DropdownMenuItem(
                        value: VideoListPlaybackBehavior.removePlayed,
                        child: Text('Remove played videos as it goes down'),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        update(settings.copyWith(listPlaybackBehavior: value));
                      }
                    },
                  ),
                  SwitchListTile.adaptive(
                    title: const Text(
                      'Ask to save the playlist when it ends or is closed',
                    ),
                    value: settings.askToSavePlaylistWhenEndsOrClosed,
                    onChanged: (value) => update(
                      settings.copyWith(
                        askToSavePlaylistWhenEndsOrClosed: value,
                      ),
                    ),
                  ),
                ],
              ),
              SwitchListTile.adaptive(
                title: const Text('Start video on video opening'),
                value: settings.startVideoOnOpening,
                onChanged: (value) =>
                    update(settings.copyWith(startVideoOnOpening: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Return to Video List after playing'),
                value: settings.returnToVideoListAfterPlaying,
                onChanged: (value) => update(
                  settings.copyWith(returnToVideoListAfterPlaying: value),
                ),
              ),
              _SettingsDropdownRow<int>(
                title: 'Horizontal swipe seek',
                subtitle: 'Seek duration per 10% screen width',
                value: settings.horizontalSwipeSeekSeconds,
                items: videoHorizontalSwipeSeekOptions
                    .map(
                      (seconds) => DropdownMenuItem(
                        value: seconds,
                        child: Text('$seconds sec'),
                      ),
                    )
                    .toList(),
                onChanged: (seconds) {
                  if (seconds != null) {
                    update(
                      settings.copyWith(horizontalSwipeSeekSeconds: seconds),
                    );
                  }
                },
              ),
              _SettingsDropdownRow<double>(
                title: 'Long press playback speed',
                subtitle: 'Hold the video for 2 seconds to boost',
                value: settings.longPressPlaybackSpeed,
                items: videoPlaybackSpeedOptions
                    .map(
                      (speed) => DropdownMenuItem(
                        value: speed,
                        child: Text('${speed}x'),
                      ),
                    )
                    .toList(),
                onChanged: (speed) {
                  if (speed != null) {
                    update(settings.copyWith(longPressPlaybackSpeed: speed));
                  }
                },
              ),
              ListTile(
                title: const Text('Resume'),
                subtitle: Wrap(
                  spacing: 4,
                  children: [
                    _Choice(
                      label: 'Yes',
                      selected: settings.resumeMode == VideoResumeMode.yes,
                      onTap: () => update(
                        settings.copyWith(resumeMode: VideoResumeMode.yes),
                      ),
                    ),
                    _Choice(
                      label: 'No',
                      selected: settings.resumeMode == VideoResumeMode.no,
                      onTap: () => update(
                        settings.copyWith(resumeMode: VideoResumeMode.no),
                      ),
                    ),
                    _Choice(
                      label: 'Ask at Video Startup',
                      selected:
                          settings.resumeMode ==
                          VideoResumeMode.askAtVideoStartup,
                      onTap: () => update(
                        settings.copyWith(
                          resumeMode: VideoResumeMode.askAtVideoStartup,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const ExpansionTile(
            title: Text('Audio'),
            children: [
              ListTile(title: Text('No audio settings are available yet.')),
            ],
          ),
          const ExpansionTile(
            title: Text('Subtitle'),
            children: [
              ListTile(title: Text('No subtitle settings are available yet.')),
            ],
          ),
        ],
      ),
    );
  }
}

class _VideoField {
  const _VideoField(this.label, this.key);

  final String label;
  final String key;

  bool value(VideoPageSettings settings) => switch (key) {
    'thumbnail' => settings.showThumbnail,
    'length' => settings.showLength,
    'fileExtension' => settings.showFileExtension,
    'resolution' => settings.showResolution,
    'size' => settings.showSize,
    'contents' => settings.showContents,
    'playedTime' => settings.showPlayedTime,
    'frameRate' => settings.showFrameRate,
    'path' => settings.showPath,
    'date' => settings.showDate,
    _ => false,
  };

  VideoPageSettings set(VideoPageSettings settings, bool value) =>
      switch (key) {
        'thumbnail' => settings.copyWith(showThumbnail: value),
        'length' => settings.copyWith(showLength: value),
        'fileExtension' => settings.copyWith(showFileExtension: value),
        'resolution' => settings.copyWith(showResolution: value),
        'size' => settings.copyWith(showSize: value),
        'contents' => settings.copyWith(showContents: value),
        'playedTime' => settings.copyWith(showPlayedTime: value),
        'frameRate' => settings.copyWith(showFrameRate: value),
        'path' => settings.copyWith(showPath: value),
        'date' => settings.copyWith(showDate: value),
        _ => settings,
      };
}

class _SettingsDropdownRow<T> extends StatelessWidget {
  const _SettingsDropdownRow({
    required this.title,
    required this.value,
    required this.items,
    required this.onChanged,
    this.subtitle,
    this.enabled = true,
  });

  final String title;
  final String? subtitle;
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title),
          if (subtitle != null)
            Text(subtitle!, style: Theme.of(context).textTheme.bodySmall),
          DropdownButton<T>(
            value: value,
            isExpanded: true,
            menuMaxHeight: 320,
            items: items,
            selectedItemBuilder: (context) => items
                .map(
                  (item) => Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: DefaultTextStyle.merge(
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      child: item.child,
                    ),
                  ),
                )
                .toList(),
            onChanged: enabled ? onChanged : null,
          ),
        ],
      ),
    );
  }
}

const _videoFields = <_VideoField>[
  _VideoField('Thumbnail', 'thumbnail'),
  _VideoField('Length', 'length'),
  _VideoField('File extension', 'fileExtension'),
  _VideoField('Resolution', 'resolution'),
  _VideoField('Size', 'size'),
  _VideoField('Contents', 'contents'),
  _VideoField('Played time', 'playedTime'),
  _VideoField('Frame rate', 'frameRate'),
  _VideoField('Path', 'path'),
  _VideoField('Date', 'date'),
];

class _Choice extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ChoiceChip(
    label: Text(label),
    selected: selected,
    onSelected: (_) => onTap(),
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );
}
