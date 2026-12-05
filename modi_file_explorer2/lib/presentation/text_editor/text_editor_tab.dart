import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/filesystem/file_change_notifier.dart';
import '../../core/providers/text_file_providers.dart';
import '../../core/providers/file_content_provider.dart';
import '../../domain/entities/detected_file_content.dart';
import '../common/detected_content_recovery.dart';

enum TextEditorCloseDecision { save, discard, cancel }

class TextEditorTab extends ConsumerStatefulWidget {
  const TextEditorTab({
    super.key,
    required this.path,
    this.allowNonText = false,
  });

  final String path;
  final bool allowNonText;

  @override
  TextEditorTabState createState() => TextEditorTabState();
}

class TextEditorTabState extends ConsumerState<TextEditorTab>
    with AutomaticKeepAliveClientMixin {
  TextEditingController? _controller;
  final FocusNode _focusNode = FocusNode();
  final ScrollController _textScrollController = ScrollController();
  Object? _loadError;
  DetectedFileContent? _detectedContentMismatch;
  bool _loading = true;
  bool _saving = false;
  bool _dirty = false;
  bool _editing = false;
  String? _lastSavedContents;

  bool get hasUnsavedChanges => _dirty;

  @override
  void initState() {
    super.initState();
    _loadFile();
  }

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _controller?.dispose();
    _focusNode.dispose();
    _textScrollController.dispose();
    super.dispose();
  }

  Future<void> _loadFile() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final detectedContent = await ref.read(sniffFileContentProvider)(
        widget.path,
      );
      if (!mounted) return;
      _detectedContentMismatch =
          detectedContent.isKnown && !detectedContent.isText
          ? detectedContent
          : null;
      if (!widget.allowNonText && !detectedContent.isText) {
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
        if (!mounted) return;
        if (openAnyway != true) {
          setState(() {
            _loadError = StateError('Opening was canceled');
            _loading = false;
          });
          return;
        }
      }
      final contents = await ref
          .read(textFileRepositoryProvider)
          .readText(widget.path);
      if (!mounted) return;
      final controller = TextEditingController(text: contents)
        ..addListener(_onTextChanged);
      setState(() {
        _controller?.removeListener(_onTextChanged);
        _controller?.dispose();
        _controller = controller;
        _lastSavedContents = contents;
        _dirty = false;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = error;
        _loading = false;
      });
    }
  }

  void _onTextChanged() {
    final isDirty = _controller?.text != _lastSavedContents;
    if (_dirty != isDirty) setState(() => _dirty = isDirty);
  }

  void _toggleEditing() {
    if (_editing) {
      _focusNode.unfocus();
      setState(() => _editing = false);
      return;
    }
    setState(() => _editing = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editing) _focusNode.requestFocus();
    });
  }

  Future<bool> saveFromClosePrompt() => _save(showFeedback: false);

  Future<bool> handleWillPop({required VoidCallback onClose}) async {
    final controller = _controller;
    final selection = controller?.selection;
    if (controller != null &&
        selection != null &&
        selection.isValid &&
        !selection.isCollapsed) {
      controller.selection = TextSelection.collapsed(
        offset: selection.extentOffset,
      );
      return true;
    }

    if (_editing) {
      _toggleEditing();
      return true;
    }

    if (await confirmClose(context)) onClose();
    return true;
  }

  Future<bool> confirmClose(BuildContext context) async {
    if (!_dirty) return true;
    final decision = await showUnsavedChangesDialog(
      context,
      fileCount: 1,
      fileName: widget.path.split(RegExp(r'[/\\]')).last,
    );
    if (decision == TextEditorCloseDecision.cancel || decision == null) {
      return false;
    }
    if (decision == TextEditorCloseDecision.discard) return true;
    return _save(showFeedback: false);
  }

  static Future<TextEditorCloseDecision?> showUnsavedChangesDialog(
    BuildContext context, {
    required int fileCount,
    String? fileName,
    bool isExit = false,
  }) {
    final message = fileCount == 1
        ? 'Save changes to "$fileName" before ${isExit ? 'exiting' : 'closing'}?'
        : '$fileCount files have unsaved changes. Save them before exiting?';
    return showDialog<TextEditorCloseDecision>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Unsaved changes'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.pop(context, TextEditorCloseDecision.cancel),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.pop(context, TextEditorCloseDecision.discard),
            child: const Text('Discard'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, TextEditorCloseDecision.save),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<bool> _save({bool showFeedback = true}) async {
    final contents = _controller?.text;
    if (contents == null || _saving) return false;
    setState(() => _saving = true);
    try {
      await ref
          .read(textFileRepositoryProvider)
          .writeText(widget.path, contents);
      FileChangeNotifier.instance.publish([
        FileChange(kind: FileChangeKind.modified, path: widget.path),
      ]);
      if (!mounted) return false;
      setState(() {
        _saving = false;
        _lastSavedContents = contents;
        _dirty = _controller?.text != _lastSavedContents;
      });
      if (showFeedback) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('File saved')));
      }
      return true;
    } catch (error) {
      if (!mounted) return false;
      setState(() => _saving = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not save file: $error')));
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final fileName = widget.path.split(RegExp(r'[/\\]')).last;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Column(
      children: [
        Material(
          color: Theme.of(context).colorScheme.surfaceContainerLow,
          child: SizedBox(
            height: 52,
            child: Row(
              children: [
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: _editing ? 'View file' : 'Edit file',
                  onPressed: _loading || _loadError != null
                      ? null
                      : _toggleEditing,
                  icon: Icon(
                    _editing ? Icons.edit : Icons.edit_outlined,
                    color: _editing ? Colors.green : null,
                  ),
                ),
                IconButton(
                  tooltip: 'Save',
                  onPressed: _dirty && !_saving ? _save : null,
                  icon: _saving
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                ),
                const SizedBox(width: 8),
              ],
            ),
          ),
        ),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _loadError != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _detectedContentMismatch != null
                                ? 'This file is ${_detectedContentMismatch!.description}, not text.'
                                : 'Could not open file: $_loadError',
                          ),
                          DetectedContentRecoveryAction(
                            path: widget.path,
                            currentCategory: 'Text',
                            detectedContent: _detectedContentMismatch,
                          ),
                          const SizedBox(height: 12),
                          FilledButton(
                            onPressed: _loadFile,
                            child: const Text('Retry'),
                          ),
                        ],
                      ),
                    ),
                  )
                : Scrollbar(
                    controller: _textScrollController,
                    thumbVisibility: true,
                    interactive: true,
                    child: TextField(
                      controller: _controller,
                      focusNode: _focusNode,
                      scrollController: _textScrollController,
                      readOnly: !_editing,
                      expands: true,
                      minLines: null,
                      maxLines: null,
                      textAlignVertical: TextAlignVertical.top,
                      keyboardType: TextInputType.multiline,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        alignLabelWithHint: true,
                      ),
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}
