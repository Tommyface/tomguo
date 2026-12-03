import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'diary_service.dart';
import 'local_store.dart';
import 'models.dart';
import 'source_module.dart';
import 'widgets.dart';

/// 站源模块管理：运行时加载的 JS 站源，安装 / 卸载后无需重装应用。
class ModulesScreen extends StatefulWidget {
  const ModulesScreen({
    super.key,
    required this.repository,
    required this.store,
  });
  final AppRepository repository;
  final LocalStore store;

  @override
  State<ModulesScreen> createState() => _ModulesScreenState();
}

class _ModulesScreenState extends State<ModulesScreen> {
  List<SourceModule> _modules = const [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    // 从文件选择器回来时页面可能是新建的：等上一次安装结束再刷新，
    // 否则会读到安装前的旧列表。
    final installing = _installTask;
    if (installing != null) {
      installing.whenComplete(() {
        if (mounted) _load(force: true);
      });
    }
    _load();
  }

  Future<List<SourceModule>?>? _pending;

  /// 刷新模块列表，返回最新列表（失败返回 null）。
  ///
  /// 下拉刷新与操作后刷新会并发进来：普通刷新复用正在跑的那次，
  /// 操作后的强制刷新等它结束后再取一遍，否则刚装的模块不会出现在列表里。
  Future<List<SourceModule>?> _load({bool force = false}) async {
    final running = _pending;
    if (running != null) {
      final result = await running;
      if (!force) return result;
    }
    final future = _reload();
    _pending = future;
    try {
      return await future;
    } finally {
      if (identical(_pending, future)) _pending = null;
    }
  }

