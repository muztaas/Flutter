import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/comparer_providers.dart';
import '../../core/providers/audio_player_provider.dart';
import '../../core/providers/video_providers.dart';
import '../../domain/entities/comparer_diff.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/entities/file_system_entry.dart';
import '../../domain/entities/storage_device.dart';
import '../../domain/entities/video_file.dart';
import '../common/marquee_text.dart';
import 'comparer_diff_workspace.dart';
import 'comparer_folder_diff_view.dart';

class ComparerTab extends ConsumerStatefulWidget {
  const ComparerTab({
    super.key,
    this.initialLeft,
    this.initialRight,
    this.autoCompare = false,
  });

  final ComparerSource? initialLeft;
  final ComparerSource? initialRight;
  final bool autoCompare;

  @override
  ConsumerState<ComparerTab> createState() => _ComparerTabState();
}

class _ComparerTabState extends ConsumerState<ComparerTab> {
  late ComparerSource? _left = widget.initialLeft;
  late ComparerSource? _right = widget.initialRight;
  ComparerItemOverview? _leftOverview;
  ComparerItemOverview? _rightOverview;
  ComparerTask<ComparerItemOverview>? _leftInspectTask;
  ComparerTask<ComparerItemOverview>? _rightInspectTask;
  ComparerTask<bool>? _sameContentTask;
  final Map<String, ComparerTask<String>> _hashTasks = {};
  final Map<String, ComparerProgress> _progress = {};
  bool _isComparing = false;
  bool _isCheckingContent = false;
  bool _hasCompared = false;
  bool? _forceSideBySide;
  bool? _sameContent;
  String? _leftHash;
  String? _rightHash;
  String? _leftMediaInfo;
  String? _rightMediaInfo;
  int _runId = 0;

