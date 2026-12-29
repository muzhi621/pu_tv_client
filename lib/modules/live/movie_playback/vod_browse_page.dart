import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dpad/dpad.dart';
import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/app/router/web/web_router.dart';
import 'package:pure_live/modules/live/movie_playback/vod_detail_page.dart';
import 'package:pure_live/services/remote_config/remote_config.dart';
import 'package:pure_live/services/vod/vod_detail_cache.dart';
import 'package:pure_live/services/vod/vod_home_stability.dart';
import 'package:pure_live/services/vod/vod_jar_warmer.dart';
import 'package:pure_live/services/vod/vod_site_stats_store.dart';

/// 影音板块的点播浏览页。
///
/// 只做「选站点 → 看分类 → 点进去」这一段，四件事刻意不做：
///
///   - 不做站点可用性预探测。配置里几十个站点，进页面前全部探一遍就是几十个
///     并发请求，弱网下等于白屏一分钟。哪个站能用，点进去就知道。
///   - 不做收藏 / 历史。它们要落库、要跟云端设备解耦，属于独立一期（#58 之后）。
///   - 不做解析器。`parse == 1` 的地址照样交给播放器试，真播不了再报错。
///   - 不缓存首页。不同站点的 `class` 差异极大，缓存键要做成 `站点 + 分类 + 页`，
///     收益远小于复杂度。
///
/// 数据全部来自 `RemoteConfigService.vod`：云端已经按设备展开成扁平的
/// sources + sites，这里不再关心资源库与引用关系。
class VodBrowsePage extends StatefulWidget {
  const VodBrowsePage({super.key});

  /// 播放器「切换站点」选中的站点 id。
  ///
  /// 路由只带路径不带参数（AppRoutes 是静态常量），用一次性静态字段比给
  /// GoRoute 加 extra 更轻：这里读后立即清空，返回首页不会误回到上次站点。
  static String? pendingSiteId;

  @override
  State<VodBrowsePage> createState() => _VodBrowsePageState();
}

class _VodBrowsePageState extends State<VodBrowsePage> {
  static const double _pagePadding = 32;

  /// 顶部菜单条两端留白：比正文页边距更靠内，让两端按钮向屏幕中间收。
  static const double _menuInset = 52;

  VodConfig _config = VodConfig.empty;
  VodSiteEngine? _engine;
  VodSite? _site;

  /// 当前所在的「线路」——即云端下发的 TVBox 源。
  ///
  /// 一个设备可以同时被勾选多个源（王小二2 / 饭太硬 / OK…），展开后所有
  /// 站点混在一个列表里。用户需要的是「先选线路、再看这条线路的站点」，
  /// 而不是在 300 个混排站点里找。
  ///
  /// 线路切换只改「当前站点」与显示，不改配置本身：`sites` 永远是全量，
  /// 站点弹窗按 `_source` 过滤。
  VodSource? _source;

  VodHome? _home;
  VodPage? _page;

  /// 当前分类，空串表示「推荐」（首页接口返回的 list）。
  String _tid = '';
  String _keyword = '';
  int _pageNo = 1;

  bool _busy = false;
  String _error = '';

  /// 自动切换时已经试过的站点：只在同一轮首屏加载里去重，避免 A→B→A 死循环。
  final Set<String> _triedSiteIds = <String>{};
  bool _autoSwitching = false;
  static const int _maxAutoSwitch = 3;

  /// 正在为当前站点准备爬虫包（首次打开 csp_ 站点时会下载 jar）。
  ///
  /// 只用于把「转圈」变成「带解释的转圈」：否则用户看到的就是白屏转圈十几
  /// 秒，以为是卡死。
  bool _preparing = false;

