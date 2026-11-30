import 'dart:io';

/// 设备上的一个视频文件。元数据优先来自 MediaStore，缺失时由文件系统兜底。
class LocalVideoItem {
  const LocalVideoItem({
    this.id = 0,
    required this.path,
    required this.name,
    this.bucket = '',
    this.relPath = '',
    this.volume = '',
    this.mime = '',
    this.bytes = 0,
    this.mtime = 0,
    this.durationMs = 0,
    this.width = 0,
    this.height = 0,
    this.origin = 'store',
  });

  /// MediaStore 的行 id；0 表示来自文件系统补漏，没有索引 id。
  final int id;
  final String path;
  final String name;
  final String bucket;
  final String relPath;
  final String volume;
  final String mime;
  final int bytes;
  final int mtime;
  final int durationMs;
  final int width;
  final int height;

  /// store = MediaStore，fs = 文件系统补漏，manual = 用户手动添加。
  final String origin;

  bool get indexed => id > 0;
  bool get hasPath => path.isNotEmpty;
  Duration get duration => Duration(milliseconds: durationMs);
  DateTime get modified => DateTime.fromMillisecondsSinceEpoch(mtime);
  bool get exists => path.isNotEmpty && File(path).existsSync();

  /// 用于分组与筛选的目录名：优先相册名，其次相对路径首段，最后父目录名。
  String get folder {
    if (bucket.isNotEmpty) return bucket;
    if (relPath.isNotEmpty) {
      final parts = relPath.split('/').where((e) => e.isNotEmpty).toList();
      if (parts.isNotEmpty) return parts.first;
    }
    final index = path.lastIndexOf('/');
    if (index <= 0) return '';
    final parent = path.substring(0, index);
    final cut = parent.lastIndexOf('/');
    return cut < 0 ? parent : parent.substring(cut + 1);
  }

  String get extension {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  }

  String get displaySize {
    if (bytes <= 0) return '';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    final digits = value >= 100 || unit == 0 ? 0 : 1;
    return '${value.toStringAsFixed(digits)}${units[unit]}';
  }

  String get displayDuration {
    if (durationMs <= 0) return '';
    final total = durationMs ~/ 1000;
    final hours = total ~/ 3600;
    final minutes = (total % 3600) ~/ 60;
    final seconds = total % 60;
    final mm = minutes.toString().padLeft(hours > 0 ? 2 : 1, '0');
    final ss = seconds.toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
  }

  /// 列表稳定的 key：优先进索引 id，其次路径。
  String get key => indexed ? 'm$id' : 'p$path';

  static LocalVideoItem? fromCache(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['path'] as String? ?? '';
    final name = raw['name'] as String? ?? '';
    if (name.isEmpty) return null;
    return LocalVideoItem(
      id: (raw['id'] as num?)?.toInt() ?? 0,
      path: path,
      name: name,
      bucket: raw['bucket'] as String? ?? '',
      relPath: raw['relPath'] as String? ?? '',
      volume: raw['volume'] as String? ?? '',
      mime: raw['mime'] as String? ?? '',
      bytes: (raw['bytes'] as num?)?.toInt() ?? 0,
      mtime: (raw['mtime'] as num?)?.toInt() ?? 0,
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      width: (raw['width'] as num?)?.toInt() ?? 0,
      height: (raw['height'] as num?)?.toInt() ?? 0,
      origin: raw['origin'] as String? ?? 'store',
    );
  }

  Map<String, dynamic> toCache() => {
    'id': id,
    'path': path,
    'name': name,
    'bucket': bucket,
    'relPath': relPath,
    'volume': volume,
    'mime': mime,
    'bytes': bytes,
    'mtime': mtime,
    'durationMs': durationMs,
    'width': width,
    'height': height,
    'origin': origin,
  };

  static LocalVideoItem? fromChannel(Map<Object?, Object?> raw) {
    final path = raw['path'] as String? ?? '';
    final name = raw['name'] as String? ?? '';
    if (name.isEmpty) return null;
    return LocalVideoItem(
      id: (raw['id'] as num?)?.toInt() ?? 0,
      path: path,
      name: name,
      bucket: raw['bucket'] as String? ?? '',
      relPath: raw['relPath'] as String? ?? '',
      volume: raw['volume'] as String? ?? '',
      mime: raw['mime'] as String? ?? '',
      bytes: (raw['bytes'] as num?)?.toInt() ?? 0,
      mtime: (raw['mtime'] as num?)?.toInt() ?? 0,
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      width: (raw['width'] as num?)?.toInt() ?? 0,
      height: (raw['height'] as num?)?.toInt() ?? 0,
      origin: 'store',
    );
  }
}

enum LocalVideoSort { recent, name, size, duration }

extension LocalVideoSortLabel on LocalVideoSort {
  String get label => switch (this) {
    LocalVideoSort.recent => '最近添加',
    LocalVideoSort.name => '名称',
    LocalVideoSort.size => '大小',
    LocalVideoSort.duration => '时长',
  };
}

List<LocalVideoItem> sortLocalVideos(
  List<LocalVideoItem> items,
  LocalVideoSort sort,
) {
  final copy = List<LocalVideoItem>.from(items);
  copy.sort((a, b) => switch (sort) {
    LocalVideoSort.recent => b.mtime.compareTo(a.mtime),
    LocalVideoSort.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    LocalVideoSort.size => b.bytes.compareTo(a.bytes),
    LocalVideoSort.duration => b.durationMs.compareTo(a.durationMs),
  });
  return copy;
}

List<LocalVideoItem> filterLocalVideos(
  List<LocalVideoItem> items, {
  String query = '',
  String folder = '',
}) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty && folder.isEmpty) return items;
  return [
    for (final item in items)
      if ((folder.isEmpty || item.folder == folder) &&
          (needle.isEmpty ||
              item.name.toLowerCase().contains(needle) ||
              item.folder.toLowerCase().contains(needle)))
        item,
  ];
}
