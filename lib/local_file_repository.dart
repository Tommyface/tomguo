import 'dart:io';

import 'core_bridge.dart';
import 'local_store.dart';
import 'models.dart';

/// 把任意本地视频文件包装成只读站源，让 PlayerScreen 原样复用。
class LocalFileRepository extends AppRepository {
  LocalFileRepository(this.parent, this.store, this.path);

  final AppRepository parent;
  final LocalStore store;
  final String path;

  Future<PlaybackPlan> _plan() async {
    final file = File(path);
    if (!await file.exists()) {
      throw AppFailure('文件已不存在，可能被移动或删除', code: 'local_media');
    }
    final length = await file.length();
    if (length <= 0) {
      throw AppFailure('文件内容为空，无法播放', code: 'local_media');
    }
    return PlaybackPlan(url: path, local: true);
  }

  @override
  Future<void> initialize() async {}

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    bool force = false,
  }) => parent.catalog(
    source,
    page: page,
    query: query,
    category: category,
    force: force,
  );

  @override
  Future<CatalogPage> cached(String source, {String category = ''}) =>
      parent.cached(source, category: category);

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) => parent.categories(source, force: force);

  @override
  Future<String> cover(Drama drama, {bool force = false}) =>
      parent.cover(drama, force: force);

  @override
  Future<DramaDetail> detail(Drama drama) => parent.detail(drama);

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => _plan();

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) => _plan();

  @override
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => throw AppFailure('本地视频不提供在线播放');

  @override
  Future<PlaybackPlan> fallback(PlaybackPlan current) => _plan();

  @override
  Future<void> cancelPlayback() async {}

  @override
  Future<void> release(String session) async {}
}
