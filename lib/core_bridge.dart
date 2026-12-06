import 'dart:async';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'models.dart';
import 'source_module.dart';
import 'danmaku_models.dart';
import 'background_downloads.dart';
import 'local_store.dart';
import 'source_status.dart';
import 'ranking_models.dart';
import 'cover_decoder.dart';
import 'catalog_updates.dart';
import 'download_collections.dart';
import 'resource_settings.dart';

typedef _NativeRequest = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _DartRequest = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _NativeFree = Void Function(Pointer<Utf8>);
typedef _DartFree = void Function(Pointer<Utf8>);

String _nativeRequest(String body) {
  final DynamicLibrary library;
  if (Platform.isAndroid) {
    library = DynamicLibrary.open('libduanju_core.so');
  } else if (Platform.isWindows) {
    library = DynamicLibrary.open(
      path.join(path.dirname(Platform.resolvedExecutable), 'duanju_core.dll'),
    );
  } else if (Platform.isIOS) {
    library = DynamicLibrary.process();
  } else {
    throw UnsupportedError('当前首版支持 Android 手机和 Windows 电脑');
  }
  final request = library.lookupFunction<_NativeRequest, _DartRequest>(
    'DuanjuRequest',
  );
  final free = library.lookupFunction<_NativeFree, _DartFree>('DuanjuFree');
  final input = body.toNativeUtf8();
  Pointer<Utf8> output = nullptr;
  try {
    output = request(input);
    if (output == nullptr) {
      throw StateError('本地核心没有返回结果');
    }
    return output.toDartString();
  } finally {
    malloc.free(input);
    if (output != nullptr) {
      free(output);
    }
  }
}

/// 一个常驻 worker：isolate 句柄留着，超时才能真的杀掉它。
class _Worker {
  const _Worker(this.isolate, this.port);
  final Isolate isolate;
  final SendPort port;
}

/// 常驻 isolate 工作池。
///
/// Isolate.run 每次调用都要 spawn + 重新 lookup 动态库符号，低频无感，
/// 高频轮询（每 2 秒一轮、每轮多源）时会把主线程切成碎片。这里复用
/// Xanerix 的池化思路：最多 8 个 worker 常驻，调用完归还；超时或出错的
/// worker 直接丢弃，下次重新 spawn，避免脏状态串到下一次请求。
abstract final class _NativeWorkers {
  static const int _maxIdle = 8;
  static final List<_Worker> _idle = <_Worker>[];
  // 管理类动作（modules / 安装 / 卸载）不能被数据拉取堵住：慢源一次
  // 请求就能占满共享池，冷启动的模块注册会排在后面直到超时。
  static final List<_Worker> _adminIdle = <_Worker>[];

  static Future<String> request(
    String body, {
    required Duration timeout,
    bool dedicated = false,
  }) async {
    final pool = dedicated ? _adminIdle : _idle;
    final worker = pool.isNotEmpty ? pool.removeLast() : await _spawn();
    final reply = ReceivePort();
    var reusable = false;
    try {
      worker.port.send((body, reply.sendPort));
      final result = await reply.first.timeout(timeout)
          as ({String? value, Object? error, StackTrace? stack});
      reusable = true; // 得到应答说明 worker 已空闲，可以复用。
      if (result.error != null) {
        Error.throwWithStackTrace(result.error!, result.stack ?? StackTrace.empty);
      }
      return result.value!;
    } finally {
      reply.close();
      // 超时/异常时丢弃该 worker：任务仍可能在那边跑，归还会让后续请求
      // 排队到它后面，反而放大一次超时的代价。
      //
      // 丢弃必须真的杀掉 isolate。只从池里移除不 kill 的话，每次超时都会
      // 留下一个还在跑 Go 请求的 isolate，慢源连着超时几次就攒下一堆，
      // 之后 spawn 越来越慢直到彻底起不来——表现出来就是管理页一直转圈。
      if (reusable) {
        if (pool.length < _maxIdle) pool.add(worker);
      } else {
        // 不能用 immediate：核心调用是同步 CGO，isolate 正卡在调用里，
        // 立刻杀掉会让 Go 侧线程在调用中途消失，之后所有核心请求永久
        // 超时（表现就是导入一次模块后列表再也读不出来）。
        // beforeNextEvent 会等当前调用返回后再回收。
        worker.isolate.kill(priority: Isolate.beforeNextEvent);
      }
    }
  }

