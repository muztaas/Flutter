import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/audio_page_settings_provider.dart';
import '../../domain/entities/audio_play_mode.dart';

class AudioSettingsPage extends ConsumerWidget {
  const AudioSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(audioPageSettingsProvider);
    final controller = ref.read(audioPageSettingsProvider.notifier);

    Future<void> update(AudioPageSettings next) async {
      try {
        await controller.update(next);
      } catch (error) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save Audio settings: $error')),
        );
      }
    }

    Widget choices(
      List<(String, String)> options,
      String selected,
      ValueChanged<String> onSelected,
    ) => Wrap(
      spacing: 6,
      children: [
        for (final option in options)
          ChoiceChip(
            label: Text(option.$2),
            selected: selected == option.$1,
            onSelected: (_) => onSelected(option.$1),
          ),
      ],
    );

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
                subtitle: choices(
                  const [
                    ('folders', 'Folders'),
                    ('allFolders', 'All folders'),
                    ('files', 'Files'),
                  ],
                  settings.viewMode,
                  (value) => update(settings.copyWith(viewMode: value)),
                ),
              ),
              ListTile(
                title: const Text('Layout'),
                subtitle: choices(
                  const [('list', 'List'), ('grid', 'Grid')],
                  settings.layout,
                  (value) => update(settings.copyWith(layout: value)),
                ),
              ),
              ListTile(
                title: const Text('Sort by'),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    choices(
                      const [
                        ('title', 'Title'),
                        ('date', 'Date'),
                        ('size', 'Size'),
                      ],
                      settings.sortField,
                      (value) => update(settings.copyWith(sortField: value)),
                    ),
                    const SizedBox(height: 8),
                    choices(
                      const [('up', 'Ascending'), ('down', 'Descending')],
                      settings.sortAscending ? 'up' : 'down',
                      (value) => update(
                        settings.copyWith(sortAscending: value == 'up'),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          ExpansionTile(
            title: const Text('Display'),
            children: [
              SwitchListTile.adaptive(
                title: const Text('Show file extensions'),
                value: settings.showFileExtension,
                onChanged: (value) =>
                    update(settings.copyWith(showFileExtension: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Show file size'),
                value: settings.showSize,
                onChanged: (value) =>
                    update(settings.copyWith(showSize: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Show track length'),
                value: settings.showLength,
                onChanged: (value) =>
                    update(settings.copyWith(showLength: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Show modified date'),
                value: settings.showDate,
                onChanged: (value) =>
                    update(settings.copyWith(showDate: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Show file path'),
                value: settings.showPath,
                onChanged: (value) =>
                    update(settings.copyWith(showPath: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Scroll long names'),
                value: settings.scrollLongNames,
                onChanged: (value) =>
                    update(settings.copyWith(scrollLongNames: value)),
              ),
              ListTile(
                title: const Text('Name character limit'),
                enabled: !settings.scrollLongNames,
                subtitle: DropdownButton<int>(
                  isExpanded: true,
                  value: settings.nameCharacterLimit,
                  items: const [
                    DropdownMenuItem(value: 1000, child: Text('Full')),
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
                            update(
                              settings.copyWith(nameCharacterLimit: value),
                            );
                          }
                        },
                ),
              ),
            ],
          ),
          ExpansionTile(
            title: const Text('General'),
            children: [
              SwitchListTile.adaptive(
                title: const Text('Show hidden files and folders'),
                value: settings.showHiddenFiles,
                onChanged: (value) =>
                    update(settings.copyWith(showHiddenFiles: value)),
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
            title: const Text('Player'),
            initiallyExpanded: true,
            children: [
              ListTile(
                title: const Text('Default playback queue'),
                subtitle: choices(
                  [
                    (AudioPlayMode.folder.name, AudioPlayMode.folder.label),
                    (
                      AudioPlayMode.singleTrack.name,
                      AudioPlayMode.singleTrack.label,
                    ),
                  ],
                  settings.defaultPlayMode.name,
                  (value) => update(
                    settings.copyWith(
                      defaultPlayMode: AudioPlayMode.values.byName(value),
                    ),
                  ),
                ),
              ),
              SwitchListTile.adaptive(
                title: const Text('Play audio when opened'),
                value: settings.autoPlayOnOpen,
                onChanged: (value) =>
                    update(settings.copyWith(autoPlayOnOpen: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Allow background audio'),
                value: settings.allowBackgroundPlayback,
                onChanged: (value) =>
                    update(settings.copyWith(allowBackgroundPlayback: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Exit player after playback'),
                subtitle: const Text(
                  'Close the player when the current audio, playlist, or '
                  'folder queue finishes.',
                ),
                value: settings.exitPlayerAfterPlayback,
                onChanged: (value) =>
                    update(settings.copyWith(exitPlayerAfterPlayback: value)),
              ),
              SwitchListTile.adaptive(
                title: const Text('Repeat overrides auto-exit'),
                subtitle: const Text(
                  'When enabled, repeat mode keeps playback open even when '
                  'Exit player after playback is enabled.',
                ),
                value: settings.repeatOverridesAutoExit,
                onChanged: (value) =>
                    update(settings.copyWith(repeatOverridesAutoExit: value)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
