import 'dart:io';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'local_file_repository.dart';
import 'local_store.dart';
import 'local_video.dart';
import 'local_video_library.dart';
import 'models.dart';
import 'player_screen.dart';

/// 本地视频：全设备扫描结果 + 一键播放（复用 PlayerScreen）。
class LocalVideoScreen extends StatefulWidget {
  const LocalVideoScreen({
    super.key,
    required this.repository,
    required this.store,
    this.embedded = false,
  });

  final AppRepository repository;
  final LocalStore store;
  final bool embedded;

  @override
  State<LocalVideoScreen> createState() => _LocalVideoScreenState();
}

class _LocalVideoScreenState extends State<LocalVideoScreen> {
  late final LocalVideoLibrary _library;
  final _search = TextEditingController();
  final _scroll = ScrollController();
  LocalVideoSort _sort = LocalVideoSort.recent;
  String _folder = '';
  bool _grid = true;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _library = LocalVideoLibrary.current ?? LocalVideoLibrary();
    _library.addListener(_onLibraryChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_library.ready) {
        _library.initialize();
      }
    });
  }

  @override
  void dispose() {
    _library.removeListener(_onLibraryChanged);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onLibraryChanged() {
    if (mounted) setState(() {});
  }

  List<LocalVideoItem> get _visible {
    final filtered = filterLocalVideos(
      _library.items,
      query: _query,
      folder: _folder,
    );
    return sortLocalVideos(filtered, _sort);
  }

  void _play(LocalVideoItem item) {
    final drama = Drama(
      id: 'local:${item.path}',
      source: 'local',
      title: item.name,
      cover: _library.thumbFor(item),
      episodes: 1,
    );
    final detail = DramaDetail(drama, [
      Episode({
        'id': 'local:0',
        'title': item.name,
        'currentEpisode': 1,
      }, 1),
    ]);
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(
          detail: detail,
          initialIndex: 0,
          repository: LocalFileRepository(
            widget.repository,
            widget.store,
            item.path,
          ),
          store: widget.store,
          localOnly: true,
          allowOnlineFallback: false,
        ),
      ),
    );
  }

  Future<void> _rescan() async {
    final granted = await _library.ensurePermission();
    if (!mounted) return;
    if (!granted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未获得视频权限，请到系统设置允许')),
      );
      return;
    }
    await _library.scan();
  }

  void _showSortSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final sort in LocalVideoSort.values)
              ListTile(
                leading: Icon(
                  sort == _sort
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: sort == _sort
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
                title: Text(sort.label),
                onTap: () {
                  setState(() => _sort = sort);
                  Navigator.of(sheet).pop();
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final items = _visible;
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(title: const Text('本地视频'), actions: _toolButtons()),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
          if (widget.embedded)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 8, 2),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '本地视频',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  ..._toolButtons(),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _search,
              onChanged: (value) => setState(() => _query = value),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索文件名或文件夹',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () {
                          _search.clear();
                          setState(() => _query = '');
                        },
                      ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(color: colors.outlineVariant),
                ),
              ),
            ),
          ),
          if (_folders.isNotEmpty)
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final folder in _folders)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: FilterChip(
                        label: Text(folder),
                        selected: _folder == folder,
                        onSelected: (selected) =>
                            setState(() => _folder = selected ? folder : ''),
                      ),
                    ),
                ],
              ),
            ),
          if (_library.scanning) const LinearProgressIndicator(minHeight: 2),
          if (_library.partialAccess) _banner(
            colors,
            icon: Icons.info_outline,
            text: '当前仅显示已授权的部分视频 · 去允许全部',
            action: '设置',
            onTap: _rescan,
          ),
          if (_library.error.isNotEmpty) _banner(
            colors,
            icon: Icons.error_outline,
            text: _library.error,
            action: '重试',
            onTap: _library.scan,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Text(
                  _library.status.isEmpty
                      ? '准备中'
                      : '${_library.status} · 显示 ${items.length}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                if (_folder.isNotEmpty || _query.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      _search.clear();
                      setState(() {
                        _query = '';
                        _folder = '';
                      });
                    },
                    child: const Text('清除筛选'),
                  ),
              ],
            ),
          ),
          Expanded(child: _body(items, colors)),
        ],
        ),
      ),
    );
  }

  List<Widget> _toolButtons() => [
    IconButton(
      tooltip: _grid ? '列表视图' : '网格视图',
      icon: Icon(_grid ? Icons.view_list_rounded : Icons.grid_view),
      onPressed: () => setState(() => _grid = !_grid),
    ),
    IconButton(
      tooltip: '排序',
      icon: const Icon(Icons.sort_rounded),
      onPressed: _showSortSheet,
    ),
    IconButton(
      tooltip: '重新扫描',
      icon: const Icon(Icons.refresh_rounded),
      onPressed: _library.scanning ? null : _rescan,
    ),
  ];

  List<String> get _folders {
    final list = _library.folders;
    return list.length <= 1 ? const [] : list;
  }

  Widget _banner(
    ColorScheme colors, {
    required IconData icon,
    required String text,
    required String action,
    required VoidCallback onTap,
  }) => Container(
    margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: colors.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(
      children: [
        Icon(icon, size: 18, color: colors.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: const TextStyle(fontSize: 12)),
        ),
        TextButton(onPressed: onTap, child: Text(action)),
      ],
    ),
  );

  Widget _body(List<LocalVideoItem> items, ColorScheme colors) {
    if (!_library.ready) {
      return const Center(child: CircularProgressIndicator());
    }
    if (items.isEmpty) {
      return _empty(colors);
    }
    if (_grid) {
      return GridView.builder(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 220,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: .78,
        ),
        itemCount: items.length,
        itemBuilder: (context, index) => _gridCard(items[index], colors),
      );
    }
    return ListView.separated(
      controller: _scroll,
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: items.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) => _listRow(items[index], colors),
    );
  }

  Widget _empty(ColorScheme colors) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.video_library_outlined, size: 48, color: colors.outline),
        const SizedBox(height: 12),
        Text(
          _library.granted ? '还没有扫描到本地视频' : '需要「照片和视频」权限',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Text(
            _library.granted
                ? '检查设备里是否有视频文件，或点重新扫描'
                : '授予权限后才能发现本设备所有视频',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _rescan,
          child: Text(_library.granted ? '重新扫描' : '授予权限'),
        ),
      ],
    ),
  );

  Widget _gridCard(LocalVideoItem item, ColorScheme colors) {
    _library.loadThumbnails([item]);
    final thumb = _library.thumbFor(item);
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => _play(item),
      onLongPress: () => _actions(item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(color: colors.surfaceContainerHighest),
                  if (thumb.isNotEmpty)
                    Image.file(
                      File(thumb),
                      fit: BoxFit.cover,
                      cacheWidth: 420,
                      errorBuilder: (_, _, _) => _placeholder(colors, item),
                    )
                  else
                    _placeholder(colors, item),
                  if (item.displayDuration.isNotEmpty)
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: .68),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          item.displayDuration,
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            item.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, height: 1.25),
          ),
        ],
      ),
    );
  }

  Widget _placeholder(ColorScheme colors, LocalVideoItem item) => Center(
    child: Icon(
      Icons.movie_outlined,
      size: 28,
      color: colors.outlineVariant,
    ),
  );

  Widget _listRow(LocalVideoItem item, ColorScheme colors) {
    _library.loadThumbnails([item]);
    final thumb = _library.thumbFor(item);
    return ListTile(
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          width: 64,
          height: 40,
          child: thumb.isNotEmpty
              ? Image.file(
                  File(thumb),
                  fit: BoxFit.cover,
                  cacheWidth: 160,
                  errorBuilder: (_, _, _) => _placeholder(colors, item),
                )
              : _placeholder(colors, item),
        ),
      ),
      title: Text(
        item.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 13),
      ),
      subtitle: Text(
        [
          if (item.displayDuration.isNotEmpty) item.displayDuration,
          if (item.displaySize.isNotEmpty) item.displaySize,
          if (item.folder.isNotEmpty) item.folder,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 11),
      ),
      trailing: const Icon(Icons.play_circle_outline, size: 22),
      onTap: () => _play(item),
      onLongPress: () => _actions(item),
    );
  }

  void _actions(LocalVideoItem item) {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.play_arrow_rounded),
              title: const Text('播放'),
              onTap: () {
                Navigator.of(sheet).pop();
                _play(item);
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('文件信息'),
              subtitle: Text(
                '${item.path}\n'
                '${item.displaySize} · ${item.displayDuration} · '
                '${item.width}x${item.height}',
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.playlist_remove_rounded),
              title: const Text('从列表移除'),
              onTap: () {
                Navigator.of(sheet).pop();
                _library.removeAt(item);
              },
            ),
          ],
        ),
      ),
    );
  }
}
