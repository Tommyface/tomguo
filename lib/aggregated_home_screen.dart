import 'dart:async';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'detail_screen.dart';
import 'dramax_card.dart';
import 'local_store.dart';
import 'models.dart';

/// 聚合视图的共享状态：由宿主页面持有，喂给顶栏按钮与内容区。
///
/// 只存本页视图状态（普通/成人、当前类型），不落盘、不带解锁语义；
/// 杀掉 App 重进就回到普通视图。
/// 聚合视图里「什么变了」。
enum AggregateChange { kind, view, sources }

class AggregateController extends ChangeNotifier {
  AggregateController({bool adultView = false, String kind = ContentKind.all})
    : _adultView = adultView,
      _kind = kind;

  bool _adultView;
  String _kind;
  /// 最近一次变更的类型。视图切换与数据范围变化要用不同策略处理：
  /// 前者只重排已有数据，后者才需要重新取数据。
  AggregateChange _lastChange = AggregateChange.sources;
  /// 用户勾选进入聚合的站源；空集合表示"全部按当前视图分类"。
  Set<String> _selectedSources = <String>{};

  bool get adultView => _adultView;
  String get kind => _kind;
  Set<String> get selectedSources => Set.unmodifiable(_selectedSources);
  AggregateChange get lastChange => _lastChange;

  void setSelectedSources(Iterable<String> ids) {
    _selectedSources = ids.toSet();
    _lastChange = AggregateChange.sources;
    notifyListeners();
  }

  void setKind(String value) {
    if (_kind == value) return;
    _kind = value;
    _lastChange = AggregateChange.kind;
    notifyListeners();
  }

  void toggleView() {
    _adultView = !_adultView;
    _lastChange = AggregateChange.view;
    notifyListeners();
  }
}

/// 可嵌入的聚合内容区：类型 Tab + 作品网格。
///
/// 不自带 Scaffold，供首页「发现」标签页直接使用，保留底部导航；
/// 切换按钮由宿主放在顶栏（见 [AggregateController]）。
class AggregatedHomeView extends StatefulWidget {
  const AggregatedHomeView({
    super.key,
    required this.repository,
    required this.store,
    required this.controller,
    this.sources = const [],
    this.catalogRevision = 0,
    this.query = '',
  });

  final AppRepository repository;
  final LocalStore store;
  final AggregateController controller;
  final List<SourceSite> sources;

  /// 非空时按关键词跨源搜索，结果直接铺在同一视图里，不切换界面。
  final String query;

  /// 剧库更新计数：外部「更新剧库」完成后 +1，这里先用新缓存重铺一遍。
  final int catalogRevision;

  @override
  State<AggregatedHomeView> createState() => _AggregatedHomeViewState();
}

class _AggregatedHomeViewState extends State<AggregatedHomeView> {
  final _scroll = ScrollController();
  bool _loading = true;
  bool _inFlight = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  int _page = 1;
  String _error = '';
  String _warning = '';
  List<AggregatedDrama> _items = const [];
  Set<String> _adultSources = const {};
  String _groupId = '';
  int _loadSeq = 0;
  /// 最近一次真正联网聚合的时间，用来给视图切换做节流。
  DateTime _lastNetworkAt = DateTime.fromMillisecondsSinceEpoch(0);
  (String, List<String>)? _sourceIdsCache;

  AggregateController get _ctl => widget.controller;

  @override
  void initState() {
    super.initState();
    _ctl.addListener(_onControllerChanged);
    widget.store.addListener(_onStoreChanged);
    _bootstrap();
  }