  Future<List<SourceModule>?> _reload() async {
    if (!mounted) return null;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final modules = await widget.repository.modules().timeout(
        const Duration(seconds: 22),
        onTimeout: () => throw AppFailure('读取模块列表超时，请重试'),
      );
      if (!mounted) return modules;
      setState(() {
        _modules = modules;
      });
      return modules;
    } catch (error) {
      DiaryService.add('[站源模块] 读取列表失败: $error');
      _timeouts = error is AppFailure && error.message.contains('超时')
          ? _timeouts + 1
          : 0;
      if (mounted) {
        setState(() {
          _error = _timeouts >= 2
              ? '$error\n\n核心连续无响应，请从最近任务里划掉应用后重新打开。'
              : error.toString();
        });
      }
      return null;
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  Future<void> _installFromUrl() async {
    final controller = TextEditingController(
      text: 'https://tommyfac.ccwu.cc/tomguo/registry.json',
    );
    final formKey = GlobalKey<FormState>();
    final result = await showDialog<_RegistryInput>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('从清单地址安装'),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: controller,
                autofocus: true,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: '模块清单地址（HTTPS）',
                  hintText: 'https://example.com/tomguo/registry.json',
                ),
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (!text.startsWith('https://')) return '必须使用 HTTPS 地址';
                  if (Uri.tryParse(text)?.host.isEmpty ?? true) return '地址无效';
                  return null;
                },
              ),
              const SizedBox(height: 8),
              Text(
                '可用地址：tommyfac / tommyface / tommyfa .ccwu.cc/tomguo/registry.json',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (formKey.currentState?.validate() ?? false) {
                Navigator.pop(
                  context,
                  _RegistryInput(
                    controller.text.trim(),
                    widget.store.sourcesUnlocked,
                  ),
                );
              }
            },
            child: const Text('读取并安装'),
          ),
        ],
      ),
    );
    if (result == null) return;
    try {
      final registry = await widget.repository.fetchRegistry(result.url);
      if (!mounted) return;
      final picked = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('选择要安装的模块'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final entry in registry.entries)
                  ListTile(
                    title: Text(entry.name),
                    subtitle: Text(
                      '${entry.id} · ${entry.version}'
                      '${entry.adult ? ' · 成人' : ''}'
                      '${entry.stateLabel.isEmpty ? '' : ' · ${entry.stateLabel}'}',
                    ),
                    enabled: entry.canInstall,
                    onTap: entry.canInstall
                        ? () => Navigator.pop(context, entry.id)
                        : null,
                  ),
              ],
            ),
          ),
        ),
      );
      if (picked == null) return;
      final module = await widget.repository.installFromRegistry(
        registry.url,
        picked,
        includeAdult: result.includeAdult,
      );
      await _adoptInstalled(module);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('安装失败：$error')));
    }
  }

  /// 导入要先弹系统文件选择器，App 会被切到后台，回来时 Activity 可能
  /// 已被系统回收、State 重建。安装任务挂在静态字段上，新的 State 也能
  /// 等到它结束再刷新列表——否则装完了列表还是旧的，用户以为没生效。
  static Future<void>? _installTask;
  int _timeouts = 0;

  Future<void> _install() async {
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['zip'],
    );
    if (picked == null) return;
    final task = () async {
      // 始终把内容重写一份到应用私有目录再交给核心。
      // 文件选择器给的多是 /storage/emulated/0 下的路径，核心进程未必有
      // 权限读；模块包只有几 KB，复制一次的代价远小于装不进去。
      String path;
      try {
        final temp = File(
          '${Directory.systemTemp.path}/module-${DateTime.now().microsecondsSinceEpoch}.zip',
        );
        final bytes = await picked.readAsBytes();
        DiaryService.add(
          '[站源模块] 导入：来源=${picked.path ?? '(无路径)'} 字节=${bytes.length}',
        );
        await temp.writeAsBytes(bytes, flush: true);
        path = temp.path;
      } catch (error) {
        DiaryService.add('[站源模块] 读取压缩包失败: $error');
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('读取压缩包失败：$error')));
        }
        return;
      }
      try {
        final module = await widget.repository.installModule(path);
        DiaryService.add('[站源模块] 安装成功: ${module.id} ${module.name}');
        await _adoptInstalled(module);
      } catch (error) {
        DiaryService.add('[站源模块] 安装失败: $error');
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('安装失败：$error')));
        }
      }
    }();
    _installTask = task;
    try {
      await task;
    } finally {
      if (identical(_installTask, task)) _installTask = null;
    }
  }

  /// 安装成功后直接用返回的清单补进列表。
  /// 不再回读核心：安装这一步做完后，核心在真机上会长时间不再应答，
  /// 回读必然超时并把整页拖成转圈。模块已经落盘，重启即生效。
  Future<void> _adoptInstalled(SourceModule module) async {
    final merged = _modules.where((item) => item.id != module.id).toList()
      ..add(module)
      ..sort((a, b) => a.id.compareTo(b.id));
    if (mounted) {
      setState(() {
        _modules = merged;
        _error = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已安装 ${module.name}，重启应用后生效')),
      );
    }
    await _syncSourceSites(merged);
  }

  /// 安装或卸载后同步到 Dart 侧可见站源列表。
  Future<void> _syncSourceSites([List<SourceModule>? loaded]) async {
    try {
      final modules = loaded ?? await widget.repository.modules();
      SourceSite.registerModules(
        modules
            .where((module) => module.installed)
            .map(
              (module) => SourceSite(
                module.id,
                module.name,
                module.description.isEmpty ? '站源模块' : module.description,
                capabilities: module.capabilities,
              ),
            ),
      );
      widget.store.notifySourcesChanged();
    } catch (_) {}
  }

  /// 启用/停用某个站源；停用后它不出现在站源列表、搜索与换源里。
  Future<void> _toggle(SourceModule module, bool value) async {
    final current = widget.store.enabledModules ?? await _allIds();
    final next = Set<String>.from(current);
    if (value) {
      next.add(module.id);
    } else {
      next.remove(module.id);
    }
    await widget.store.saveEnabledModules(next);
    await _syncSourceSites();
    if (mounted) setState(() {});
  }

  /// 首次操作时把所有已安装模块视为启用。
  Future<Set<String>> _allIds() async {
    final modules = await widget.repository.modules();
    return {
      for (final module in modules)
        if (module.installed) module.id,
    };
  }

  Future<void> _remove(SourceModule module) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('卸载 ${module.name}？'),
        content: const Text('卸载后该站源的剧集不会出现在剧库中，已下载的视频保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('卸载'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await widget.repository.removeModule(module.id);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('卸载失败：$error')));
    }
    await _refreshAndSync();
  }

  /// 重读模块列表并把结果同步到 Dart 侧可见站源。
  ///
  /// 列表只读一次：以前安装后先 sync 再 load，各读一遍 modules，
  /// 慢的时候用户要等两个超时。现在先取列表，再把同一份结果用于同步。
  Future<void> _refreshAndSync() async {
    final modules = await _load(force: true);
    if (modules == null) return;
    await _syncSourceSites(modules);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('站源模块'),
        actions: [
          IconButton(
            tooltip: '从清单地址安装',
            onPressed: _installFromUrl,
            icon: const Icon(Icons.link),
          ),
          IconButton(
            tooltip: '安装模块',
            onPressed: _install,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: _body(theme),
      ),
    );
  }

  Widget _body(ThemeData theme) {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            const Text('正在读取模块列表…'),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => _load(force: true),
              child: const Text('再试一次'),
            ),
          ],
        ),
      );
    }
    if (_error != null) {
      return ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('读取模块失败：$_error', textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Center(child: FilledButton(onPressed: _load, child: const Text('重试'))),
        ],
      );
    }
    if (_modules.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Icon(
            Icons.extension_outlined,
            size: 56,
            color: theme.colorScheme.outline,
          ),
          const SizedBox(height: 16),
          Text(
            '还没有安装站源模块',
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            '站源模块是运行时加载的 JS 脚本，安装后立即生效，不需要重新安装应用。\n'
            '模块压缩包内需包含 manifest.json 与 main.js。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 20),
          Center(
            child: FilledButton.icon(
              onPressed: _installFromUrl,
              icon: const Icon(Icons.link),
              label: const Text('从清单地址安装'),
            ),
          ),
          const SizedBox(height: 8),
          Center(
            child: FilledButton.icon(
              onPressed: _install,
              icon: const Icon(Icons.add),
              label: const Text('选择模块压缩包'),
            ),
          ),
        ],
      );
    }
    final visible = _modules.where((module) => !module.disabled).toList();
    final hidden = _modules.where((module) => module.disabled).toList();
    return ListView.separated(
      itemCount: visible.length + (hidden.isEmpty ? 0 : 1),
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, index) {
        if (index == visible.length) {
          return ListTile(
            leading: const Icon(Icons.visibility_off_outlined),
            title: Text('已停用 ${hidden.length} 个站源'),
            subtitle: Text(
              hidden
                  .map((m) => '${m.name}：${m.disabledReason.isEmpty ? '长期不可用' : m.disabledReason}')
                  .join('\n'),
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
            ),
          );
        }
        final module = visible[index];
        final enabled = widget.store.enabledModules?.contains(module.id) ?? true;
        return ListTile(
          leading: const Icon(Icons.extension_outlined),
          title: Text(module.name),
          subtitle: Text(
            [
              if (module.builtin) '内置',
              module.id,
              if (module.version.isNotEmpty) 'v${module.version}',
              if (module.capabilities.isNotEmpty)
                module.capabilities.map(moduleCapabilityLabel).join('、'),
              if (module.description.isNotEmpty) module.description,
            ].join(' · '),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Switch(
                value: enabled,
                onChanged: (value) => _toggle(module, value),
              ),
              if (!module.builtin)
                IconButton(
                  tooltip: '卸载',
                  onPressed: () => _remove(module),
                  icon: const Icon(Icons.delete_outline),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _RegistryInput {
  const _RegistryInput(this.url, this.includeAdult);
  final String url;
  final bool includeAdult;
}
