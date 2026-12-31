import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../src/rust/api/sftp.dart' as rust;
import '../terminal/terminal_session.dart';
import '../theme.dart';
import '../window_control.dart';
import 'selector.dart';
import '../i18n.dart';

String formatSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return unit == 0 ? '$bytes B' : '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
}

String formatPermissions(int mode) {
  const letters = 'rwxrwxrwx';
  final buffer = StringBuffer();
  for (var bit = 0; bit < 9; bit++) {
    buffer.write(mode & (1 << (8 - bit)) != 0 ? letters[bit] : '-');
  }
  return buffer.toString();
}

String formatTime(int seconds) {
  if (seconds == 0) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
}

String remoteJoin(String dir, String name) => dir.endsWith('/') ? '$dir$name' : '$dir/$name';

String remoteParent(String path) {
  final trimmed = path.endsWith('/') && path.length > 1 ? path.substring(0, path.length - 1) : path;
  final index = trimmed.lastIndexOf('/');
  return index <= 0 ? '/' : trimmed.substring(0, index);
}

/// 本地已有同名文件时加序号：a.txt → a (1).txt
String uniqueLocalPath(String dir, String name) {
  var candidate = '$dir${Platform.pathSeparator}$name';
  if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) return candidate;
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var index = 1;; index++) {
    candidate = '$dir${Platform.pathSeparator}$stem ($index)$ext';
    if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) return candidate;
  }
}

class _Transfer {
  _Transfer({required this.name, required this.upload, required this.localPath});
  final String name;
  final bool upload;
  final String localPath;
  int done = 0;
  int total = 0;
  bool finished = false;
  String error = '';
}

class SftpPanel extends StatefulWidget {
  const SftpPanel({super.key, required this.session, required this.onClose, this.visible = true});

  final TerminalSession session;
  final VoidCallback onClose;
  final bool visible;

  @override
  State<SftpPanel> createState() => _SftpPanelState();
}

class _SftpPanelState extends State<SftpPanel> {
  int? _sftp;
  String _path = '';
  String? _requestedPath;
  int _listingRequest = 0;
  List<rust.SftpFileEntry> _entries = [];
  bool _loading = true;
  String _error = '';
  final TextEditingController _pathField = TextEditingController();
  final List<_Transfer> _transfers = [];
  final Set<String> _selected = {};
  final Map<String, ({bool extend, bool toggle})> _clickModifiers = {};
  String? _selectionAnchor;
  AppState? _app;

  @override
  void initState() {
    super.initState();
    _connect();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    if (_app != app) {
      _app?.dropTargets.remove(this);
      app.dropTargets[this] = (_globalRect, _uploadAll);
      _app = app;
    }
  }

  @override
  void dispose() {
    _app?.dropTargets.remove(this);
    final id = _sftp;
    if (id != null) rust.sftpClose(id: id);
    _pathField.dispose();
    super.dispose();
  }