  static Future<_Worker> _spawn() async {
    final ready = ReceivePort();
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(_serve, ready.sendPort);
      final port = await ready.first.timeout(const Duration(seconds: 10)) as SendPort;
      return _Worker(isolate, port);
    } catch (_) {
      isolate?.kill(priority: Isolate.immediate);
      rethrow;
    } finally {
      ready.close();
    }
  }

  static void _serve(SendPort ready) {
    final requests = ReceivePort();
    ready.send(requests.sendPort);
    requests.listen((message) {
      if (message == null) return requests.close();
      final (String body, SendPort reply) = message as (String, SendPort);
      try {
        reply.send((
          value: _nativeRequest(body),
          error: null,
          stack: null,
        ));
      } catch (error, stack) {
        try {
          reply.send((value: null, error: error, stack: stack));
        } catch (_) {
          // 调用方已经超时关闭端口，这里没有接收方，丢弃即可。
        }
      }
    });
  }
}

class AppFailure implements Exception {
  AppFailure(this.message, {this.code = ''});
  final String message;
  final String code;
  @override
  String toString() => message;
}

String _coverFailureText(String failure) {
  switch (failure) {
    case 'missing_cover':
      return '本站没有这张海报';
    case 'timeout':
      return '海报加载超时，稍后重试';
    case 'invalid_response':
      return '海报数据异常，稍后重试';
    case 'request':
      return '海报请求失败，稍后重试';
  }
  return '海报暂不可用';
}

abstract class AppRepository {
  Future<Map<String, dynamic>> lan(
    String command,
    Map<String, dynamic> payload,
  ) async => throw AppFailure('当前环境不支持设备互联');
  Future<PlaybackPlan?> prepareHandoff(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => preload(drama, episode, quality: quality);
  Future<void> cancelHandoff() async {}
  Future<ResourceSettings> resourceSettings() async => const ResourceSettings();
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async => throw AppFailure('当前环境不支持资源设置');
  final catalogUpdates = CatalogUpdates();
  Future<void> cancelPreload() async {}
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) async => null;
  Future<void> cancelDanmaku() async {}
  Future<DanmakuPage> danmaku(
    PlaybackPlan plan, {
    required int startMs,
    required int durationMs,
  }) async => throw AppFailure('当前环境不支持弹幕');
  Future<void> cancelCatalog() async {}
  Future<void> warmCatalogs(List<String> sources) async {}
  Future<void> cancelSuggestions() async {}
  Future<void> cancelRecommendations() async {}
  Future<Drama?> supplementMetadata(Drama drama) async => null;
  Future<CatalogPage> recommendations(
    String genre, {
    bool more = false,
    bool force = false,
  }) async => throw AppFailure('当前环境不支持红果推荐');
  Future<List<RankingBoard>> rankingBoards() async => const [];
  Future<RankingPage> rankings(
    String board, {
    int page = 1,
    bool force = false,
  }) async => throw AppFailure('当前环境不支持榜单');
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async => const [CatalogCategory.all];
  bool get supportsSourceManagement => false;

  /// 运行时注入自定义站源配置（全量替换）。返回生效的源数量。
  Future<int> registerCustomSources(List<Map<String, dynamic>> sources) async => 0;
  /// 读取当前已注入的自定义站源配置。
  Future<List<Map<String, dynamic>>> listCustomSources() async => const [];

  Future<SourceStatus> sourceStatus(String source) async =>
      SourceStatus.fromJson({'source': source});
  /// 一次取全部站源状态，替代 N 次串行 IPC。
  Future<Map<String, SourceStatus>> sourceStatuses(List<String> sources) async =>
      const <String, SourceStatus>{};
  Future<SourceStatus> startSourceJob(
    String source,
    String operation, {
    Drama? drama,
  }) async => throw AppFailure('当前环境不支持站源管理');
  Future<SourceStatus> cancelSourceJob(String source) async =>
      throw AppFailure('当前环境不支持站源管理');
  Future<List<String>> suggestions(String query) async => const [];
  Future<Map<String, dynamic>> storage() async => {};
  Future<String> downloadDirectory() async =>
      (await storage())['directory'] as String? ?? '';
  Future<void> moveDownloads(String directory) async =>
      throw AppFailure('当前环境不支持迁移');
  Future<int> workLease(String id, String command) async => 0;
  bool get supportsDownloads => false;
  Future<List<DownloadJob>> downloads() async => [];
  Future<int> enqueueDownloads(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async => throw AppFailure('当前环境不支持下载');
  Future<void> controlDownloads(String command, {String id = ''}) async {}
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids, {
    Map<String, String> expectedVersions = const {},
  }) async {
    if (expectedVersions.isNotEmpty) throw AppFailure('当前环境不支持校验后清理原分集');
    final completed = <String>[], failures = <String, String>{};
    for (final id in ids.toSet()) {
      try {
        await controlDownloads(command, id: id);
        completed.add(id);
      } catch (error) {
        failures[id] = error.toString();
      }
    }
    return DownloadBatchResult(completed: completed, failures: failures);
  }