  @override
  void dispose() {
    _ctl.removeListener(_onControllerChanged);
    widget.store.removeListener(_onStoreChanged);
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant AggregatedHomeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.catalogRevision != widget.catalogRevision) {
      unawaited(_reloadFromCache());
    }
    if (oldWidget.query != widget.query) {
      _items = const [];
      _groupId = '';
      _page = 1;
      _hasMore = false;
      _error = '';
      unawaited(_load());
    }
  }

  /// 剧库刚更新完：先用缓存重铺（瞬时），再后台拉新数据。
  Future<void> _reloadFromCache() async {
    final seq = ++_loadSeq;
    final cachedItems = await _cachedItems();
    if (!mounted || seq != _loadSeq) return;
    if (cachedItems.isNotEmpty) {
      setState(() => _items = cachedItems);
    }
    if (mounted && seq == _loadSeq) await _load();
  }

  /// 站源分类标签变化后，成人/普通视图的源集合要跟着变。
  void _onStoreChanged() {
    final next = {
      for (final source in widget.sources)
        if (widget.store.sourceTaggedAdult(source.id)) source.id,
    };
    if (next.length == _adultSources.length && next.containsAll(_adultSources)) {
      return;
    }
    _adultSources = next;
    _groupId = '';
    // 同样不清屏：站源打标变化后用缓存重排，再视情况联网。
    unawaited(_refreshFromCache(change: AggregateChange.sources));
  }

  void _onControllerChanged() {
    final change = _ctl.lastChange;
    _groupId = '';
    if (change == AggregateChange.sources) {
      // 勾选站源必须真正换一批数据：缓存重排会留下上一批条目，
      // 用户会看到「只选了 A，列表里却是 B 的剧」。
      setState(() {
        _items = const [];
        _page = 1;
        _hasMore = false;
        _warning = '';
        _error = '';
      });
      unawaited(_load());
      return;
    }
    unawaited(_refreshFromCache(change: change));
  }

  /// 缓存优先重排；必要时再联网。
  ///
  /// 之前的做法是任何控制器变更都 `_items = []` + 联网，切一次类型 Tab
  /// 就要等一轮网络。现在视图类变更（类型/普通成人）只重排已有数据。
  Future<void> _refreshFromCache({required AggregateChange change}) async {
    final seq = ++_loadSeq;
    final cached = await _cachedItems();
    if (!mounted || seq != _loadSeq) return;
    if (cached.isNotEmpty) {
      setState(() => _items = cached);
    }
    final stale =
        DateTime.now().difference(_lastNetworkAt) > const Duration(minutes: 2);
    if (change == AggregateChange.sources || stale || cached.isEmpty) {
      if (mounted && seq == _loadSeq) await _load();
    }
  }

  /// 成人源标记由「站源管理」手动打标（LocalStore.sourceTags），
  /// 不再依赖模块 manifest，用户想怎么分就怎么分。
  Future<void> _loadAdultSources() async {
    _adultSources = {
      for (final source in widget.sources)
        if (widget.store.sourceTaggedAdult(source.id)) source.id,
    };
  }

  Future<void> _bootstrap() async {
    await _loadAdultSources();
    if (!mounted) return;
    await _load();
  }

  /// 当前参与聚合的站源。
  ///
  /// 这个列表每次 build、每次请求都要用，原来是个每次遍历全部站源 + 集合
  /// 判断的 getter。按「成人视图 / 选中集合 / 打标结果 / 站源列表」四项
  /// 做键缓存，键没变就直接返回上次结果。
  List<String> get _sourceIds {
    final wantAdult = _ctl.adultView;
    final selected = _ctl.selectedSources;
    final key =
        '${wantAdult}|${selected.join(',')}|${widget.sources.map((s) => s.id).join(',')}|'
        '${_adultSources.join(',')}|${widget.query.isNotEmpty}';
    final cached = _sourceIdsCache;
    if (cached != null && cached.$1 == key) return cached.$2;
    final ids = <String>[];
    final searching = widget.query.isNotEmpty;
    // 搜索态只把关键词发给声明了在线搜索的源；一个都没有时退回全集，
    // 让 Go 侧对没有 search 导出的源静默跳过，而不是把源列表清空。
    final searchable = searching
        ? widget.sources.where((source) => source.onlineSearch).length
        : 0;
    for (final source in widget.sources) {
      if (searching && searchable > 0 && !source.onlineSearch) continue;
      if (selected.isNotEmpty) {
        if (!selected.contains(source.id)) continue;
      } else if (_adultSources.contains(source.id) != wantAdult) {
        continue;
      }
      ids.add(source.id);
    }
    _sourceIdsCache = (key, ids);
    return ids;
  }

  /// 用 Go 侧各源已有目录缓存拼首帧，单次 IPC、不联网。
  Future<List<AggregatedDrama>> _cachedItems() async {
    // 本地缓存只按目录维度存，没有关键词维度；搜索态用它铺底会把整页目录
    // 当成搜索结果铺出来，用户看到的就是「搜了但列表没变」。
    if (widget.query.isNotEmpty) return const [];
    try {
      final page = await widget.repository.aggregateCached(
        sources: _sourceIds,
        kind: _ctl.kind,
        adultView: _ctl.adultView,
        sourcesTagged: true,
      );
      return page.items;
    } catch (_) {
      return const [];
    }
  }

  Future<void> _load({bool more = false}) async {
    if (more) {
      if (_loadingMore || !_hasMore) return;
    }
    _inFlight = true;
    final seq = ++_loadSeq;
    final page = more ? _page + 1 : 1;
    final groupId = more || _groupId.isNotEmpty
        ? _groupId
        : 'agg-${_sourceIds.join(',')}-${_ctl.kind}-${_ctl.adultView}-${widget.query}-$page';
    if (!more) _groupId = groupId;
    setState(() {
      if (more) {
        _loadingMore = true;
      } else {
        _loading = true;
        _error = '';
        _page = 1;
      }
    });
    if (!more && page == 1 && _items.isEmpty && widget.query.isEmpty) {
      final cachedItems = await _cachedItems();
      if (cachedItems.isNotEmpty && mounted && seq == _loadSeq) {
        setState(() => _items = cachedItems);
      }
    }
    try {
      _lastNetworkAt = DateTime.now();
      final result = await widget.repository.aggregateCatalog(
        sources: _sourceIds,
        page: page,
        kind: _ctl.kind,
        query: widget.query,
        adultView: _ctl.adultView,
        groupId: groupId,
        sourcesTagged: true,
      );
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _items = more ? [..._items, ...result.items] : result.items;
        _page = result.page;
        _hasMore = result.hasMore;
        _loading = false;
        _loadingMore = false;
        _warning = _warningText(result.failedSources);
      });
      if (result.partial && !more && mounted) {
        unawaited(_loadRefinement(groupId, seq));
      }
    } catch (error) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _error = error is AppFailure ? error.message : '$error';
        _loading = false;
        _loadingMore = false;
      });
    } finally {
      if (!more && seq == _loadSeq) _inFlight = false;
    }
  }

  /// 后台补拉剩余站源；同组聚合只替换当前结果，不重复分页。
  Future<void> _loadRefinement(String groupId, int seq) async {
    try {
      final result = await widget.repository.aggregateCatalog(
        sources: _sourceIds,
        page: 1,
        kind: _ctl.kind,
        query: widget.query,
        adultView: _ctl.adultView,
        groupId: groupId,
        refine: true,
        sourcesTagged: true,
      );
      if (!mounted || seq != _loadSeq || result.partial) return;
      setState(() {
        _items = result.items;
        _hasMore = result.hasMore;
        _warning = _warningText(result.failedSources);
      });
    } catch (_) {}
  }

  /// 聚合卡片的「主源」：可播放优先，其次集数最多。
  ///
  /// 需求是「点进详情页自动加载剧集最多的站源」。原来这里进的是一个
  /// 中介列表页，用户还得自己挑一行 —— 既多一次点击，也把每个源的
  /// 详情都拉了一遍才罢休。
  /// 失败源提示：列出源名而不是只报个数，方便直接判断是谁没响应。
  String _warningText(Map<String, String> failed) {
    if (failed.isEmpty) return '';
    final names = <String>[];
    failed.keys.forEach((id) {
      var label = id;
      for (final source in widget.sources) {
        if (source.id == id) {
          label = source.name;
          break;
        }
      }
      if (!names.contains(label)) names.add(label);
    });
    names.sort();
    if (names.length <= 2) return '${names.join('、')}本轮未响应';
    return '${names.take(2).join('、')} 等 ${names.length} 个站源本轮未响应';
  }

  AggregatedSource? _primarySource(AggregatedDrama item) {
    if (item.sources.isEmpty) return null;
    final sorted = [...item.sources]..sort((a, b) {
      if (a.playable != b.playable) return a.playable ? -1 : 1;
      if (a.episodes != b.episodes) return b.episodes.compareTo(a.episodes);
      if (a.vip != b.vip) return a.vip ? 1 : -1;
      return 0;
    });
    return sorted.first;
  }

  void _openItem(AggregatedDrama item) {
    final primary = _primarySource(item);
    if (primary == null) return;
    // 直接进主源详情；「切换源」作为详情页里的一个入口，不再挡在前面。
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DetailScreen(
          drama: primary.toDrama(item.title),
          repository: widget.repository,
          store: widget.store,
          switchSources: item.sources.length > 1 ? item.sources : const [],
          switchTitle: item.title,
          adultView: _ctl.adultView,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        SizedBox(
          height: 46,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            itemCount: ContentKind.labels.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (context, index) {
              final entry = ContentKind.labels.entries.elementAt(index);
              return ChoiceChip(
                key: ValueKey('aggregate-kind-${entry.key}'),
                label: Text(entry.value),
                selected: entry.key == _ctl.kind,
                onSelected: (_) => _ctl.setKind(entry.key),
              );
            },
          ),
        ),
        if (_loading && _items.isNotEmpty)
          const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: RefreshIndicator(onRefresh: () => _load(), child: _body(theme)),
        ),
      ],
    );
  }

  Widget _body(ThemeData theme) {
    // 有缓存卡就直接铺出来，加载指示放顶部细条，不再整屏转圈。
    if (_loading && _items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error.isNotEmpty && _items.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const SizedBox(height: 60),
          Text('聚合加载失败：$_error', textAlign: TextAlign.center),
          const SizedBox(height: 12),
          Center(
            child: FilledButton(
              onPressed: () => _load(),
              child: const Text('重试'),
            ),
          ),
        ],
      );
    }
    if (_items.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(24),
        children: [
          if (_warning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 40, bottom: 8),
              child: Text(
                _warning,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          SizedBox(height: _warning.isNotEmpty ? 12 : 60),
          Text(
            widget.query.isNotEmpty
                ? '没有找到与「${widget.query}」相关的作品，换个关键词试试。'
                : _ctl.adultView
                    ? '成人视图下暂无内容，检查成人站源是否已安装启用。'
                    : '当前分类下暂无内容，换一个分类或下拉刷新。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium,
          ),
        ],
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final padding = constraints.maxWidth >= 900 ? 24.0 : 14.0;
        return CustomScrollView(
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (_warning.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(padding, 8, padding, 0),
                  child: Text(
                    _warning,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(padding, 12, padding, 16),
              sliver: SliverGrid(
                gridDelegate: dramaXGridDelegate(
                  context,
                  constraints.maxWidth - 2 * padding,
                ),
                delegate: SliverChildBuilderDelegate((context, index) {
                  final item = _items[index];
                  if (item.sources.isEmpty) return const SizedBox.shrink();
                  return DramaXCard(
                    key: ValueKey('aggregate-card-${item.key}'),
                    drama: item.sources.first.toDrama(item.title),
                    repository: widget.repository,
                    onTap: () => _openItem(item),
                    sourceCount: item.sourceCount,
                    badge: ContentKind.labels[item.contentKind],
                  );
                },
                  childCount: _items.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 28),
                child: Center(
                  child: _loadingMore
                      ? const CircularProgressIndicator()
                      : _hasMore
                      ? OutlinedButton.icon(
                          onPressed: () => _load(more: true),
                          icon: const Icon(Icons.expand_more),
                          label: const Text('加载更多'),
                        )
                      : const SizedBox.shrink(),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 独立打开用的聚合页（自带 Scaffold 与顶栏「切换」按钮）。
class AggregatedHomeScreen extends StatefulWidget {
  const AggregatedHomeScreen({
    super.key,
    required this.repository,
    required this.store,
    this.sources = const [],
  });

  final AppRepository repository;
  final LocalStore store;
  final List<SourceSite> sources;

  @override
  State<AggregatedHomeScreen> createState() => _AggregatedHomeScreenState();
}

class _AggregatedHomeScreenState extends State<AggregatedHomeScreen> {
  final _controller = AggregateController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (!_controller.adultView) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('切换到成人视图？'),
          content: const Text('成人视图只聚合标记为成人的站源，可随时切回普通视图。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('切换'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    _controller.toggleView();
  }

  @override
  Widget build(BuildContext context) {
    final body = AggregatedHomeView(
      repository: widget.repository,
      store: widget.store,
      controller: _controller,
      sources: widget.sources,
    );
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Text(_controller.adultView ? '聚合 · 成人' : '聚合'),
          actions: [
            TextButton.icon(
              key: const ValueKey('aggregate-toggle-view'),
              onPressed: _toggle,
              icon: Icon(
                _controller.adultView ? Icons.visibility_off_outlined : Icons.swap_horiz,
                size: 18,
              ),
              label: Text(_controller.adultView ? '切回' : '切换'),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: body,
      ),
    );
  }
}

/// 顶栏「选择站源」按钮：打开多选面板，勾选要进入聚合的站源。
class AggregateSourcePickerButton extends StatelessWidget {
  const AggregateSourcePickerButton({
    super.key,
    required this.controller,
    required this.sources,
    required this.isAdult,
  });

  final AggregateController controller;
  final List<SourceSite> sources;
  final bool isAdult;

  @override
  Widget build(BuildContext context) => IconButton(
    key: const ValueKey('aggregate-source-picker'),
    tooltip: '选择站源',
    icon: const Icon(Icons.filter_alt_rounded),
    onPressed: () async {
      final picked = await showModalBottomSheet<Set<String>>(
        context: context,
        isScrollControlled: true,
        builder: (context) => _AggregateSourcePicker(
          sources: sources,
          initial: controller.selectedSources,
        ),
      );
      if (picked != null) controller.setSelectedSources(picked);
    },
  );
}

class _AggregateSourcePicker extends StatefulWidget {
  const _AggregateSourcePicker({required this.sources, required this.initial});
  final List<SourceSite> sources;
  final Set<String> initial;
  @override
  State<_AggregateSourcePicker> createState() => _AggregateSourcePickerState();
}

class _AggregateSourcePickerState extends State<_AggregateSourcePicker> {
  late Set<String> _picked;

  @override
  void initState() {
    super.initState();
    _picked = Set<String>.from(widget.initial);
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 16, 4),
          child: Row(
            children: [
              const Expanded(
                child: Text('选择站源', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              ),
              TextButton(
                onPressed: () => setState(() => _picked = widget.sources.map((s) => s.id).toSet()),
                child: const Text('全选'),
              ),
              TextButton(
                onPressed: () => setState(() => _picked.clear()),
                child: const Text('清空'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '已选 ${_picked.length}/${widget.sources.length} · 可同时勾选多个站源聚合浏览',
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final source in widget.sources)
                CheckboxListTile(
                  key: ValueKey('source-pick-${source.id}'),
                  value: _picked.contains(source.id),
                  onChanged: (checked) => setState(() {
                    if (checked == true) _picked.add(source.id); else _picked.remove(source.id);
                  }),
                  title: Text(source.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(source.id, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.pop(context, const <String>{}),
                  child: const Text('取消'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: () => Navigator.pop(context, Set<String>.from(_picked)),
                  child: const Text('确定'),
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// 顶栏「切换」按钮：普通 ⇄ 成人视图，进入前需要一次确认。
class AggregateToggleButton extends StatelessWidget {
  const AggregateToggleButton({super.key, required this.controller});

  final AggregateController controller;

  Future<void> _toggle(BuildContext context) async {
    if (!controller.adultView) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('切换到成人视图？'),
          content: const Text('成人视图只聚合标记为成人的站源，可随时切回普通视图。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('切换'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    controller.toggleView();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (context, _) => IconButton(
      key: const ValueKey('aggregate-toggle-view'),
      tooltip: controller.adultView ? '切回普通视图' : '切换到成人视图',
      onPressed: () => _toggle(context),
      color: controller.adultView ? Theme.of(context).colorScheme.error : null,
      icon: Icon(
        controller.adultView ? Icons.visibility_off_outlined : Icons.swap_horiz,
      ),
    ),
  );
}