  Rect? _globalRect() {
    if (!widget.visible) return null;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  Future<void> _connect() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final termId = widget.session.id;
      final id = _sftp ?? await rust.sftpOpen(termId: termId);
      if (!mounted) {
        rust.sftpClose(id: id);
        return;
      }
      _sftp = id;
      final path = widget.session.sftpDirectory ?? await rust.sftpInitialDirectory(id: id, termId: termId);
      if (mounted) await _open(path);
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$error';
        });
      }
    }
  }

  Future<void> _open(String path) async {
    final id = _sftp;
    if (!mounted || id == null) return;
    final request = ++_listingRequest;
    _requestedPath = path;
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final entries = await rust.sftpList(id: id, path: path);
      if (!mounted || request != _listingRequest) return;
      setState(() {
        if (path == _path) {
          final names = entries.map((entry) => entry.name).toSet();
          _selected.retainAll(names);
          if (!names.contains(_selectionAnchor)) _selectionAnchor = null;
        } else {
          _selected.clear();
          _clickModifiers.clear();
          _selectionAnchor = null;
        }
        _path = path;
        widget.session.sftpDirectory = path;
        _pathField.text = path;
        _entries = entries;
        _loading = false;
      });
    } catch (error) {
      if (mounted && request == _listingRequest) {
        setState(() {
          _loading = false;
          _error = '$error';
        });
      }
    }
  }

  void _retry() {
    final path = _requestedPath;
    if (_sftp == null || path == null) {
      _connect();
    } else {
      _open(path);
    }
  }

  Future<void> _run(Future<void> Function(int id) action) async {
    final id = _sftp;
    if (!mounted || id == null) return;
    try {
      await action(id);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
      return;
    }
    await _open(_path);
  }

  Future<void> _track(_Transfer transfer, Stream<rust.SftpProgress> stream) async {
    setState(() => _transfers.insert(0, transfer));
    try {
      await for (final progress in stream) {
        if (!mounted) return;
        setState(() {
          if (progress.finished) {
            transfer.finished = true;
            transfer.error = progress.error;
          } else {
            transfer.done = progress.done;
            transfer.total = progress.total;
          }
        });
        if (progress.finished && transfer.upload) _open(_path);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          transfer.finished = true;
          transfer.error = '$error';
        });
      }
    }
  }

  Future<void> _download(rust.SftpFileEntry entry, String directory) async {
    final id = _sftp;
    if (!mounted || id == null) return;
    final local = uniqueLocalPath(rust.downloadsDir(), entry.name);
    final transfer = _Transfer(name: entry.name, upload: false, localPath: local)..total = entry.size;
    await _track(transfer, rust.sftpDownload(id: id, remote: remoteJoin(directory, entry.name), local: local));
  }

  Future<void> _pickUploads() async {
    final destination = _path;
    final paths = await WindowControl.pickFiles();
    if (mounted) _uploadAll(paths, directory: destination);
  }

  /// 所选文件或拖到面板上的文件 / 文件夹上传到目标目录
  void _uploadAll(List<String> paths, {String? directory}) {
    final id = _sftp;
    if (id == null) return;
    final destination = directory ?? _path;
    for (final path in paths) {
      final name = path.split(Platform.pathSeparator).where((part) => part.isNotEmpty).last;
      final transfer = _Transfer(name: name, upload: true, localPath: path);
      _track(transfer, rust.sftpUpload(id: id, local: path, remote: remoteJoin(destination, name)));
    }
  }

  void _select(String name, {required bool extend, required bool toggle}) {
    final index = _entries.indexWhere((entry) => entry.name == name);
    if (index < 0) return;
    setState(() {
      final anchor = _entries.indexWhere((entry) => entry.name == _selectionAnchor);
      if (extend && anchor >= 0) {
        final (start, end) = anchor < index ? (anchor, index) : (index, anchor);
        if (!toggle) _selected.clear();
        _selected.addAll(_entries.getRange(start, end + 1).map((entry) => entry.name));
        return;
      }
      if (toggle) {
        if (!_selected.remove(name)) _selected.add(name);
      } else {
        _selected
          ..clear()
          ..add(name);
      }
      _selectionAnchor = name;
    });
  }

  Future<void> _deleteEntries(String directory, List<rust.SftpFileEntry> entries) async {
    final id = _sftp;
    if (!mounted || id == null) return;
    final errors = <String>[];
    for (final entry in entries) {
      try {
        await rust.sftpRemove(id: id, path: remoteJoin(directory, entry.name), isDir: entry.isDir && !entry.isLink);
      } catch (error) {
        errors.add('${entry.name}: $error');
      }
      if (!mounted) return;
    }
    if (directory == _path && (!_loading || _requestedPath == directory)) {
      await _open(directory);
    }
    if (mounted && errors.isNotEmpty) setState(() => _error = errors.join('\n'));
  }

  Future<void> _entryMenu(Offset position) async {
    final directory = _path;
    final entries = _entries.where((entry) => _selected.contains(entry.name)).toList();
    final single = entries.length == 1 ? entries.single : null;
    final files = entries.where((entry) => !entry.isDir).toList();
    final colors = AppTheme.of(context);
    PopupMenuItem<String> item(String value, String label, {bool danger = false}) => PopupMenuItem(
          value: value,
          height: 30,
          child: Text(tr(label), style: TextStyle(fontSize: 13, color: danger ? colors.danger : colors.text)),
        );
    final chosen = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(position.dx, position.dy, position.dx, position.dy),
      items: [
        if (single?.isDir == true) item('open', '打开'),
        if (files.isNotEmpty) item('download', single == null ? '下载所选文件' : '下载到“下载”文件夹'),
        if (single != null) item('rename', '重命名'),
        item('copy', single == null ? '复制所选路径' : '复制路径'),
        const PopupMenuDivider(height: 8),
        item('delete', '删除', danger: true),
      ],
    );
    if (!mounted || chosen == null) return;
    switch (chosen) {
      case 'open':
        _open(remoteJoin(directory, single!.name));
      case 'download':
        for (final entry in files) {
          await _download(entry, directory);
        }
      case 'copy':
        Clipboard.setData(ClipboardData(text: entries.map((entry) => remoteJoin(directory, entry.name)).join('\n')));
      case 'rename':
        final entry = single!;
        final name = await showTextPrompt(context, title: '重命名', initial: entry.name);
        if (name == null || name.trim().isEmpty || name == entry.name) return;
        await _run((id) => rust.sftpRename(id: id, from: remoteJoin(directory, entry.name), to: remoteJoin(directory, name.trim())));
      case 'delete':
        final ok = await showConfirm(
          context,
          title: single == null
              ? tr('删除所选的 {count} 项？', {'count': '${entries.length}'})
              : tr('删除{kind}？', {'kind': tr(single.isDir ? '文件夹' : '文件')}),
          message: single == null
              ? tr('所选文件和文件夹及其内容会被删除，无法恢复。')
              : tr(single.isDir ? '「{name}」及其中的全部内容会被删除，无法恢复。' : '「{name}」会被删除，无法恢复。', {'name': single.name}),
          confirm: '删除',
          danger: true,
        );
        if (!ok) return;
        await _deleteEntries(directory, entries);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.of(context);
    Widget tool(IconData icon, String tip, VoidCallback? onTap) => IconButton(
          tooltip: tr(tip),
          iconSize: 16,
          visualDensity: VisualDensity.compact,
          icon: Icon(icon, color: colors.textDim),
          onPressed: onTap,
        );

    return Material(
      color: colors.surface,
      elevation: 8,
      child: Container(
        decoration: BoxDecoration(border: Border(left: BorderSide(color: colors.border))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            color: colors.chrome,
            child: Row(children: [
              const SizedBox(width: 4),
              Text('SFTP', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: colors.text)),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _pathField,
                  style: TextStyle(fontSize: 12, color: colors.text, fontFamily: 'Menlo'),
                  decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
                  onSubmitted: (value) => _open(value.trim().isEmpty ? '/' : value.trim()),
                ),
              ),
              tool(Icons.arrow_upward, '上一级', _path == '/' || _path.isEmpty ? null : () => _open(remoteParent(_path))),
              tool(Icons.refresh, '刷新', _loading ? null : () => _path.isEmpty ? _retry() : _open(_path)),
              tool(Icons.create_new_folder_outlined, '新建文件夹', _path.isEmpty
                  ? null
                  : () async {
                      final name = await showTextPrompt(context, title: '新建文件夹');
                      if (name == null || name.trim().isEmpty) return;
                      await _run((id) => rust.sftpMkdir(id: id, path: remoteJoin(_path, name.trim())));
                    }),
              tool(Icons.file_upload_outlined, '上传文件', _loading || _path.isEmpty ? null : _pickUploads),
              tool(Icons.chevron_right, '关闭 SFTP 文件面板', widget.onClose),
            ]),
          ),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (_error.isNotEmpty)
            Container(
              padding: const EdgeInsets.all(8),
              color: colors.danger.withValues(alpha: 0.12),
              child: Row(children: [
                Expanded(child: Text(_error, style: TextStyle(fontSize: 12, color: colors.danger))),
                TextButton(onPressed: _retry, child: Text(tr('重试'))),
              ]),
            ),
          Expanded(
            child: _entries.isEmpty && !_loading
                ? Center(child: Text(_error.isEmpty ? tr('空文件夹\n拖入文件即可上传') : '', textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: colors.textDim)))
                : ListView.builder(
                    itemCount: _entries.length,
                    itemExtent: 30,
                    itemBuilder: (context, index) {
                      final entry = _entries[index];
                      final selected = _selected.contains(entry.name);
                      return Listener(
                        key: ValueKey(entry.name),
                        onPointerDown: (event) {
                          if (event.buttons != kPrimaryButton) return;
                          final keyboard = HardwareKeyboard.instance;
                          _clickModifiers[entry.name] = (
                            extend: keyboard.isShiftPressed,
                            toggle: keyboard.isMetaPressed || keyboard.isControlPressed,
                          );
                        },
                        onPointerCancel: (_) => _clickModifiers.remove(entry.name),
                        child: GestureDetector(
                          onTap: () {
                            final modifiers = _clickModifiers.remove(entry.name);
                            _select(entry.name, extend: modifiers?.extend ?? false, toggle: modifiers?.toggle ?? false);
                          },
                          onDoubleTap: () {
                            final modifiers = _clickModifiers.remove(entry.name);
                            final extend = modifiers?.extend ?? false;
                            final toggle = modifiers?.toggle ?? false;
                            _select(entry.name, extend: extend, toggle: toggle);
                            if (extend || toggle) return;
                            if (entry.isDir) {
                              _open(remoteJoin(_path, entry.name));
                            } else {
                              _download(entry, _path);
                            }
                          },
                          onSecondaryTapUp: (details) {
                            if (!_selected.contains(entry.name)) {
                              setState(() {
                                _selected
                                  ..clear()
                                  ..add(entry.name);
                                _selectionAnchor = entry.name;
                              });
                            }
                            _entryMenu(details.globalPosition);
                          },
                          child: Semantics(
                            selected: selected,
                            child: Container(
                              color: selected ? colors.accent.withValues(alpha: 0.18) : Colors.transparent,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                              child: Row(children: [
                                Icon(
                                  entry.isDir ? Icons.folder_outlined : (entry.isLink ? Icons.link : Icons.insert_drive_file_outlined),
                                  size: 15,
                                  color: entry.isDir ? colors.accent : colors.textDim,
                                ),
                                const SizedBox(width: 8),
                                Expanded(flex: 3, child: Text(entry.name, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: colors.text))),
                                SizedBox(
                                  width: 64,
                                  child: Text(entry.isDir ? '' : formatSize(entry.size), textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: colors.textDim)),
                                ),
                                const SizedBox(width: 10),
                                Flexible(flex: 2, child: Text(formatTime(entry.modified), overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: colors.textDim))),
                                const SizedBox(width: 10),
                                Flexible(child: Text(formatPermissions(entry.permissions), overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: colors.textDim, fontFamily: 'Menlo'))),
                              ]),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          if (_transfers.isNotEmpty) _transferList(colors),
        ]),
      ),
    );
  }

  Widget _transferList(AppColors colors) {
    return Container(
      constraints: const BoxConstraints(maxHeight: 150),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: colors.border))),
      child: ListView(shrinkWrap: true, padding: const EdgeInsets.symmetric(vertical: 4), children: [
        for (final transfer in _transfers)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(children: [
              Icon(transfer.upload ? Icons.upload : Icons.download, size: 14, color: colors.textDim),
              const SizedBox(width: 8),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(transfer.name, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: colors.text)),
                  const SizedBox(height: 3),
                  if (transfer.error.isNotEmpty)
                    Text(transfer.error, style: TextStyle(fontSize: 11, color: colors.danger))
                  else
                    LinearProgressIndicator(
                      minHeight: 3,
                      value: transfer.finished ? 1 : (transfer.total > 0 ? transfer.done / transfer.total : null),
                    ),
                ]),
              ),
              const SizedBox(width: 8),
              if (transfer.finished && transfer.error.isEmpty && !transfer.upload)
                TextButton(
                  onPressed: () => Platform.isMacOS
                      ? Process.run('open', ['-R', transfer.localPath])
                      : Process.run('explorer', ['/select,', transfer.localPath]),
                  child: Text(tr(Platform.isMacOS ? '在访达中显示' : '在资源管理器中显示'), style: const TextStyle(fontSize: 11)),
                )
              else
                Text(
                  transfer.finished ? tr(transfer.error.isEmpty ? '完成' : '失败') : formatSize(transfer.done),
                  style: TextStyle(fontSize: 11, color: colors.textDim),
                ),
            ]),
          ),
      ]),
    );
  }
}

/// SSH 窗格右上角的 SFTP 按钮
class SftpButton extends StatelessWidget {
  const SftpButton({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.of(context);
    return Tooltip(
      message: tr('打开 SFTP 文件面板'),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: colors.surfaceRaised.withValues(alpha: 0.8),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: colors.border),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.folder_open_outlined, size: 13, color: colors.textDim),
            const SizedBox(width: 4),
            Text('SFTP', style: TextStyle(fontSize: 11, color: colors.textDim)),
          ]),
        ),
      ),
    );
  }
}