  Future<int> updateDownloadCollection(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) => enqueueDownloads(detail, episodes, quality: quality);
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async =>
      null;
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => resolve(drama, episode, quality: quality);
  Future<void> initialize();
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
  });
  Future<CatalogPage> cached(String source, {String category = ''});
  /// 一次取多个站源的目录缓存，供首屏单 IPC 读取。
  Future<Map<String, CatalogPage>> cachedMany(List<String> sources) async =>
      const <String, CatalogPage>{};
  Future<String> cover(Drama drama, {bool force = false});
  Future<DramaDetail> detail(Drama drama);
  Future<Map<String, dynamic>> crossSource(
    Drama drama, {
    bool cachedOnly = false,
  }) async => throw AppFailure('当前环境不支持同名换源');
  Future<AggregatePage> aggregateCatalog({
    List<String> sources = const [],
    int page = 1,
    String kind = '',
    String query = '',
    bool adultView = false,
    String groupId = '',
    bool refine = false,
    bool sourcesTagged = false,
  }) async => throw AppFailure('当前环境不支持站源整合');
  Future<AggregatePage> aggregateCached({
    List<String> sources = const [],
    String kind = '',
    bool adultView = false,
    bool sourcesTagged = false,
  }) async => throw AppFailure('当前环境不支持站源整合');
  Future<List<AggregatedDrama>> aggregateSources(
    AggregatedDrama item, {
    List<String> sources = const [],
    bool adultView = false,
  }) async => throw AppFailure('当前环境不支持站源整合');
  /// 远程剧集快照：只读远端索引，不下载站源文件。
  Future<Map<String, dynamic>> catalogSnapshotInfo() async =>
      throw AppFailure('当前环境不支持剧集快照');
  /// 按启用站源同步快照到本机剧库缓存。
  Future<bool> syncCatalogSnapshot(List<String> sources) async =>
      throw AppFailure('当前环境不支持剧集快照');
  Future<List<SourceModule>> modules() async => const [];
  Future<SourceModule> installModule(String path) async =>
      throw AppFailure('当前环境不支持站源模块');
  Future<SourceModule> installFromRegistry(
    String url,
    String moduleId, {
    bool includeAdult = false,
  }) async => throw AppFailure('当前环境不支持从清单安装');
  Future<RegistryFetch> fetchRegistry(String url) async =>
      throw AppFailure('当前环境不支持读取清单');
  Future<void> removeModule(String id) async =>
      throw AppFailure('当前环境不支持站源模块');
  Future<PlaybackPlan> resolve(Drama drama, Episode episode, {int quality = 0});
  Future<PlaybackPlan> fallback(PlaybackPlan current);
  Future<void> cancelPlayback();
  Future<void> release(String session);
}

class NativeRepository extends AppRepository {
  static final _coverDecoder = CoverDecoder();
  NativeRepository({this.background = false});
  final bool background;
  LocalStore? access;
  final _readOwner = DateTime.now().microsecondsSinceEpoch.toString();
  int _readSequence = 0;
  final _activeReads = <String, int>{};

  @override
  Future<Map<String, dynamic>> lan(
    String command,
    Map<String, dynamic> payload,
  ) => _call({'action': 'lan', 'command': command, 'lan': payload});

  @override
  Future<PlaybackPlan?> prepareHandoff(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    final data = await _read('handoff', {
      'action': 'prepareHandoff',
      'drama': drama.toJson(),
      'chapter': episode.raw,
      'index': episode.number,
      'quality': quality,
      'force': access != null && !access!.canDownload,
    });
    return PlaybackPlan.fromJson(data);
  }

  @override
  Future<void> cancelHandoff() => _cancelReads('handoff');

  void _adminPermission() {
    if (access != null && (access!.locked || !access!.profile.admin)) {
      throw AppFailure('仅管理员可修改本机资源设置');
    }
  }

  @override
  Future<ResourceSettings> resourceSettings() async {
    _adminPermission();
    return ResourceSettings.fromJson(
      await _call({'action': 'resourceSettings'}),
    );
  }

  @override
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async {
    _adminPermission();
    return ResourceSettings.fromJson(
      await _call({
        'action': 'saveResourceSettings',
        'settings': settings.toJson(),
      }),
    );
  }

  Future<Map<String, dynamic>> _read(
    String scope,
    Map<String, dynamic> input,
  ) async {
    final sequence = ++_readSequence;
    _activeReads[scope] = sequence;
    try {
      return await _call({
        ...input,
        'session': '$_readOwner:$scope',
        'sequence': sequence,
      });
    } finally {
      if (_activeReads[scope] == sequence) _activeReads.remove(scope);
    }
  }