  @override
  void initState() {
    super.initState();
    if (widget.autoCompare && _left != null && _right != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_compare());
      });
    }
  }

  @override
  void dispose() {
    _runId++;
    _leftInspectTask?.cancel();
    _rightInspectTask?.cancel();
    _sameContentTask?.cancel();
    for (final task in _hashTasks.values) {
      task.cancel();
    }
    super.dispose();
  }

  void _cancelRunningTasks() {
    _runId++;
    _leftInspectTask?.cancel();
    _rightInspectTask?.cancel();
    _sameContentTask?.cancel();
    for (final task in _hashTasks.values) {
      task.cancel();
    }
    _hashTasks.clear();
    _isComparing = false;
    _isCheckingContent = false;
    _progress.clear();
  }

  void _clearSource(bool left) {
    _cancelRunningTasks();
    setState(() {
      if (left) {
        _left = null;
        _leftHash = null;
        _leftMediaInfo = null;
      } else {
        _right = null;
        _rightHash = null;
        _rightMediaInfo = null;
      }
      _hasCompared = false;
      _leftOverview = null;
      _rightOverview = null;
      _sameContent = null;
      _leftMediaInfo = null;
      _rightMediaInfo = null;
    });
  }

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _selectSource({
    required bool left,
    required ComparerSourceKind kind,
  }) async {
    final source = kind == ComparerSourceKind.text
        ? await _showTextDialog()
        : await showDialog<ComparerSource>(
            context: context,
            builder: (context) => ComparerFilePickerDialog(kind: kind),
          );
    if (!mounted || source == null) return;
    _cancelRunningTasks();
    setState(() {
      if (left) {
        _left = source;
        _leftHash = null;
        _leftMediaInfo = null;
      } else {
        _right = source;
        _rightHash = null;
        _rightMediaInfo = null;
      }
      _hasCompared = false;
      _leftOverview = null;
      _rightOverview = null;
      _sameContent = null;
    });
  }

  Future<ComparerSource?> _showTextDialog({String? initialText}) async {
    final controller = TextEditingController(text: initialText);
    try {
      return await showDialog<ComparerSource>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Paste text'),
          content: SizedBox(
            width: 520,
            child: TextField(
              controller: controller,
              minLines: 8,
              maxLines: 14,
              autofocus: true,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(
                hintText: 'Paste or enter text to compare',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
                if (!dialogContext.mounted || clipboard?.text == null) return;
                controller.text = clipboard!.text!;
              },
              child: const Text('Paste from clipboard'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(
                dialogContext,
                ComparerSource.text(controller.text),
              ),
              child: const Text('Use text'),
            ),
          ],
        ),
      );
    } finally {
      controller.dispose();
    }
  }

  Future<void> _compare() async {
    final left = _left;
    final right = _right;
    if (left == null || right == null) {
      _message('Choose a source for both sides.');
      return;
    }
    if ((left.kind == ComparerSourceKind.folder) !=
        (right.kind == ComparerSourceKind.folder)) {
      _message('Folders can only be compared with folders.');
      return;
    }
    if (left.kind != right.kind &&
        !(left.kind == ComparerSourceKind.file &&
                right.kind == ComparerSourceKind.text ||
            left.kind == ComparerSourceKind.text &&
                right.kind == ComparerSourceKind.file)) {
      _message(
        'Choose two files, two folders, two text sources, or a file and text.',
      );
      return;
    }

    _cancelRunningTasks();
    final runId = ++_runId;
    final repository = ref.read(comparerRepositoryProvider);
    setState(() {
      _isComparing = true;
      _hasCompared = false;
      _sameContent = null;
      _leftOverview = null;
      _rightOverview = null;
      _progress.clear();
    });
    if (left.kind == ComparerSourceKind.folder) {
      setState(() {
        _isComparing = false;
        _hasCompared = true;
      });
      try {
        await ref
            .read(comparerRecentComparisonsProvider.notifier)
            .add(ComparerRecentComparison(left: left, right: right));
      } catch (error) {
        if (mounted) _message('Could not save comparison history: $error');
      }
      return;
    }
    final leftTask = repository.inspect(
      left,
      onProgress: (progress) {
        if (mounted && runId == _runId) {
          setState(() => _progress['left'] = progress);
        }
      },
    );
    final rightTask = repository.inspect(
      right,
      onProgress: (progress) {
        if (mounted && runId == _runId) {
          setState(() => _progress['right'] = progress);
        }
      },
    );
    _leftInspectTask = leftTask;
    _rightInspectTask = rightTask;
    try {
      final overviews = await Future.wait([leftTask.result, rightTask.result]);
      if (!mounted || runId != _runId) return;
      setState(() {
        _leftOverview = overviews[0];
        _rightOverview = overviews[1];
        _hasCompared = true;
      });
      String? leftMediaInfo;
      String? rightMediaInfo;
      try {
        leftMediaInfo = await _mediaInformation(left, overviews[0]);
        rightMediaInfo = await _mediaInformation(right, overviews[1]);
      } catch (error) {
        if (mounted && runId == _runId) {
          _message('Could not load cached media metadata: $error');
        }
      }
      if (mounted && runId == _runId) {
        setState(() {
          _leftMediaInfo = leftMediaInfo;
          _rightMediaInfo = rightMediaInfo;
        });
      }
      try {
        await ref
            .read(comparerRecentComparisonsProvider.notifier)
            .add(ComparerRecentComparison(left: left, right: right));
      } catch (error) {
        if (mounted) _message('Could not save comparison history: $error');
      }
    } on ComparerCancelledException {
      // Replaced comparisons are deliberately discarded.
    } catch (error) {
      if (mounted && runId == _runId) {
        _message('Could not inspect the selected items: $error');
      }
    } finally {
      if (mounted && runId == _runId) {
        setState(() => _isComparing = false);
      }
    }
  }

  Future<void> _runHistory(ComparerRecentComparison comparison) async {
    ComparerSource? resolve(ComparerSource source) =>
        source.path == null && source.kind == ComparerSourceKind.text
        ? null
        : source;
    var left = resolve(comparison.left);
    var right = resolve(comparison.right);
    if (left == null) {
      left = await _showTextDialog();
      if (!mounted || left == null) return;
    }
    if (right == null) {
      right = await _showTextDialog();
      if (!mounted || right == null) return;
    }
    _cancelRunningTasks();
    setState(() {
      _left = left;
      _right = right;
      _hasCompared = false;
      _leftOverview = null;
      _rightOverview = null;
      _leftMediaInfo = null;
      _rightMediaInfo = null;
    });
    await _compare();
  }

  void _swapSides() {
    setState(() {
      final previousLeft = _left;
      final previousLeftOverview = _leftOverview;
      final previousLeftHash = _leftHash;
      final previousLeftMediaInfo = _leftMediaInfo;
      _left = _right;
      _right = previousLeft;
      _leftOverview = _rightOverview;
      _rightOverview = previousLeftOverview;
      _leftHash = _rightHash;
      _rightHash = previousLeftHash;
      _leftMediaInfo = _rightMediaInfo;
      _rightMediaInfo = previousLeftMediaInfo;
    });
  }

  void _toggleLayout() {
    setState(() {
      _forceSideBySide = !_sideBySide;
    });
  }

  bool get _sideBySide =>
      _forceSideBySide ??
      MediaQuery.orientationOf(context) == Orientation.landscape;

  Future<String?> _mediaInformation(
    ComparerSource source,
    ComparerItemOverview overview,
  ) async {
    if (source.kind != ComparerSourceKind.file) return null;
    if (overview.contentKind == ComparerContentKind.audio) {
      final duration = await ref
          .read(audioPlayerRepositoryProvider)
          .getTrackDuration(source.path!);
      return 'Duration ${duration == null ? '—' : _formatDuration(duration)}';
    }
    if (overview.contentKind != ComparerContentKind.video) return null;
    final path = source.path!.replaceAll('\\', '/');
    final devices = await ref
        .read(comparerRepositoryProvider)
        .listStorageDevices();
    final matchingDevices =
        devices.where((device) {
          final root = device.path
              .replaceAll('\\', '/')
              .replaceFirst(RegExp(r'/+$'), '');
          return path == root || path.startsWith('$root/');
        }).toList()..sort(
          (left, right) => right.path.length.compareTo(left.path.length),
        );
    if (matchingDevices.isEmpty) {
      return 'Duration — · Resolution — · Codec unavailable';
    }
    final device = matchingDevices.first;
    final root = device.path
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'/+$'), '');
    final relativePath = path == root
        ? ''
        : path.substring(root.length).replaceFirst(RegExp(r'^/+'), '');
    final video = VideoFile(
      driveId: device.id,
      relativePath: relativePath,
      name: overview.name,
      extension: overview.extension,
      size: overview.sizeBytes,
      modified: overview.modified ?? DateTime.fromMillisecondsSinceEpoch(0),
      isHidden: overview.isHidden,
      isInsideNomedia: false,
    );
    final record = await ref
        .read(videoInformationProvider)
        .getCachedInformation(video);
    final information = record?.information;
    if (information == null) {
      return 'Duration — · Resolution — · Codec unavailable';
    }
    final duration = information.durationMilliseconds == null
        ? '—'
        : _formatDuration(information.durationMilliseconds!);
    final swapsDimensions = information.rotationDegrees % 180 != 0;
    final displayedWidth = swapsDimensions
        ? information.height
        : information.width;
    final displayedHeight = swapsDimensions
        ? information.width
        : information.height;
    final resolution = displayedWidth == null || displayedHeight == null
        ? information.resolutionLabel ?? '—'
        : '$displayedWidth × $displayedHeight';
    return 'Duration $duration · Resolution $resolution · Codec unavailable';
  }

  Future<void> _checkSameContent() async {
    final left = _left;
    final right = _right;
    if (left == null || right == null) return;
    if (left.kind == ComparerSourceKind.folder) {
      _message('Use Content mode in the folder comparison to compare files.');
      return;
    }
    final repository = ref.read(comparerRepositoryProvider);
    final runId = _runId;
    late final ComparerTask<bool> task;
    if (left.kind == ComparerSourceKind.text &&
        right.kind == ComparerSourceKind.text) {
      task = repository.sameTextContent(
        left.text ?? '',
        right.text ?? '',
        onProgress: (progress) {
          if (mounted && runId == _runId) {
            setState(() => _progress['content'] = progress);
          }
        },
      );
    } else if (left.kind == ComparerSourceKind.file &&
        right.kind == ComparerSourceKind.file) {
      task = repository.sameFileContent(
        left.path!,
        right.path!,
        onProgress: (progress) {
          if (mounted && runId == _runId) {
            setState(() => _progress['content'] = progress);
          }
        },
      );
    } else if (left.kind == ComparerSourceKind.file &&
        right.kind == ComparerSourceKind.text) {
      task = repository.sameFileTextContent(
        left.path!,
        right.text ?? '',
        onProgress: (progress) {
          if (mounted && runId == _runId) {
            setState(() => _progress['content'] = progress);
          }
        },
      );
    } else if (left.kind == ComparerSourceKind.text &&
        right.kind == ComparerSourceKind.file) {
      task = repository.sameFileTextContent(
        right.path!,
        left.text ?? '',
        onProgress: (progress) {
          if (mounted && runId == _runId) {
            setState(() => _progress['content'] = progress);
          }
        },
      );
    } else {
      _message('Same-content checking is not available for this pair.');
      return;
    }
    _sameContentTask?.cancel();
    setState(() {
      _sameContentTask = task;
      _isCheckingContent = true;
      _sameContent = null;
    });
    try {
      final same = await task.result;
      if (mounted && runId == _runId) setState(() => _sameContent = same);
    } on ComparerCancelledException {
      if (mounted) setState(() => _sameContent = null);
    } catch (error) {
      if (mounted) _message('Could not compare content: $error');
    } finally {
      if (mounted && runId == _runId) {
        setState(() => _isCheckingContent = false);
      }
    }
  }

  void _cancelContentCheck() {
    _sameContentTask?.cancel();
    setState(() => _isCheckingContent = false);
  }

  Future<void> _hashSide(bool leftSide) async {
    final source = leftSide ? _left : _right;
    if (source == null) return;
    if (source.kind == ComparerSourceKind.folder) {
      _message('Hashing folders is not available in Part 1.');
      return;
    }
    final key = leftSide ? 'left' : 'right';
    final repository = ref.read(comparerRepositoryProvider);
    final task = source.kind == ComparerSourceKind.file
        ? repository.hashFile(
            source.path!,
            onProgress: (progress) {
              if (mounted) setState(() => _progress['hash:$key'] = progress);
            },
          )
        : repository.hashText(
            source.text ?? '',
            onProgress: (progress) {
              if (mounted) setState(() => _progress['hash:$key'] = progress);
            },
          );
    _hashTasks[key]?.cancel();
    setState(() => _hashTasks[key] = task);
    try {
      final digest = await task.result;
      if (mounted) {
        setState(() {
          if (leftSide) {
            _leftHash = digest;
          } else {
            _rightHash = digest;
          }
          _hashTasks.remove(key);
        });
      }
    } on ComparerCancelledException {
      if (mounted) setState(() => _hashTasks.remove(key));
    } catch (error) {
      if (mounted) {
        setState(() => _hashTasks.remove(key));
        _message('Could not calculate SHA-256: $error');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final recent = ref.watch(comparerRecentComparisonsProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Comparer'),
        actions: [
          if (_hasCompared &&
              _left?.kind != ComparerSourceKind.folder) ...[
            IconButton(
              tooltip: _sideBySide ? 'Stack panes' : 'Show panes side by side',
              onPressed: _toggleLayout,
              icon: Icon(_sideBySide ? Icons.view_agenda : Icons.view_column),
            ),
            IconButton(
              tooltip: 'Swap sides',
              onPressed: _swapSides,
              icon: Icon(_sideBySide ? Icons.swap_horiz : Icons.swap_vert),
            ),
          ],
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _SourceSlot(
            label: 'Left',
            source: _left,
            onChooseFile: () =>
                _selectSource(left: true, kind: ComparerSourceKind.file),
            onChooseFolder: () =>
                _selectSource(left: true, kind: ComparerSourceKind.folder),
            onPasteText: () =>
                _selectSource(left: true, kind: ComparerSourceKind.text),
            onClear: _left == null ? null : () => _clearSource(true),
          ),
          const SizedBox(height: 12),
          _SourceSlot(
            label: 'Right',
            source: _right,
            onChooseFile: () =>
                _selectSource(left: false, kind: ComparerSourceKind.file),
            onChooseFolder: () =>
                _selectSource(left: false, kind: ComparerSourceKind.folder),
            onPasteText: () =>
                _selectSource(left: false, kind: ComparerSourceKind.text),
            onClear: _right == null ? null : () => _clearSource(false),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _isComparing ? null : _compare,
            icon: _isComparing
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.compare_arrows),
            label: Text(_isComparing ? 'Inspecting...' : 'Compare'),
          ),
          if (_isComparing) ...[
            _progressLine('Left', _progress['left']),
            _progressLine('Right', _progress['right']),
          ],
          const SizedBox(height: 20),
          _recentList(recent),
          if (_hasCompared) ...[
            const SizedBox(height: 16),
            if (_left?.kind == ComparerSourceKind.folder ||
                _sameContent != null)
              _summaryBar(),
            const SizedBox(height: 12),
            _overviewCard(),
            const SizedBox(height: 12),
            _comparisonPanes(),
          ],
        ],
      ),
    );
  }

  Widget _recentList(AsyncValue<List<ComparerRecentComparison>> recent) => Card(
    child: ExpansionTile(
      initiallyExpanded: true,
      title: Text('Recent comparisons (${recent.asData?.value.length ?? 0})'),
      children: recent.when(
        loading: () => const [
          Padding(
            padding: EdgeInsets.all(16),
            child: CircularProgressIndicator(),
          ),
        ],
        error: (error, _) => [
          ListTile(
            title: const Text('Could not load comparison history'),
            subtitle: Text('$error'),
          ),
        ],
        data: (items) => items.isEmpty
            ? const [ListTile(title: Text('No recent comparisons'))]
            : [
                for (var index = 0; index < items.length; index++)
                  ListTile(
                    leading: const Icon(Icons.compare_arrows),
                    title: Text(
                      '${_sourceLabel(items[index].left)}  ↔  ${_sourceLabel(items[index].right)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${_kindLabel(items[index].left.kind)}  ·  ${_kindLabel(items[index].right.kind)}',
                    ),
                    onTap: () => _runHistory(items[index]),
                    trailing: IconButton(
                      tooltip: 'Remove from history',
                      onPressed: () async {
                        try {
                          await ref
                              .read(comparerRecentComparisonsProvider.notifier)
                              .removeAt(index);
                        } catch (error) {
                          _message('Could not remove history entry: $error');
                        }
                      },
                      icon: const Icon(Icons.close),
                    ),
                  ),
              ],
      ),
    ),
  );

  Widget _summaryBar() {
    final same = _sameContent;
    final text = same == true
        ? 'Identical'
        : same == false
        ? 'Content differs'
        : 'Overview compared · content not checked';
    return Card(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            Icon(
              same == true ? Icons.check_circle_outline : Icons.compare_arrows,
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(text)),
          ],
        ),
      ),
    );
  }

  Widget _overviewCard() {
    final left = _leftOverview;
    final right = _rightOverview;
    if (left == null || right == null) return const SizedBox.shrink();
    final sameSize = left.sizeBytes == right.sizeBytes;
    final sameModified = left.modified == right.modified;
    return Card(
      child: ExpansionTile(
        initiallyExpanded: true,
        title: const Text('Overview'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          _overviewHeader(),
          const Divider(),
          _overviewRow('Name', left.name, right.name),
          _overviewRow('Full path', left.path, right.path),
          _overviewRow(
            'Type',
            '${left.extension.isEmpty ? '—' : left.extension} · ${left.detectedType}',
            '${right.extension.isEmpty ? '—' : right.extension} · ${right.detectedType}',
          ),
          _overviewRow(
            'Size',
            '${left.sizeBytes} bytes (${_readableBytes(left.sizeBytes)})',
            '${right.sizeBytes} bytes (${_readableBytes(right.sizeBytes)})',
          ),
          _overviewRow(
            'Size difference',
            _sizeDifference(left.sizeBytes, right.sizeBytes),
            _sizeDifference(right.sizeBytes, left.sizeBytes),
          ),
          if (_left?.kind == ComparerSourceKind.folder)
            _overviewRow(
              'Contents',
              '${left.fileCount ?? 0} files · ${left.folderCount ?? 0} folders',
              '${right.fileCount ?? 0} files · ${right.folderCount ?? 0} folders',
            ),
          _overviewRow(
            'Modified',
            _formatModified(left.modified),
            _formatModified(right.modified),
          ),
          if (_leftMediaInfo != null || _rightMediaInfo != null)
            _overviewRow(
              'Media',
              _leftMediaInfo ?? '—',
              _rightMediaInfo ?? '—',
            ),
          _overviewRow(
            'Hidden',
            left.isHidden ? 'Yes' : 'No',
            right.isHidden ? 'Yes' : 'No',
          ),
          _statusRow('Same size', sameSize),
          _statusRow(
            'Same modified time',
            left.modified == null || right.modified == null
                ? null
                : sameModified,
          ),
          _sameContentRow(),
          const Divider(),
          Row(
            children: [
              Expanded(child: _hashAction('Left', true, _leftHash)),
              const SizedBox(width: 8),
              Expanded(child: _hashAction('Right', false, _rightHash)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _overviewHeader() => Row(
    children: [
      Expanded(
        child: Text('Left', style: Theme.of(context).textTheme.labelLarge),
      ),
      Expanded(
        child: Text('Right', style: Theme.of(context).textTheme.labelLarge),
      ),
    ],
  );

  Widget _overviewRow(String label, String left, String right) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 94,
          child: Text(
            label,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(child: SelectableText(left)),
        const SizedBox(width: 8),
        Expanded(child: SelectableText(right)),
      ],
    ),
  );

  Widget _statusRow(String label, bool? same) => ListTile(
    dense: true,
    contentPadding: EdgeInsets.zero,
    leading: Icon(
      same == null
          ? Icons.remove_circle_outline
          : same
          ? Icons.check_circle_outline
          : Icons.difference_outlined,
      color: same == null
          ? Theme.of(context).colorScheme.onSurfaceVariant
          : same
          ? Theme.of(context).colorScheme.primary
          : Theme.of(context).colorScheme.onSurfaceVariant,
    ),
    title: Text(
      '$label: ${same == null
          ? 'Not available'
          : same
          ? 'Yes'
          : 'No'}',
    ),
  );

  Widget _sameContentRow() {
    final sourceKind = _left?.kind;
    final canCheck = sourceKind != ComparerSourceKind.folder;
    final progress = _progress['content'];
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        _sameContent == true ? Icons.check_circle_outline : Icons.content_copy,
      ),
      title: Text(
        _isCheckingContent
            ? 'Checking content...'
            : _sameContent == null
            ? 'Same content: Not checked'
            : 'Same content: ${_sameContent! ? 'Yes' : 'No'}',
      ),
      subtitle: _isCheckingContent ? _progressText(progress) : null,
      trailing: _isCheckingContent
          ? IconButton(
              tooltip: 'Cancel',
              onPressed: _cancelContentCheck,
              icon: const Icon(Icons.close),
            )
          : TextButton(
              onPressed: canCheck ? _checkSameContent : null,
              child: const Text('Check'),
            ),
    );
  }

  Widget _hashAction(String side, bool left, String? digest) {
    final key = left ? 'left' : 'right';
    final task = _hashTasks[key];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OutlinedButton.icon(
          onPressed: task == null
              ? () => _hashSide(left)
              : () {
                  task.cancel();
                  setState(() => _hashTasks.remove(key));
                },
          icon: Icon(task == null ? Icons.tag : Icons.close),
          label: Text(task == null ? 'Hash $side' : 'Cancel $side hash'),
        ),
        if (digest != null) SelectableText(digest),
        if (task != null) _progressText(_progress['hash:$key']),
      ],
    );
  }

  Widget _comparisonPanes() {
    final left = _left!;
    final right = _right!;
    if (left.kind == ComparerSourceKind.folder) {
      return ComparerFolderDiffView(
        repository: ref.read(comparerRepositoryProvider),
        left: left,
        right: right,
        onOverviews: (leftOverview, rightOverview) {
          if (!mounted) return;
          setState(() {
            _leftOverview = leftOverview;
            _rightOverview = rightOverview;
          });
        },
        chooseReportFolder: () async {
          final source = await showDialog<ComparerSource>(
            context: context,
            builder: (context) =>
                const ComparerFilePickerDialog(kind: ComparerSourceKind.folder),
          );
          return source?.path;
        },
      );
    }
    return ComparerDiffWorkspace(
      repository: ref.read(comparerRepositoryProvider),
      left: left,
      right: right,
      leftOverview: _leftOverview!,
      rightOverview: _rightOverview!,
      leftMediaInfo: _leftMediaInfo,
      rightMediaInfo: _rightMediaInfo,
      sideBySide: _sideBySide,
      onToggleLayout: _toggleLayout,
    );
  }

  Widget _progressLine(String label, ComparerProgress? progress) {
    if (progress == null) return const SizedBox.shrink();
    return ListTile(
      dense: true,
      title: Text('$label ${_progressTextValue(progress)}'),
      subtitle: LinearProgressIndicator(value: progress.fraction),
    );
  }

  Widget _progressText(ComparerProgress? progress) => progress == null
      ? const LinearProgressIndicator()
      : Text(_progressTextValue(progress));

  String _progressTextValue(ComparerProgress progress) {
    if (progress.totalBytes != null) {
      return '${_readableBytes(progress.completedBytes)} of ${_readableBytes(progress.totalBytes!)}';
    }
    if (progress.completedItems != null) {
      return '${progress.completedItems} items scanned';
    }
    return 'Working...';
  }
}

