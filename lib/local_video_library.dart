import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_video.dart';

/// 全设备视频索引：MediaStore 全量 → 本地快照秒出 → 缩略图按需。
class LocalVideoLibrary extends ChangeNotifier {
  LocalVideoLibrary({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('duanju/local_media');

  static const cacheKey = 'app.local_videos.v1';
  static const _thumbCacheLimit = 4000;

  static LocalVideoLibrary? current;

  final MethodChannel _channel;

  List<LocalVideoItem> _items = const [];
  final Set<String> _removed = <String>{};
  final Map<String, String> _thumbs = <String, String>{};
  final Set<String> _thumbPending = <String>{};
  bool _ready = false;
  bool _scanning = false;
  bool _granted = false;
  bool _partial = false;
  String _error = '';
  String _status = '';
  List<String> _volumes = const [];

  List<LocalVideoItem> get items => _items;
  bool get ready => _ready;
  bool get scanning => _scanning;
  bool get granted => _granted;
  bool get partialAccess => _partial;
  String get error => _error;
  String get status => _status;
  List<String> get volumes => _volumes;
  bool get empty => _ready && !_scanning && _items.isEmpty;

  String thumbFor(LocalVideoItem item) => _thumbs[item.key] ?? '';

  List<String> get folders {
    final seen = <String>{};
    for (final item in _items) {
      final folder = item.folder;
      if (folder.isNotEmpty) seen.add(folder);
    }
    final list = seen.toList()..sort();
    return list;
  }

  Future<void> initialize() async {
    if (_ready) return;
    current = this;
    await _restoreCache();
    _ready = true;
    notifyListeners();
    await scan();
  }

  Future<void> _restoreCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(cacheKey);
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw);
      if (list is! List) return;
      final restored = <LocalVideoItem>[];
      for (final row in list) {
        final item = LocalVideoItem.fromCache(row);
        if (item != null) restored.add(item);
      }
      if (restored.isNotEmpty) {
        _items = restored;
        _status = '已载入本地快照 ${restored.length} 个视频';
      }
    } catch (_) {}
  }

  Future<void> _saveCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        cacheKey,
        jsonEncode([for (final item in _items) item.toCache()]),
      );
    } catch (_) {}
  }

  Future<bool> ensurePermission() async {
    try {
      final state = _asMap(await _channel.invokeMethod<Object?>('permissions'));
      _granted = state['granted'] == true;
      _partial = state['partial'] == true;
      if (_granted) {
        notifyListeners();
        return true;
      }
      final result = _asMap(
        await _channel.invokeMethod<Object?>('requestPermission'),
      );
      _granted = result['granted'] == true;
      _partial = result['partial'] == true;
      notifyListeners();
      return _granted;
    } catch (error) {
      _error = '无法请求视频权限：$error';
      notifyListeners();
      return false;
    }
  }

  Future<void> scan() async {
    if (_scanning) return;
    _scanning = true;
    _error = '';
    notifyListeners();
    try {
      if (!_granted) {
        await ensurePermission();
      }
      if (!_granted) {
        _scanning = false;
        _error = '需要「照片和视频」权限才能扫描本设备视频';
        notifyListeners();
        return;
      }
      final started = DateTime.now();
      final payload = _asMap(
        await _channel.invokeMethod<Object?>('queryVideos'),
      );
      final rows = payload['items'];
      final items = <LocalVideoItem>[];
      if (rows is List) {
        for (final row in rows) {
          if (row is Map) {
            final item = LocalVideoItem.fromChannel(row);
            if (item != null && !_removed.contains(item.path)) items.add(item);
          }
        }
      }
      _partial = payload['partialAccess'] == true;
      final volumes = payload['volumes'];
      if (volumes is List) {
        _volumes = [
          for (final value in volumes)
            if (value is String && value.isNotEmpty) value,
        ];
      }
      final elapsed = DateTime.now().difference(started).inMilliseconds;
      _items = items;
      _status = items.isEmpty
          ? '没有找到视频文件'
          : '已发现 ${items.length} 个视频 · ${elapsed}ms';
      if (payload['error'] is String) _error = payload['error'] as String;
      if (items.isNotEmpty) {
        unawaited(_saveCache());
      }
    } catch (error) {
      _error = '扫描失败：$error';
    } finally {
      _scanning = false;
      notifyListeners();
    }
  }

  /// 可见项优先：滚动时按需请求缩略图，失败不重试。
  Future<void> loadThumbnails(Iterable<LocalVideoItem> visible) async {
    for (final item in visible) {
      if (item.id <= 0) continue;
      if (_thumbs.containsKey(item.key) || _thumbPending.contains(item.key)) {
        continue;
      }
      _thumbPending.add(item.key);
      unawaited(_loadThumb(item));
    }
  }

  Future<void> _loadThumb(LocalVideoItem item) async {
    try {
      final cached = await _thumbFile(item);
      if (cached != null) {
        _thumbs[item.key] = cached;
        _thumbPending.remove(item.key);
        notifyListeners();
        return;
      }
      final bytes = await _channel.invokeMethod<Uint8List>('thumbnail', {
        'id': item.id,
        'size': 320,
      });
      if (bytes != null && bytes.isNotEmpty) {
        final file = await _thumbFile(item, create: true);
        if (file != null) {
          await File(file).writeAsBytes(bytes, flush: false);
          _thumbs[item.key] = file;
        }
      }
    } catch (_) {
    } finally {
      _thumbPending.remove(item.key);
      notifyListeners();
    }
  }

  Future<String?> _thumbFile(LocalVideoItem item, {bool create = false}) async {
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory('${base.path}/local_video_thumbs');
      if (!await dir.exists()) {
        if (!create) return null;
        await dir.create(recursive: true);
      }
      final file = File('${dir.path}/${item.key.replaceAll('/', '_')}.jpg');
      if (await file.exists()) {
        if (create) return file.path;
        final length = await file.length();
        return length > 0 ? file.path : null;
      }
      return create ? file.path : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> removeAt(LocalVideoItem item) async {
    _removed.add(item.path);
    _items = [for (final entry in _items) if (entry.path != item.path) entry];
    notifyListeners();
    await _saveCache();
  }

  Future<void> clearThumbnailCache() async {
    _thumbs.clear();
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory('${base.path}/local_video_thumbs');
      if (await dir.exists()) {
        var count = 0;
        await for (final entity in dir.list()) {
          if (entity is! File) continue;
          await entity.delete();
          if (++count >= _thumbCacheLimit) break;
        }
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> clear() async {
    _items = const [];
    _removed.clear();
    _thumbs.clear();
    _status = '';
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(cacheKey);
    } catch (_) {}
    notifyListeners();
  }
}

Map<Object?, Object?> _asMap(Object? raw) =>
    raw is Map ? raw : const <Object?, Object?>{};

void unawaited(Future<void> future) {
  future.catchError((Object _) {});
}