  /// 空态里正在执行「重新获取配置」。
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    _config = RemoteConfigService.vod.applyLocalOrderSync(
      VodSiteStatsStore.stats,
      VodSiteStatsStore.enabled,
    );
    _engine = VodSiteEngine(config: _config);
    // 云端可指定「默认线路 + 默认站点」；从播放器切站点进来时，用户显式
    // 选的站点优先于云端默认。
    final pending = VodBrowsePage.pendingSiteId;
    VodBrowsePage.pendingSiteId = null;
    final placement = _initialPlacement(preferredSiteId: pending);
    _source = placement.$1;
    _site = placement.$2;
    if (_site != null) {
      // 先用上一次的首页把画面铺满，再去后台刷新。
      // 之前这里每次都从 `_home = null` 开始，于是「返回首页 / 再进影音板块」
      // 都要重新转圈几秒——用户看到的就是「每次进来都在初始化」。
      final engine = _engine;
      final cached = engine == null ? null : VodHomeStability.instance.peek(engine.cacheKey(_site!));
      if (cached != null && !cached.isEmpty) _home = cached;
      _loadHome();
    }
    // 其余站点的 jar 在后台预下：切站点时就不用再等下载了。
    unawaited(VodJarWarmer.warm(_config));
    // 后台同步（心跳 / 回前台）拿到新配置时自动重建：否则页面停在启动瞬间
    // 读到的空配置上，用户只能靠杀进程重进——那正是「下发成功但没内容」的体感。
    RemoteConfigService.appliedRevision.addListener(_onRemoteConfigApplied);
  }

  @override
  void dispose() {
    RemoteConfigService.appliedRevision.removeListener(_onRemoteConfigApplied);
    super.dispose();
  }

  void _onRemoteConfigApplied() {
    if (!mounted) return;
    final next = RemoteConfigService.vod.applyLocalOrderSync(
      VodSiteStatsStore.stats,
      VodSiteStatsStore.enabled,
    );
    if (next.sites.isEmpty) return;
    // 站点 id 可能被复用，新配置下的详情/基线不能沿用旧的。
    VodDetailCache.instance.clear();
    VodHomeStability.instance.clear();
    _triedSiteIds.clear();
    // 用新配置算落点：配置刷新时回到云端默认线路/站点（用户没手动切过）。
    final nextSource = next.preferredSource;
    final nextSite = nextSource != null
        ? next.defaultSiteFor(nextSource)
        : next.preferredSite;
    // clear() 只丢内存基线，落盘副本还在：先把它铺回来，后台刷新期间
    // 用户看到的是上一版内容，不是空屏转圈。
    final nextEngine = VodSiteEngine(config: next);
    final cached = nextSite == null
        ? null
        : VodHomeStability.instance.peek(nextEngine.cacheKey(nextSite));
    setState(() {
      _config = next;
      _engine = nextEngine;
      _source = nextSource ?? _sourceOfSite(nextSite);
      _site = nextSite;
      _home = (cached != null && !cached.isEmpty) ? cached : null;
      _page = null;
      _error = '';
    });
    unawaited(VodJarWarmer.warm(next));
    _loadHome();
  }

  /// 空态按钮：先向云端强制全量拉一次（忽略 since），再重建引擎。
  Future<void> _resync() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    await RemoteConfigService.forceSync();
    if (!mounted) return;
    final next = RemoteConfigService.vod.applyLocalOrderSync(
      VodSiteStatsStore.stats,
      VodSiteStatsStore.enabled,
    );
    VodDetailCache.instance.clear();
    VodHomeStability.instance.clear();
    _triedSiteIds.clear();
    final nextSource = next.preferredSource;
    final nextSite = nextSource != null
        ? next.defaultSiteFor(nextSource)
        : next.preferredSite;
    final nextEngine = VodSiteEngine(config: next);
    final cached = nextSite == null
        ? null
        : VodHomeStability.instance.peek(nextEngine.cacheKey(nextSite));
    setState(() {
      _config = next;
      _engine = nextEngine;
      _source = nextSource ?? _sourceOfSite(nextSite);
      _site = nextSite;
      // 只铺「同一站点键」的落盘首页；键变了（站点整个换掉）就不铺，
      // 否则会短暂把上一个源的海报挂在新站点名下。
      _home = (cached != null && !cached.isEmpty) ? cached : null;
      _page = null;
      _syncing = false;
      _error = '';
    });
    if (_site != null) {
      await _loadHome();
    } else {
      setState(() => _error = '');
    }
  }

  // ------------------------------------------------------------- 数据

  Future<void> _loadHome() async {
    final site = _site;
    final engine = _engine;
    if (site == null || engine == null) return;
    _triedSiteIds.add(site.id);
    // 首次进这个 csp_ 站点时，jar 可能还没预热完，这一步会在原生侧同步下载。
    // 拿它做「准备中」提示的依据：已经有内容（缓存或本次已加载）就不再提示。
    final hasContent = _home != null && !_home!.isEmpty;
    final preparing = site.requiresSpiderJar && !hasContent;
    setState(() {
      // 有内容时不要用整屏转圈盖住它：后台刷新是"悄悄更新"，不是"重新初始化"。
      _busy = !hasContent;
      _preparing = preparing;
      _error = '';
      _tid = '';
      _keyword = '';
      _pageNo = 1;
      _page = null;
    });
    try {
      final home = await engine.home(site);
      if (home.isNotEmpty) VodSiteStatsStore.recordSuccess(site.id);
      if (!mounted) return;
      setState(() {
        _home = home;
        _busy = false;
        _preparing = false;
        // 残缺结果已经自动重试过一次；仍残缺时说清是上游给的不完整，
        // 比「这个站点暂时没有内容」更接近真相，也更好决定下一步动作。
        // 用局部 engine 而不是 _engine：await 期间配置刷新可能已替换字段。
        if (VodHomeStability.instance.isDegraded(engine.cacheKey(site))) {
          _error = i18n('vod_home_degraded');
        } else if (home.isEmpty) {
          _error = i18n('vod_site_empty');
        }
      });
    } catch (error) {
      VodSiteStatsStore.recordFailure(site.id);
      if (!mounted) return;
      // 只有白屏才自动换站：后台刷新失败时屏幕上还有内容，不该把用户
      // 正在看的分类换成另一个源。云端标记 down 的站点优先级最低，但
      // 检测有滞后，全部候选都不可用时会按原顺序兜底试一遍。
      final blank = _home == null || _home!.isEmpty;
      if (blank && !_autoSwitching && _triedSiteIds.length < _maxAutoSwitch) {
        final next = _nextUsableSite(site);
        if (next != null) {
          _triedSiteIds.add(next.id);
          unawaited(_switchToSite(next));
          return;
        }
      }
      setState(() {
        _busy = false;
        _preparing = false;
        if (_home == null || _home!.isEmpty) {
          _home = null;
          _error = _triedSiteIds.length > 1
              ? i18n('vod_all_sites_failed',
                  args: {'count': '${_triedSiteIds.length}'})
              : _messageOf(error);
        }
      });
    }
  }

  /// 自动切源候选：先同线路，再其它线路；云端标 down 的排到最后。
  VodSite? _nextUsableSite(VodSite failed) {
    final pool = _config.sites
        .where((site) => site.id != failed.id && !_triedSiteIds.contains(site.id))
        .toList(growable: false);
    if (pool.isEmpty) return null;
    final healthy = pool.where(_config.isSiteUsable).toList(growable: false);
    final candidates = healthy.isEmpty ? pool : healthy;
    final sameSource = candidates
        .where((site) => site.sourceId == failed.sourceId)
        .toList(growable: false);
    return (sameSource.isEmpty ? candidates : sameSource).first;
  }

  Future<void> _switchToSite(VodSite next) async {
    if (_autoSwitching) return;
    _autoSwitching = true;
    // spider 有静态状态，换站前释放旧实例，避免分类缓存串到新站点。
    final engine = _engine;
    if (engine != null) {
      try {
        await engine.release();
      } catch (_) {
        // 释放失败不该挡住自动切换，旧实例会随着引擎一起被替换。
      }
    }
    _autoSwitching = false;
    if (!mounted) return;
    setState(() {
      _site = next;
      _source = _sourceOfSite(next);
      _home = null;
      _page = null;
      _error = '';
    });
    ToastUtil.show(i18n('vod_auto_switched', args: {'site': next.name}));
    await _loadHome();
  }

  Future<void> _loadCategory(String tid, {int page = 1}) async {
    final site = _site;
    final engine = _engine;
    if (site == null || engine == null) return;
    setState(() {
      _busy = true;
      _error = '';
      _keyword = '';
    });
    try {
      final result = await engine.category(site, tid: tid, page: page);
      if (!mounted) return;
      setState(() {
        _page = result;
        _tid = tid;
        _pageNo = page;
        _busy = false;
        if (result.items.isEmpty) _error = i18n('vod_list_empty');
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(error);
      });
    }
  }

  Future<void> _search() async {
    final site = _site;
    final engine = _engine;
    if (site == null || engine == null) return;
    final input = await TvDialogUtils.showInput(
      context: context,
      title: i18n('vod_search'),
      hintText: i18n('vod_search_hint'),
      initialValue: _keyword,
    );
    final key = (input ?? '').trim();
    if (key.isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final result = await engine.search(site, key);
      if (!mounted) return;
      setState(() {
        _page = result;
        _keyword = key;
        _tid = '';
        _pageNo = 1;
        _busy = false;
        if (result.items.isEmpty) _error = i18n('vod_search_empty');
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(error);
      });
    }
  }

  /// 首屏落点：先定线路，再在该线路内定站点。
  ///
  /// 顺序必须是「线路 → 站点」而不是反过来：多线路时全局默认站点可能属于
  /// 另一条线路，先按它定线路就会越过云端指定的 defaultSourceId。
  /// [preferredSiteId] 是从播放器切站点进来时用户显式选的站点，优先级最高。
  (VodSource?, VodSite?) _initialPlacement({String? preferredSiteId}) {
    if (preferredSiteId != null && preferredSiteId.isNotEmpty) {
      for (final site in _config.sites) {
        if (site.id == preferredSiteId) return (_sourceOfSite(site), site);
      }
    }
    final source = _config.preferredSource;
    if (source != null) return (source, _config.defaultSiteFor(source));
    final site = _config.preferredSite;
    return (_sourceOfSite(site), site);
  }

  /// 站点属于哪条线路；找不到（老配置没有 sources）时返回 null。
  VodSource? _sourceOfSite(VodSite? site) {
    if (site == null) return null;
    for (final source in _config.sources) {
      if (source.id == site.sourceId) return source;
    }
    return null;
  }

  /// 某条线路的默认站点（规则见 [VodConfig.defaultSiteFor]）。
  VodSite? _defaultSiteOf(VodSource source) => _config.defaultSiteFor(source);

  /// 有站点的线路。没有站点的源切过去只会是一片空白，直接不列。
  /// 与 [VodConfig.preferredSource] 共用同一份过滤规则，避免两处漂移。
  List<VodSource> get _usableSources => _config.usableSources;

  /// 切换线路：释放旧线路的 spider 实例，落到该线路的默认站点，再加载首页。
  Future<void> _pickSource() async {
    final sources = _usableSources;
    if (sources.isEmpty) return;
    // 只有一条也让它弹出来：能看见「就这一条」比按钮凭空消失更可排查。
    final picked = await TvDialogUtils.showSelect<VodSource>(
      context: context,
      title: sources.length == 1
          ? '${i18n('vod_pick_source_title')} · 1'
          : i18n('vod_pick_source_title'),
      selectedValue: _source,
      items: sources
          .map((source) => TvSelectItem<VodSource>(
                title: source.name.isEmpty ? source.url : source.name,
                value: source,
                subtitle: i18n(
                  'vod_source_site_count',
                  args: {'count': '${_config.sites.where((s) => s.sourceId == source.id).length}'},
                ),
              ))
          .toList(),
    );
    if (picked == null || !mounted || picked.id == _source?.id) return;
    // 与换站同理：spider 有静态状态，不释放会让新线路的第一个站点继承旧线路
    // 的分类缓存与 Cookie。
    final engine = _engine;
    if (engine != null) await engine.release();
    if (!mounted) return;
    _triedSiteIds.clear();
    setState(() {
      _source = picked;
      _site = _defaultSiteOf(picked);
      _home = null;
      _page = null;
      _error = '';
    });
    if (_site == null) {
      setState(() => _error = i18n('vod_source_empty'));
      return;
    }
    await _loadHome();
  }

  /// Toggle opt-in local success-rate ordering. Turning it off restores the
  /// exact cloud/user configuration order immediately.
  Future<void> _toggleHealthSort() async {
    final enabled = !VodSiteStatsStore.enabled;
    await VodSiteStatsStore.setEnabled(enabled);
    if (!mounted) return;
    final ranked = await _config.applyLocalHealth(VodSiteStatsStore.stats, enabled);
    if (!mounted) return;
    setState(() {
      _config = ranked;
      _engine = VodSiteEngine(config: ranked);
    });
    ToastUtil.show(i18n(enabled ? 'vod_health_sort_enabled' : 'vod_health_sort_disabled'));
  }

  Future<void> _pickSite() async {
    if (_config.sites.isEmpty) return;
    // 站点清单只跟当前线路走：多源下发时把 300 个混排站点铺出来，等于
    // 让用户自己在一堆同名站点里猜哪个属于哪条线路。
    final pool = _source == null
        ? _config.sites
        : _config.sites.where((site) => site.sourceId == _source!.id).toList(growable: false);
    if (pool.isEmpty) {
      setState(() => _error = i18n('vod_source_empty'));
      return;
    }
    final picked = await TvDialogUtils.showSelect<VodSite>(
      context: context,
      title: i18n('vod_pick_site'),
      selectedValue: _site,
      items: pool
          .map((site) => TvSelectItem<VodSite>(
                title: site.name,
                value: site,
                // 爬虫站点只显示 spider 名：原来那句「需要爬虫 jar」是给开发
                // 者看的，会在用户点之前就让他以为「还得先下载个东西」。
                // jar 现在由 VodJarWarmer 在后台预热，用户不需要知道这件事。
                subtitle: site.requiresSpiderJar ? site.spiderKey : site.api,
              ))
          .toList(),
    );
    if (picked == null || !mounted || picked.id == _site?.id) return;
    await _activateSite(picked);
  }

  /// 换站必须释放旧实例：spider 是静态状态，两个站点共用一个 jar 时残留的
  /// 分类缓存会串到新站点上。串行 await，避免新站点在自己的 init 之前就
  /// 被旧实例的 release 连带清掉。选站点与「电视端扫码登录」共用这一步。
  Future<void> _activateSite(VodSite picked) async {
    final engine = _engine;
    if (engine != null) await engine.release();
    if (!mounted) return;
    _triedSiteIds.clear();
    setState(() {
      _site = picked;
      _home = null;
      _page = null;
    });
    await _loadHome();
  }

  /// 电视端原生扫码登录：保留配置中心站点这条老路做双保险。
  ///
  /// 只在云端下发的站点里找名字带「配置 / 网盘」的条目，不硬编码站点 id：
  /// 配置中心本来就是资源库里的一条 TVBox 站点，名字由配置作者决定。
  /// 找到后仍走普通换站流程，用户再从分类进入网盘、看 jar 自己生成的二维码。
  Future<void> _openPanQrLogin() async {
    final candidates = _config.sites
        .where((site) => site.name.contains('配置') || site.name.contains('网盘'))
        .toList(growable: false);
    if (candidates.isEmpty) {
      if (!mounted) return;
      await TvDialogUtils.show<void>(
        context: context,
        builder: (dialogContext) => TvDialog(
          title: i18n('vod_tv_scan_login'),
          cancelText: i18n('ui_cancel'),
          onCancel: () => Navigator.of(dialogContext).pop(),
          child: Text(
            i18n('vod_tv_scan_no_site'),
            style: AppTextStyles.t16.copyWith(
              color: dialogContext.tvTheme.secondaryTextColor,
              height: 1.5,
            ),
          ),
        ),
      );
      return;
    }
    final picked = await TvDialogUtils.showSelect<VodSite>(
      context: context,
      title: i18n('vod_tv_scan_pick_title'),
      selectedValue: _site,
      items: candidates
          .map((site) => TvSelectItem<VodSite>(
                title: site.name,
                value: site,
                subtitle: site.requiresSpiderJar ? site.spiderKey : site.api,
              ))
          .toList(),
    );
    if (picked == null || !mounted || picked.id == _site?.id) return;
    await _activateSite(picked);
  }

  /// 手机 / 电脑扫码远程配置网盘凭证。
  ///
  /// 配置中心里的扫码登录是加固 jar 的行为，部分盒子会直接退出进程；这里
  /// 只显示局域网网页地址，实际的 Cookie 填在手机/电脑浏览器里，写入走
  /// 宿主的 applyPrefs，不再触发电视上的扫码动作。
  Future<void> _remotePanConfig() async {
    // 两条路放在同一个弹窗里：手机/电脑扫码是可靠的默认路径，电视端原配置
    // 中心扫码保留为双保险（它在部分盒子上会闪退，所以不作首选、也不删）。
    final useTvScan = await TvDialogUtils.show<bool>(
      context: context,
      builder: (dialogContext) {
        final dialogTheme = dialogContext.tvTheme;
        return TvDialog(
          title: i18n('vod_remote_pan_config_title'),
          confirmText: i18n('vod_tv_scan_login'),
          cancelText: i18n('ui_cancel'),
          onConfirm: () => Navigator.of(dialogContext).pop(true),
          onCancel: () => Navigator.of(dialogContext).pop(false),
          width: 720,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RemoteSyncQrCard(width: 320, route: WebRemoteRouter.panConfig),
              SizedBox(height: 18.ts(dialogContext)),
              Text(
                i18n('vod_remote_pan_config_hint'),
                textAlign: TextAlign.center,
                style: AppTextStyles.t16.copyWith(
                  color: dialogTheme.secondaryTextColor,
                  height: 1.5,
                ),
              ),
              SizedBox(height: 12.ts(dialogContext)),
              Text(
                i18n('vod_tv_scan_hint'),
                textAlign: TextAlign.center,
                style: AppTextStyles.t14.copyWith(
                  color: dialogTheme.secondaryTextColor,
                  height: 1.5,
                ),
              ),
            ],
          ),
        );
      },
    );
    if (useTvScan == true && mounted) await _openPanQrLogin();
  }

  void _openDetail(VodItem item) {
    final site = _site;
    final engine = _engine;
    if (site == null || engine == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VodDetailPage(site: site, item: item, engine: engine),
      ),
    );
  }

  // ------------------------------------------------------------- 界面

  @override
  Widget build(BuildContext context) {
    final tvTheme = context.tvTheme;
    if (_config.isEmpty) return _buildNoConfig(tvTheme);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeader(tvTheme),
        SizedBox(height: 18.ts(context)),
        Expanded(child: _buildContent(tvTheme)),
      ],
    );
  }

  Widget _buildNoConfig(TvThemeData tvTheme) {
    final endpoint = RemoteConfigStore.endpoint;
    final doc = RemoteConfigStore.readDocument();
    final revision = doc?.revision ?? 0;
    final vod = doc?.section('vod') ?? const <String, dynamic>{};
    final sourceIds = (vod['sourceIds'] is List) ? (vod['sourceIds'] as List).length : 0;
    final sources = (vod['sources'] is List) ? (vod['sources'] as List).length : 0;

    return Padding(
      padding: EdgeInsets.all(_pagePadding.ts(context)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            i18n('vod_no_config'),
            style: AppTextStyles.t22.copyWith(
              color: tvTheme.primaryTextColor,
              fontWeight: FontWeight.w600,
            ),
          ),
          SizedBox(height: 12.ts(context)),
          Text(
            i18n('vod_no_config_hint'),
            style: AppTextStyles.t16.copyWith(color: tvTheme.secondaryTextColor, height: 1.6),
          ),
          SizedBox(height: 12.ts(context)),
          // 现场诊断：把「云端地址 / 本地文档版本 / 引用与源的数量」直接摊开，
          // 用户拍一张截图就能定位是没拿到配置还是拿到了空配置。
          Text(
            '配置源 $endpoint · 本地版本 v$revision · 引用源 $sourceIds 个 · 已展开源 $sources 个',
            style: AppTextStyles.t14.copyWith(color: tvTheme.secondaryTextColor, height: 1.6),
          ),
          SizedBox(height: 24.ts(context)),
          TvButton(
            title: i18n('vod_reload'),
            size: TvButtonSize.small,
            isSecondary: true,
            autofocus: true,
            onTap: _syncing ? null : _resync,
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(TvThemeData tvTheme) {
    final site = _site;
    final canPage = _keyword.isNotEmpty || _tid.isNotEmpty;
    // 只要云端下发过线路就把入口摆出来：用户点开能看到「现在到底有几条
    // 线路」，这本身就是排查「云端勾了多条、电视却只显示一条」的第一手信息。
    // 之前只有 >1 条才显示，配置没下来时按钮直接消失，用户完全无从判断。
    final hasSources = _config.sources.isNotEmpty;
    final multiSource = _usableSources.length > 1;
    final sourceName = _source?.name ?? '';
    final heading = [
      if (sourceName.isNotEmpty) sourceName,
      if (site != null) site.name,
    ].join(' · ');
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _menuInset.ts(context)),
      child: Row(
        children: [
          if (hasSources) ...[
            TvButton(
              title: i18n('vod_pick_source'),
              icon: const Icon(Icons.alt_route_rounded),
              iconPosition: TvIconPosition.left,
              size: TvButtonSize.medium,
              fontSize: 22,
              isSecondary: true,
              autofocus: true,
              onTap: _pickSource,
            ),
            SizedBox(width: 18.ts(context)),
          ],
          TvButton(
            title: i18n('vod_pick_site'),
            icon: const Icon(Icons.dns_outlined),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            fontSize: 22,
            isSecondary: true,
            // 有「选线路」时焦点给第一个按钮；没有时它自己就是第一个。
            autofocus: !hasSources,
            onTap: _pickSite,
          ),
          SizedBox(width: 18.ts(context)),
          TvButton(
            title: i18n('vod_remote_pan_config'),
            icon: const Icon(Icons.cloud_outlined),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            fontSize: 22,
            isSecondary: true,
            onTap: _remotePanConfig,
          ),
          SizedBox(width: 18.ts(context)),
          TvButton(
            title: i18n('vod_diag_entry'),
            icon: const Icon(Icons.bug_report_outlined),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            fontSize: 22,
            isSecondary: true,
            onTap: () => context.push(AppRoutes.kVodDiag),
          ),
          SizedBox(width: 18.ts(context)),
          TvButton(
            title: i18n(VodSiteStatsStore.enabled ? 'vod_health_sort_on' : 'vod_health_sort_off'),
            icon: const Icon(Icons.trending_up_rounded),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            fontSize: 22,
            isSecondary: true,
            onTap: _toggleHealthSort,
          ),
          SizedBox(width: 18.ts(context)),
          Expanded(
            child: Text(
              heading,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyles.t24.copyWith(
                fontWeight: FontWeight.w600,
                color: tvTheme.primaryTextColor,
              ),
            ),
          ),
          if (canPage) ...[
            TvButton(
              title: i18n('vod_prev_page'),
              size: TvButtonSize.medium,
              fontSize: 22,
              isSecondary: true,
              onTap: _pageNo <= 1 ? null : () => _loadCategory(_tid, page: _pageNo - 1),
            ),
            SizedBox(width: 10.ts(context)),
            Text(
              '$_pageNo / ${_page?.pageCount ?? 1}',
              style: AppTextStyles.t20.copyWith(color: tvTheme.secondaryTextColor),
            ),
            SizedBox(width: 10.ts(context)),
            TvButton(
              title: i18n('vod_next_page'),
              size: TvButtonSize.medium,
              fontSize: 22,
              isSecondary: true,
              onTap: (_page?.hasMore ?? false) ? () => _loadCategory(_tid, page: _pageNo + 1) : null,
            ),
            SizedBox(width: 18.ts(context)),
          ],
          TvButton(
            title: i18n('vod_search'),
            icon: const Icon(Icons.search_rounded),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            fontSize: 22,
            isSecondary: true,
            onTap: _search,
          ),
          SizedBox(width: 14.ts(context)),
          TvButton(
            title: i18n('vod_refresh'),
            icon: const Icon(Icons.refresh_rounded),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            fontSize: 22,
            isSecondary: true,
            onTap: _keyword.isEmpty && _tid.isEmpty ? _loadHome : () => _loadCategory(_tid, page: _pageNo),
          ),
        ],
      ),
    );
  }

  Widget _buildContent(TvThemeData tvTheme) {
    if (_busy) return _buildBusy(tvTheme);
    final items = _visibleItems;
    if (_error.isNotEmpty && items.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: _pagePadding.ts(context)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _error,
              style: AppTextStyles.t18.copyWith(color: tvTheme.secondaryTextColor, height: 1.5),
            ),
            SizedBox(height: 18.ts(context)),
            TvButton(
              title: i18n('vod_retry'),
              size: TvButtonSize.small,
              isSecondary: true,
              autofocus: true,
              onTap: _keyword.isNotEmpty || _tid.isNotEmpty
                  ? () => _loadCategory(_tid, page: _pageNo)
                  : _loadHome,
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_keyword.isEmpty) _buildCategories(tvTheme) else _buildSearchHint(tvTheme),
        SizedBox(height: 14.ts(context)),
        // 配置中心这类站点首页本来就没有推荐，只有分类：不报错，但要说一句
        // 「从上面选分类」，否则一片空白会被当成加载失败。
        if (_tid.isEmpty && _keyword.isEmpty && items.isEmpty)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: _pagePadding.ts(context)),
            child: Text(
              i18n('vod_no_home_items'),
              style: AppTextStyles.t18.copyWith(
                color: tvTheme.secondaryTextColor,
                height: 1.5,
              ),
            ),
          ),
        Expanded(
          child: GridView.builder(
            padding: EdgeInsets.fromLTRB(
              _pagePadding.ts(context),
              4.ts(context),
              _pagePadding.ts(context),
              24.ts(context),
            ),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 6,
              mainAxisSpacing: 16.ts(context),
              crossAxisSpacing: 16.ts(context),
              childAspectRatio: 0.62,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) => _buildPoster(items[index], tvTheme),
          ),
        ),
      ],
    );
  }

  /// 忙碌态。首次打开需要爬虫包的站点时多给一句解释，否则用户只看到白屏
  /// 转圈，会以为是卡死（jar 在原生侧同步下载，最大可到几十 MB）。
  Widget _buildBusy(TvThemeData tvTheme) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          if (_preparing) ...[
            SizedBox(height: 20.ts(context)),
            Text(
              i18n('vod_preparing'),
              style: AppTextStyles.t18.copyWith(
                color: tvTheme.primaryTextColor,
                fontWeight: FontWeight.w600,
              ),
            ),
            SizedBox(height: 8.ts(context)),
            Text(
              i18n('vod_preparing_hint'),
              style: AppTextStyles.t16.copyWith(
                color: tvTheme.secondaryTextColor,
                height: 1.5,
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<VodItem> get _visibleItems {
    if (_keyword.isNotEmpty) return _page?.items ?? const <VodItem>[];
    if (_tid.isEmpty) return _home?.items ?? const <VodItem>[];
    return _page?.items ?? const <VodItem>[];
  }

  Widget _buildSearchHint(TvThemeData tvTheme) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _pagePadding.ts(context)),
      child: Row(
        children: [
          Text(
            i18n('vod_search_result', args: {'key': _keyword}),
            style: AppTextStyles.t16.copyWith(color: tvTheme.secondaryTextColor),
          ),
          SizedBox(width: 14.ts(context)),
          TvButton(
            title: i18n('vod_back_to_home'),
            size: TvButtonSize.mini,
            isSecondary: true,
            onTap: () {
              setState(() {
                _keyword = '';
                _page = null;
                _tid = '';
                _pageNo = 1;
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCategories(TvThemeData tvTheme) {
    final categories = _home?.categories ?? const <VodCategory>[];
    if (categories.isEmpty) return const SizedBox.shrink();
    final entries = <(String, String)>[('', i18n('vod_recommend'))];
    for (final category in categories) {
      entries.add((category.id, category.name));
    }
    return SizedBox(
      height: 56.ts(context),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(horizontal: _menuInset.ts(context)),
        itemCount: entries.length,
        separatorBuilder: (_, __) => SizedBox(width: 14.ts(context)),
        itemBuilder: (context, index) {
          final (tid, name) = entries[index];
          final selected = tid == _tid;
          // 分类条原来只有「当前分类」上色，焦点经过时只有 TvFocusable 默认
          // 的 1.05 缩放加一层淡阴影 —— 浅色主题下等于没反应。用 builder
          // 拿到 isFocused，让遥控器移上去就整块变 accent，和顶部按钮同一
          // 套语言：填充实色 + 高对比描边 + 加粗。
          return TvFocusable(
            onTap: () {
              if (tid.isEmpty) {
                _loadHome();
              } else {
                _loadCategory(tid);
              }
            },
            builder: (context, isFocused, _) {
              final active = selected || isFocused;
              return Container(
                alignment: Alignment.center,
                padding: EdgeInsets.symmetric(horizontal: 26.ts(context)),
                decoration: BoxDecoration(
                  color: active
                      ? tvTheme.focusColor
                      : tvTheme.buttonSurface.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(14.sp),
                  border: Border.all(
                    color: isFocused
                        ? tvTheme.onFocusColor.withValues(alpha: 0.92)
                        : Colors.transparent,
                    width: 2.5.sp,
                  ),
                ),
                child: Text(
                  name,
                  style: AppTextStyles.t19.copyWith(
                    color: active ? Colors.white : tvTheme.primaryTextColor,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _buildPoster(VodItem item, TvThemeData tvTheme) {
    final borderRadius = BorderRadius.circular(14.sp);
    return DpadFocusable(
      effects: <DpadEffect>[
        DpadScaleEffect(
          scale: 1.04,
          pressedScale: 0.97,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOutCubic,
        ),
        tvTheme.isLight
            ? DpadGlowEffect(color: tvTheme.focusColor, opacity: 1, spreadRadius: 2.sp, blurRadius: 0)
            : DpadGlowEffect(color: tvTheme.focusColor, opacity: 1, spreadRadius: 1.sp, blurRadius: 12.0.sp),
        DpadCustomEffect((ctx, state, _) {
          final focused = state.focused;
          return AnimatedContainer(
            duration: TvFocusStyle.focusDuration(focused),
            curve: TvFocusStyle.curve,
            padding: EdgeInsets.all(7.ts(context)),
            decoration: BoxDecoration(
              // 聚焦时整块泛 accent：海报封面是深色图，光靠一圈边框在
              // 密集网格里不够跳。
              color: focused
                  ? tvTheme.focusColor.withValues(alpha: 0.22)
                  : tvTheme.backgroundColor,
              borderRadius: borderRadius,
              border: Border.all(
                color: focused ? tvTheme.focusColor : Colors.transparent,
                // 3sp：海报格子之间间距大，2sp 的框在电视上看只是一条浅浅的边。
                width: 3.sp,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10.sp),
                    clipBehavior: Clip.antiAlias,
                    child: item.hasPic
                        ? CachedNetworkImage(
                            imageUrl: item.pic,
                            cacheManager: CustomImageCacheManager.instance,
                            memCacheWidth: 360,
                            fit: BoxFit.cover,
                            placeholder: (context, url) => Container(color: Colors.black26),
                            errorWidget: (context, url, error) => Container(
                              color: Colors.black26,
                              child: const Icon(Icons.movie_outlined, size: 32),
                            ),
                          )
                        : Container(
                            color: Colors.black26,
                            child: const Icon(Icons.movie_outlined, size: 32),
                          ),
                  ),
                ),
                SizedBox(height: 6.ts(context)),
                Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTextStyles.t15.copyWith(
                    color: tvTheme.primaryTextColor,
                    fontWeight: focused ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
                if (item.remarks.isNotEmpty)
                  Text(
                    item.remarks,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyles.t12.copyWith(color: tvTheme.secondaryTextColor),
                  ),
              ],
            ),
          );
        }),
      ],
      onSelect: () => _openDetail(item),
      child: const SizedBox(),
    );
  }

  /// 错误文案：先翻成人话，翻不动的保留原文并带上步骤，方便反馈时定位。
  String _messageOf(Object error) {
    if (error is VodEngineException) {
      final text = vodFriendlyMessage(error.message);
      final step = text == error.message && error.step.isNotEmpty ? '（${error.step}）' : '';
      return '$text$step';
    }
    return vodFriendlyMessage(error.toString());
  }
}