  Future<void> _cancelReads(String prefix) async {
    final reads = _activeReads.entries
        .where((entry) => entry.key.startsWith(prefix))
        .toList();
    await Future.wait(
      reads.map((entry) async {
        try {
          await _call({
            'action': 'cancelRead',
            'session': '$_readOwner:${entry.key}',
            'sequence': entry.value,
          });
        } catch (_) {}
      }),
    );
  }

  @override
  Future<void> cancelDanmaku() => _cancelReads('danmaku');

  @override
  Future<void> cancelPreload() => _cancelReads('preload');

  @override
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) async => PlaybackPlan.fromJson(
    await _read('preload', {
      'action': 'preload',
      'drama': drama.toJson(),
      'chapter': episode.raw,
      'index': episode.number,
      'quality': quality,
      'force': online || access?.canDownload == false,
    }),
  );

  @override
  Future<DanmakuPage> danmaku(
    PlaybackPlan plan, {
    required int startMs,
    required int durationMs,
  }) async {
    _authorize('hongguo');
    if (plan.local || plan.session.isEmpty || plan.danmakuId.isEmpty) {
      throw AppFailure('本集暂不支持弹幕');
    }
    return DanmakuPage.fromJson(
      await _read('danmaku', {
        'action': 'danmaku',
        'playbackSession': plan.session,
        'startMs': startMs,
        'durationMs': durationMs,
      }),
      episodeId: plan.danmakuId,
      startMs: startMs,
      durationMs: durationMs,
    );
  }

  @override
  Future<void> cancelCatalog() => _cancelReads('catalog-');

  @override
  Future<void> warmCatalogs(List<String> sources) async {
    if (sources.isEmpty) return;
    try {
      await _call({'action': 'warmCatalogs', 'sources': sources});
    } catch (_) {}
  }

  @override
  Future<void> cancelSuggestions() => _cancelReads('suggestions');
  @override
  Future<void> cancelRecommendations() => _cancelReads('recommendations-');

  @override
  Future<CatalogPage> recommendations(
    String genre, {
    bool more = false,
    bool force = false,
  }) async {
    _authorize('hongguo');
    return CatalogPage.fromJson(
      await _read('recommendations-$genre', {
        'action': 'recommendations',
        'category': genre,
        'command': more ? 'more' : '',
        'force': force,
      }),
    );
  }

  @override
  Future<Drama?> supplementMetadata(Drama drama) async {
    if (!(drama.source == 'hongguo' && drama.onlineDate.isEmpty ||
        drama.source == 'huangdou' &&
            (drama.heat.isEmpty || drama.vipStatus == null))) {
      return null;
    }
    final result = await _read('metadata', {
      'action': 'metadata',
      'drama': drama.toJson(),
    });
    return Drama.fromJson(Map<String, dynamic>.from(result['drama'] as Map));
  }

  @override
  bool get supportsSourceManagement => true;

  @override
  Future<List<RankingBoard>> rankingBoards() async {
    final result = await _call({'action': 'rankingBoards'});
    return [
          for (final row in result['items'] as List? ?? [])
            RankingBoard.fromJson(Map<String, dynamic>.from(row as Map)),
        ]
        .where(
          (board) =>
              SourceSite.isAvailable(board.source) &&
              (access?.allowsSource(board.source) ?? true),
        )
        .toList();
  }

  @override
  Future<RankingPage> rankings(
    String board, {
    int page = 1,
    bool force = false,
  }) async => RankingPage.fromJson(
    await _call({
      'action': 'rankings',
      'board': board,
      'page': page,
      'force': force,
    }),
  );

  @override
  Future<int> registerCustomSources(List<Map<String, dynamic>> sources) async {
    final result = await _call({
      'action': 'registerCustomSources',
      'customSources': sources,
    });
    return (result['count'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<List<Map<String, dynamic>>> listCustomSources() async {
    final result = await _call({'action': 'listCustomSources'});
    final raw = result['sources'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  @override
  Future<SourceStatus> sourceStatus(String source) async =>
      SourceStatus.fromJson(
        await _call({'action': 'sourceStatus', 'source': source}),
      );

  @override
  Future<Map<String, SourceStatus>> sourceStatuses(List<String> sources) async {
    if (sources.isEmpty) return const <String, SourceStatus>{};
    final data = await _call({'action': 'sourceStatuses', 'sources': sources});
    final out = <String, SourceStatus>{};
    data.forEach((key, value) {
      if (value is Map) {
        out[key] = SourceStatus.fromJson(Map<String, dynamic>.from(value));
      }
    });
    return out;
  }

  @override
  Future<SourceStatus> startSourceJob(
    String source,
    String operation, {
    Drama? drama,
  }) async {
    _authorize(source);
    if (drama != null && drama.source != source) throw AppFailure('站源与剧集不匹配');
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure('用户已切换，请重新操作');
    return SourceStatus.fromJson(
      await _call({
        'action': 'sourceJob',
        'source': source,
        'command': operation,
        if (drama != null) 'drama': drama.toJson(),
      }),
    );
  }

  @override
  Future<SourceStatus> cancelSourceJob(String source) async =>
      SourceStatus.fromJson(
        await _call({'action': 'cancelSourceJob', 'source': source}),
      );

  void _authorize(String source, {bool download = false}) {
    if (!SourceSite.isAvailable(source)) {
      throw AppFailure('当前版本不包含此站源');
    }
    if (access == null) return;
    if (access!.locked ||
        !access!.allowsSource(source) ||
        download && !access!.canDownload) {
      throw AppFailure('当前用户没有此操作权限');
    }
  }

  void _downloadPermission() {
    if (access != null && (access!.locked || !access!.canDownload)) {
      throw AppFailure('当前用户仅支持在线观看');
    }
  }

  @override
  Future<List<String>> suggestions(String query) async {
    _authorize('hongguo');
    final result = await _read('suggestions', {
      'action': 'suggestions',
      'query': query,
    });
    return (result['items'] as List? ?? []).whereType<String>().toList();
  }

  @override
  Future<String> downloadDirectory() async {
    _downloadPermission();
    return (await _call({'action': 'downloadDirectory'}))['directory']
            as String? ??
        '';
  }

  @override
  Future<Map<String, dynamic>> storage() async {
    _downloadPermission();
    return _call({'action': 'storage'});
  }

  @override
  Future<void> moveDownloads(String directory) async {
    _downloadPermission();
    if (access != null && !access!.profile.admin) {
      throw AppFailure('仅管理员可更改下载目录');
    }
    await BackgroundDownloads.ensureStarted();
    await workLease('storage', 'start');
    try {
      await _call({'action': 'moveDownloads', 'directory': directory});
    } finally {
      await workLease('storage', 'end');
    }
  }

  @override
  Future<int> workLease(String id, String command) async => intValue(
    (await _call({
      'action': 'workLease',
      'jobId': id,
      'command': command,
    }))['count'],
  );
  int _playbackSequence = DateTime.now().microsecondsSinceEpoch;

  Future<Map<String, dynamic>> _call(Map<String, dynamic> input) async {
    try {
      final action = input['action'] as String;
      final unrestricted =
          {
            'initialize',
            'release',
            'cancelPlayback',
            'cancelRead',
            'updateSystemProxy',
            'modules',
            'installModule',
            'installFromRegistry',
            'removeModule',
          }.contains(action) ||
          action == 'workLease' && input['command'] == 'end' ||
          action == 'lan' &&
              {
                'stop',
                'respond',
                'cancel',
                'disconnect',
              }.contains(input['command']);
      final epoch = access?.profileEpoch;
      if (!unrestricted && access?.locked == true) throw AppFailure('请先解锁当前用户');
      if (action == 'rankings') {
        // 以内置映射为准；映射缺失时交给 Go 侧校验，不在这里拦成空源。
        final boardSource = RankingBoard.sourceForID(
          input['board'] as String? ?? '',
        );
        if (boardSource.isNotEmpty) _authorize(boardSource);
      }
      if (action == 'recommendations' ||
          action == 'cachedRecommendations' ||
          action == 'suggestions' ||
          action == 'danmaku') {
        _authorize('hongguo');
      }
      if ({
        'catalog',
        'cached',
        'categories',
        'sourceStatus',
        'sourceJob',
        'cancelSourceJob',
      }.contains(action)) {
        _authorize(input['source'] as String);
      }
      if (action == 'flushCatalog') {
        // 剧库落盘不涉及其它站源，直接放行。
      }
      if (action == 'sourceStatuses' || action == 'cachedMany') {
        for (final source in (input['sources'] as List? ?? const [])) {
          _authorize(source as String);
        }
      }
      if (action == 'warmCatalogs') {
        for (final source in (input['sources'] as List? ?? const [])) {
          _authorize(source as String);
        }
      }
      if ({
        'crossSource',
        'cover',
        'prepareCover',
        'detail',
        'metadata',
        'stream',
        'resolve',
        'preload',
        'prepareHandoff',
        'enqueueDownloads',
        'localPlayback',
      }.contains(action)) {
        _authorize(
          (input['drama'] as Map)['source'] as String,
          download: action == 'enqueueDownloads' || action == 'localPlayback',
        );
      }
      if (!unrestricted &&
          {
            'downloads',
            'controlDownloads',
            'controlDownloadBatch',
            'storage',
            'downloadDirectory',
            'moveDownloads',
            'workLease',
          }.contains(action)) {
        _downloadPermission();
      }
      if ((action == 'resolve' || action == 'stream') &&
          access != null &&
          !access!.canDownload) {
        input['force'] = true;
      }
      final body = jsonEncode(input);
      final encoded = await _NativeWorkers.request(
        body,
        dedicated: const {
          'modules',
          'installModule',
          'installFromRegistry',
          'removeModule',
        }.contains(action),
        timeout: Duration(
          seconds: action == 'moveDownloads'
              ? 620
              : action == 'crossSource' || action.startsWith('aggregate')
              ? 240
              : action == 'danmaku'
              ? 15
              : action == 'preload'
              ? 20
              : action == 'modules'
              ? 20
              : action == 'installModule' || action == 'removeModule'
              ? 30
              : action == 'installFromRegistry'
              ? 180
              : 70,
        ),
      );
      final response = jsonDecode(encoded) as Map<String, dynamic>;
      if (response['ok'] != true) {
        throw AppFailure(
          response['error'] as String? ?? '读取失败，请重试',
          code: response['code'] as String? ?? '',
        );
      }
      final data = response['data'];
      if (!unrestricted && epoch != access?.profileEpoch) {
        if (data is Map && data['session'] is String) {
          await release(data['session'] as String);
        }
        if (action == 'workLease' && input['command'] == 'start') {
          await workLease(input['jobId'] as String, 'end');
        }
        throw AppFailure('用户已切换，请重新操作');
      }
      return data is Map ? Map<String, dynamic>.from(data) : {};
    } on AppFailure {
      rethrow;
    } on TimeoutException {
      if (input['session'] is String &&
          input['sequence'] is int &&
          {
            'catalog',
            'categories',
            'suggestions',
            'recommendations',
            'metadata',
            'danmaku',
            'preload',
            'prepareHandoff',
          }.contains(input['action'])) {
        unawaited(
          _call({
            'action': 'cancelRead',
            'session': input['session'],
            'sequence': input['sequence'],
          }).catchError((Object _) => <String, dynamic>{}),
        );
      }
      throw AppFailure('站源响应超时，请重试');
    } catch (_) {
      throw AppFailure('本地核心加载失败，请使用完整安装包重新安装');
    }
  }

  @override
  Future<void> initialize() async {
    final directory = await getApplicationSupportDirectory();
    final build = await _call({
      'action': 'initialize',
      'directory': directory.path,
    });
    if (build['allSources'] != true) {
      throw AppFailure('应用与原生核心的站源版本不一致，请使用完整安装包重新安装');
    }
    if (!background) await BackgroundDownloads.prepare();
    if (!background) {
      SystemProxyMonitor.start((value) async {
        await _call({'action': 'updateSystemProxy', 'systemProxy': value});
      });
    }
  }

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async {
    final result = await _read('categories-$source', {
      'action': 'categories',
      'source': source,
      'force': force,
    });
    return [
      for (final row in result['items'] as List? ?? const [])
        CatalogCategory.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
  }) async => CatalogPage.fromJson(
    await _read('catalog-$source', {
      'action': 'catalog',
      'source': source,
      'page': page,
      'query': query,
      'category': category,
      'force': force,
    }),
  );
  @override
  Future<CatalogPage> cached(String source, {String category = ''}) async =>
      CatalogPage.fromJson(
        await _call({
          'action': 'cached',
          'source': source,
          'category': category,
        }),
      );
  @override
  /// 让 Go 侧立刻把防抖窗口里的剧库写到磁盘。
  Future<void> flushCatalog() async {
    await _call({'action': 'flushCatalog'});
  }

  Future<Map<String, CatalogPage>> cachedMany(List<String> sources) async {
    if (sources.isEmpty) return const <String, CatalogPage>{};
    final data = await _call({'action': 'cachedMany', 'sources': sources});
    final out = <String, CatalogPage>{};
    data.forEach((key, value) {
      if (value is Map) {
        out[key] = CatalogPage.fromJson(Map<String, dynamic>.from(value));
      }
    });
    return out;
  }

  @override
  Future<String> cover(Drama drama, {bool force = false}) async {
    final epoch = access?.profileEpoch;
    final result = await _call({
      'action': 'cover',
      'drama': drama.toJson(),
      'force': force,
    });
    final file = result['path'] as String? ?? '';
    if (file.isEmpty) {
      final failure = result['failure'] as String? ?? '';
      final message = result['message'] as String? ?? '';
      throw AppFailure(
        message.isNotEmpty ? message : _coverFailureText(failure),
        code: failure,
      );
    }
    if (result['heic'] != true) return file;
    final converted = await _coverDecoder.convert(
      file,
      () => _call({'action': 'prepareCover', 'drama': drama.toJson()}),
      force: force,
    );
    _authorize(drama.source);
    if (epoch != access?.profileEpoch) throw AppFailure('用户已切换，请重新操作');
    return converted;
  }

  @override
  Future<DramaDetail> detail(Drama drama) async => DramaDetail.fromJson(
    await _call({'action': 'detail', 'drama': drama.toJson()}),
  );
  @override
  Future<Map<String, dynamic>> crossSource(
    Drama drama, {
    bool cachedOnly = false,
  }) => _call({
    'action': 'crossSource',
    'cachedOnly': cachedOnly,
    'query': drama.title,
    'drama': drama.toJson(),
  });

  @override
  Future<AggregatePage> aggregateCatalog({
    List<String> sources = const [],
    int page = 1,
    String kind = '',
    String query = '',
    bool adultView = false,
    String groupId = '',
    bool refine = false,
    bool sourcesTagged = false,
  }) async {
    final data = await _call({
      'action': 'aggregate',
      'sources': sources,
      'page': page,
      'contentKind': kind,
      'query': query,
      'adultView': adultView,
      'groupId': groupId,
      'refine': refine,
      'sourcesTagged': sourcesTagged,
    });
    return AggregatePage.fromJson(data);
  }

  @override
  Future<AggregatePage> aggregateCached({
    List<String> sources = const [],
    String kind = '',
    bool adultView = false,
    bool sourcesTagged = false,
  }) async => AggregatePage.fromJson(
    await _call({
      'action': 'aggregate',
      'mode': 'instant',
      'sources': sources,
      'contentKind': kind,
      'adultView': adultView,
      'sourcesTagged': sourcesTagged,
    }),
  );

  @override
  Future<List<AggregatedDrama>> aggregateSources(
    AggregatedDrama item, {
    List<String> sources = const [],
    bool adultView = false,
  }) async {
    final data = await _call({
      'action': 'aggregate',
      'stage': 'sources',
      'sources': sources,
      'query': item.title,
      'aggregateKey': item.key,
      'adultView': adultView,
    });
    return [
      for (final row in data['items'] as List? ?? const [])
        AggregatedDrama.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<Map<String, dynamic>> catalogSnapshotInfo() async {
    final data = await _call({'action': 'catalogSnapshotInfo'});
    return Map<String, dynamic>.from(data as Map);
  }

  @override
  Future<bool> syncCatalogSnapshot(List<String> sources) async {
    final data = await _call({
      'action': 'syncCatalogSnapshot',
      'sources': sources,
    });
    return data == true;
  }

  @override
  Future<List<SourceModule>> modules() async {
    final data = await _call({'action': 'modules'});
    final items = data['items'] as List? ?? const [];
    return [
      for (final item in items)
        SourceModule.fromJson(Map<String, dynamic>.from(item as Map)),
    ];
  }

  @override
  Future<SourceModule> installModule(String path) async {
    final data = await _call({'action': 'installModule', 'modulePath': path});
    return SourceModule.fromJson(data);
  }

  /// 依次尝试候选地址：先用用户填的，失败再走镜像，返回真正连通的那个。
  @override
  Future<RegistryFetch> fetchRegistry(String url) async {
    final candidates = <String>[url, ...registryMirrors(url)];
    final failures = <String>[];
    for (final candidate in candidates) {
      final parsed = Uri.tryParse(candidate);
      if (parsed == null || parsed.scheme != 'https' || parsed.host.isEmpty) {
        failures.add('$candidate（不是 HTTPS 地址）');
        continue;
      }
      try {
        final response = await http
            .get(parsed)
            .timeout(const Duration(seconds: 20));
        if (response.statusCode != 200) {
          failures.add('$candidate（HTTP ${response.statusCode}）');
          continue;
        }
        final body = jsonDecode(response.body);
        final plugins = (body['plugins'] ?? body['modules'] ?? []) as List;
        return RegistryFetch(candidate, [
          for (final item in plugins)
            RegistryEntry.fromJson(Map<String, dynamic>.from(item as Map)),
        ]);
      } catch (error) {
        failures.add('$candidate（${_shortError(error)}）');
      }
    }
    throw AppFailure('清单地址都连不上：${failures.join('；')}');
  }

  static String _shortError(Object error) {
    final text = error.toString();
    if (text.contains('Connection reset')) return '连接被重置';
    if (text.contains('TimeoutException')) return '超时';
    if (text.contains('Failed host lookup')) return '域名解析失败';
    if (text.contains('Connection refused')) return '连接被拒绝';
    return text.length > 60 ? '${text.substring(0, 60)}…' : text;
  }

  @override
  Future<SourceModule> installFromRegistry(
    String url,
    String moduleId, {
    bool includeAdult = false,
  }) async {
    final data = await _call({
      'action': 'installFromRegistry',
      'registryUrl': url,
      'source': moduleId,
      'includeAdult': includeAdult,
    });
    return SourceModule.fromJson(data);
  }

  @override
  Future<void> removeModule(String id) async {
    await _call({'action': 'removeModule', 'source': id});
  }
  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async => PlaybackPlan.fromJson(
    await _call({
      'action': 'stream',
      'stage': 'resolve',
      'drama': drama.toJson(),
      'chapter': episode.raw,
      'index': episode.number,
      'quality': quality,
      'sequence': ++_playbackSequence,
    }),
  );
  @override
  Future<PlaybackPlan> fallback(PlaybackPlan current) async =>
      PlaybackPlan.fromJson(
        await _call({
          'action': 'stream',
          'stage': 'fallback',
          'session': current.session,
          'sequence': ++_playbackSequence,
        }),
      );
  @override
  Future<void> cancelPlayback() async {
    await _call({'action': 'cancelPlayback', 'sequence': ++_playbackSequence});
  }

  @override
  bool get supportsDownloads => access?.canDownload ?? true;

  @override
  Future<List<DownloadJob>> downloads() async {
    final result = await _call({'action': 'downloads'});
    return (result['jobs'] as List? ?? [])
        .whereType<Map>()
        .map((value) => DownloadJob.fromJson(Map<String, dynamic>.from(value)))
        .where(
          (job) =>
              SourceSite.isAvailable(job.drama.source) &&
              (access == null || access!.allowsSource(job.drama.source)),
        )
        .toList();
  }

  @override
  Future<int> enqueueDownloads(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async {
    _authorize(detail.drama.source, download: true);
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure('用户已切换，请重新操作');
    final result = await _call({
      'action': 'enqueueDownloads',
      'drama': detail.drama.toJson(),
      'quality': quality,
      'entries': episodes
          .map((episode) => {'chapter': episode.raw, 'index': episode.number})
          .toList(),
    });
    return intValue(result['added']);
  }

  @override
  Future<int> updateDownloadCollection(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async {
    _authorize(detail.drama.source, download: true);
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure('用户已切换，请重新操作');
    final result = await _call({
      'action': 'enqueueDownloads',
      'force': true,
      'drama': detail.drama.toJson(),
      'quality': quality,
      'entries': episodes
          .map((episode) => {'chapter': episode.raw, 'index': episode.number})
          .toList(),
    });
    return intValue(result['added']);
  }

  @override
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids, {
    Map<String, String> expectedVersions = const {},
  }) async {
    _downloadPermission();
    final epoch = access?.profileEpoch;
    if (ids.isEmpty || ids.length > 500) throw AppFailure('每批请选择 1 至 500 个任务');
    final visible = (await downloads()).map((job) => job.id).toSet();
    if (ids.any((id) => !visible.contains(id))) {
      throw AppFailure('部分任务已删除或当前用户无权操作，请刷新');
    }
    if (command == 'resume') await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure('用户已切换，请重新操作');
    return DownloadBatchResult.fromJson(
      await _call({
        'action': 'controlDownloadBatch',
        'command': command,
        'jobIds': ids,
        if (expectedVersions.isNotEmpty) 'expectedVersions': expectedVersions,
      }),
    );
  }

  @override
  Future<void> controlDownloads(String command, {String id = ''}) async {
    _downloadPermission();
    if (command == 'resume' || command == 'resumeAll') {
      await BackgroundDownloads.ensureStarted();
    }
    if (access != null && !access!.profile.admin) {
      final visible = await downloads();
      if (command == 'pauseAll' || command == 'resumeAll') {
        for (final job in visible.where(
          (job) => command == 'pauseAll' ? job.active : job.resumable,
        )) {
          await _call({
            'action': 'controlDownloads',
            'command': command == 'pauseAll' ? 'pause' : 'resume',
            'jobId': job.id,
          });
        }
        return;
      }
      if (!visible.any((job) => job.id == id)) {
        throw AppFailure('当前用户没有此下载任务权限');
      }
    }
    await _call({
      'action': 'controlDownloads',
      'command': command,
      'jobId': id,
    });
  }

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    final result = await _call({
      'action': 'localPlayback',
      'drama': drama.toJson(),
      'index': episode.number,
    });
    if ((result['url'] as String? ?? '').isEmpty) return null;
    return PlaybackPlan.fromJson(result);
  }

  @override
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async => PlaybackPlan.fromJson(
    await _call({
      'action': 'stream',
      'stage': 'resolve',
      'drama': drama.toJson(),
      'chapter': episode.raw,
      'index': episode.number,
      'quality': quality,
      'force': true,
      'sequence': ++_playbackSequence,
    }),
  );

  @override
  Future<void> release(String session) async {
    if (session.isEmpty) {
      return;
    }
    try {
      await _call({'action': 'release', 'session': session});
    } catch (_) {}
  }
}