class _SourceSlot extends StatelessWidget {
  const _SourceSlot({
    required this.label,
    required this.source,
    required this.onChooseFile,
    required this.onChooseFolder,
    required this.onPasteText,
    required this.onClear,
  });

  final String label;
  final ComparerSource? source;
  final VoidCallback onChooseFile;
  final VoidCallback onChooseFolder;
  final VoidCallback onPasteText;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          if (source != null)
            ListTile(
              dense: true,
              leading: Icon(switch (source!.kind) {
                ComparerSourceKind.file => Icons.insert_drive_file_outlined,
                ComparerSourceKind.folder => Icons.folder_outlined,
                ComparerSourceKind.text => Icons.text_snippet_outlined,
              }),
              title: Text(
                source!.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                source!.displayPath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              contentPadding: EdgeInsets.zero,
              trailing: IconButton(
                tooltip: 'Clear $label source',
                onPressed: onClear,
                icon: const Icon(Icons.close),
              ),
            ),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                onPressed: onChooseFile,
                icon: const Icon(Icons.insert_drive_file_outlined),
                label: const Text('Choose file'),
              ),
              OutlinedButton.icon(
                onPressed: onChooseFolder,
                icon: const Icon(Icons.folder_outlined),
                label: const Text('Choose folder'),
              ),
              OutlinedButton.icon(
                onPressed: onPasteText,
                icon: const Icon(Icons.content_paste),
                label: const Text('Paste text'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

class ComparerFilePickerDialog extends ConsumerStatefulWidget {
  const ComparerFilePickerDialog({super.key, required this.kind});

  final ComparerSourceKind kind;

  @override
  ConsumerState<ComparerFilePickerDialog> createState() =>
      _ComparerFilePickerDialogState();
}

class _ComparerFilePickerDialogState
    extends ConsumerState<ComparerFilePickerDialog> {
  List<StorageDevice> _devices = const [];
  List<FileSystemEntry> _entries = const [];
  String? _currentPath;
  bool _loading = true;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_loadDevices());
  }

  Future<void> _loadDevices() async {
    try {
      final devices = await ref
          .read(comparerRepositoryProvider)
          .listStorageDevices();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _loading = false;
      });
      if (devices.isNotEmpty) await _openDirectory(devices.first.path);
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error;
        });
      }
    }
  }

  Future<void> _openDirectory(String path) async {
    setState(() {
      _loading = true;
      _error = null;
      _currentPath = path;
    });
    try {
      final entries = await ref
          .read(comparerRepositoryProvider)
          .listDirectory(path);
      if (!mounted) return;
      entries.sort((left, right) {
        if (left.isDirectory != right.isDirectory) {
          return left.isDirectory ? -1 : 1;
        }
        return left.name.toLowerCase().compareTo(right.name.toLowerCase());
      });
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error;
        });
      }
    }
  }

  String? _parentPath() {
    final current = _currentPath;
    if (current == null) return null;
    final normalized = current
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'/+$'), '');
    final slash = normalized.lastIndexOf('/');
    if (slash < 0) return null;
    final parent = slash == 0 ? '/' : normalized.substring(0, slash);
    if (_devices.any((device) => device.path == current)) return null;
    return parent;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.kind == ComparerSourceKind.file ? 'Choose file' : 'Choose folder',
    ),
    content: SizedBox(
      width: 560,
      height: 440,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_devices.length > 1)
            DropdownButton<String>(
              isExpanded: true,
              value: _devices.any((device) => device.path == _currentPath)
                  ? _currentPath
                  : null,
              hint: const Text('Storage'),
              items: [
                for (final device in _devices)
                  DropdownMenuItem(
                    value: device.path,
                    child: Text(device.name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (path) {
                if (path != null) unawaited(_openDirectory(path));
              },
            ),
          Row(
            children: [
              IconButton(
                tooltip: 'Up one folder',
                onPressed: _parentPath() == null
                    ? null
                    : () => unawaited(_openDirectory(_parentPath()!)),
                icon: const Icon(Icons.arrow_upward),
              ),
              Expanded(
                child: MarqueeText(
                  _currentPath ?? 'Choose storage',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              if (widget.kind == ComparerSourceKind.folder &&
                  _currentPath != null)
                TextButton(
                  onPressed: () => Navigator.pop(
                    context,
                    ComparerSource.folder(_currentPath!),
                  ),
                  child: const Text('Select this folder'),
                ),
            ],
          ),
          const Divider(height: 1),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(child: Text('Could not read this folder: $_error'))
                : _currentPath == null
                ? _storageRoots()
                : _entries.isEmpty
                ? const Center(child: Text('This folder is empty'))
                : ListView.builder(
                    itemCount: _entries.length,
                    itemBuilder: (context, index) {
                      final entry = _entries[index];
                      return ListTile(
                        leading: Icon(
                          entry.isDirectory
                              ? Icons.folder_outlined
                              : Icons.insert_drive_file_outlined,
                        ),
                        title: Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing:
                            widget.kind == ComparerSourceKind.file &&
                                !entry.isDirectory
                            ? IconButton(
                                tooltip: 'Choose file',
                                onPressed: () => Navigator.pop(
                                  context,
                                  ComparerSource.file(entry.path),
                                ),
                                icon: const Icon(Icons.check),
                              )
                            : null,
                        onTap: entry.isDirectory
                            ? () => unawaited(_openDirectory(entry.path))
                            : widget.kind == ComparerSourceKind.file
                            ? () => Navigator.pop(
                                context,
                                ComparerSource.file(entry.path),
                              )
                            : null,
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
    ],
  );

  Widget _storageRoots() => ListView(
    children: [
      for (final device in _devices)
        ListTile(
          leading: const Icon(Icons.storage),
          title: Text(device.name),
          subtitle: Text(device.path),
          onTap: () => unawaited(_openDirectory(device.path)),
        ),
    ],
  );
}

String _sourceLabel(ComparerSource source) =>
    source.path == null ? 'Pasted text' : source.path!;

String _kindLabel(ComparerSourceKind kind) => switch (kind) {
  ComparerSourceKind.file => 'File',
  ComparerSourceKind.folder => 'Folder',
  ComparerSourceKind.text => 'Text',
};

String _readableBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var index = -1;
  do {
    value /= 1024;
    index++;
  } while (value >= 1024 && index < units.length - 1);
  return '${value.toStringAsFixed(1)} ${units[index]}';
}

String _sizeDifference(int thisSize, int otherSize) {
  final difference = thisSize - otherSize;
  if (difference == 0) return '0 bytes (same)';
  return '${_readableBytes(difference.abs())} '
      '${difference > 0 ? 'larger' : 'smaller'}';
}

String _formatModified(DateTime? modified) =>
    modified?.toLocal().toString() ?? '—';

String _formatDuration(int milliseconds) {
  final duration = Duration(milliseconds: milliseconds);
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final seconds = duration.inSeconds.remainder(60);
  return '${hours.toString().padLeft(2, '0')}:'
      '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}';
}
