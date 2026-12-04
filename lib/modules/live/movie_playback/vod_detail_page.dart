import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/modules/live/movie_playback/vod_play_launcher.dart';
import 'package:pure_live/services/remote_config/remote_config.dart';
import 'package:pure_live/services/vod/vod_detail_cache.dart';
import 'package:pure_live/services/vod/vod_parse_service.dart';
import 'package:pure_live/services/vod/vod_sniffer.dart';

/// 单个影视条目的详情与选集。
///
/// 数据来源是 [VodSiteEngine.detail]，UI 只管三件事：把简介摊开、把多条
/// 线路列出来、把选中那一集交给播放器。真正「哪条线路能播」不做提前探测 ——
/// 探测一次就是一次全量请求，站点多的配置会把进入详情变成十几秒白屏。
class VodDetailPage extends StatefulWidget {
  const VodDetailPage({
    super.key,
    required this.site,
    required this.item,
    required this.engine,
  });

  final VodSite site;
  final VodItem item;

  /// 浏览页已经建好的引擎，带着已加载的 spider 实例 —— 换一个引擎意味着
  /// jar 要重新 DexClassLoader 一次。
  final VodSiteEngine engine;

  @override
  State<VodDetailPage> createState() => _VodDetailPageState();
}

class _VodDetailPageState extends State<VodDetailPage> {
  static const double _pagePadding = 32;
  /// 顶部菜单条两端留白：比正文页边距更靠内，让两端向屏幕中间收。
  static const double _menuInset = 52;

  VodDetail? _detail;
  String _error = '';
  bool _busy = true;
  bool _resolving = false;
  int _lineIndex = 0;

  /// 与玩家页共享的缓存键，必须与 [VodSiteEngine.detail] 内部一致。
  String get _cacheKey => VodDetailCache.keyFor(
        widget.engine.cacheKey(widget.site),
        widget.item.id,
      );

  @override
  void initState() {
    super.initState();
    // 命中缓存先铺内容，再走一次 _load（缓存内命中会同步返回），
    // 这样从播放页返回重进不会闪一帧「正在读这个站的详情…」。
    final cached = VodDetailCache.instance.peek(_cacheKey);
    if (cached != null) {
      _detail = cached;
      _busy = false;
    }
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final detail = await widget.engine.detail(widget.site, widget.item.id);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _lineIndex = 0;
        _busy = false;
        if (!detail.playable) {
          _error = i18n('vod_detail_no_episodes');
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(error);
      });
      // 「这个源已经换过了」说明手上的条目是旧配置生成的（云端源列表被改过）。
      // 顺手同步一次配置：用户返回重进就是新源，不用自己去清缓存。
      if (error is VodEngineException &&
          error.message.toLowerCase().contains('spider not found')) {
        unawaited(RemoteConfigService.forceSync());
      }
    }
  }

  Future<void> _play(VodEpisode episode) async {
    final detail = _detail;
    final line = _currentLine;
    if (detail == null || line == null || _resolving) return;
    setState(() => _resolving = true);
    try {
      final resolved = await widget.engine.resolvePlay(
        widget.site,
        flag: line.flag,
        id: episode.url,
      );
      if (!mounted) return;
      var url = resolved.url;
      var headers = resolved.header;
      final parses = widget.engine.config.parses;

      if (url.isEmpty) {
        // spider 没给地址时网盘站常把分享链接放在选集 id 里，配置里的 jx
        // 接口还能救一次；没有解析接口才把原始返回亮给用户。
        final parsed = await VodParseService.resolve(
          episode.url,
          parses: parses,
          headers: resolved.header,
        );
        if (!mounted) return;
        if (parsed != null) {
          url = parsed.url;
          headers = parsed.headers;
        } else {
          // 返回在前、id 在后且已截断，拍一张屏就能看到 jar 的真实错误。
          final raw = resolved.raw.trim();
          final preview = raw.length > 300 ? '${raw.substring(0, 300)}…' : raw;
          ToastUtil.show(preview.isEmpty
              ? i18n('vod_play_url_empty')
              : '${i18n('vod_play_url_empty')}：$preview');
          return;
        }
      } else if (resolved.parse != 0) {
        // `parse != 0` 表示返回的不是直链，先走配置里的 jx 解析接口。
        // 接口没有或不命中再退回页面嗅探——嗅探只能救正文里明文出现的
        // 流地址，网盘分享页靠 JS 拼地址，那部分只能靠 jx。
        final parsed = await VodParseService.resolve(
          url,
          parses: parses,
          headers: resolved.header,
        );
        if (!mounted) return;
        if (parsed != null) {
          url = parsed.url;
          headers = parsed.headers;
        } else {
          final sniffed = await VodSniffer.sniff(url, headers: resolved.header);
          if (!mounted) return;
          if (sniffed != null && sniffed.url.isNotEmpty) {
            url = sniffed.url;
            headers = sniffed.headers;
          } else {
            // 两者都拿不到仍交给播放器试一次：不少站点标 1 但地址能直连。
            ToastUtil.show(i18n('vod_play_needs_parser'));
          }
        }
      }

      // 播放页返回会直接清栈回首页，本页 dispose 时再 unpin 就晚了。
      // pin 自带 2 小时时限，足够覆盖一次观看，期间这部片不会被 LRU 挤掉。
      VodDetailCache.instance.pin(_cacheKey);
      openVodPlayback(
        context,
        title: '${detail.name} ${episode.name}'.trim(),
        url: url,
        cover: detail.pic,
        headers: headers,
      );
    } catch (error) {
      if (!mounted) return;
      // 只有一条线路且失败时，告诉用户这是上游片源问题，别让他反复重试。
      ToastUtil.show(_playableLines.length == 1
          ? i18n('vod_single_line_failed')
          : _messageOf(error));
    } finally {
      if (mounted) setState(() => _resolving = false);
    }
  }

  VodPlayLine? get _currentLine {
    final lines = _detail?.lines.where((line) => line.episodes.isNotEmpty).toList(growable: false);
    if (lines == null || lines.isEmpty) return null;
    final index = _lineIndex.clamp(0, lines.length - 1);
    return lines[index];
  }

  List<VodPlayLine> get _playableLines =>
      _detail?.lines.where((line) => line.episodes.isNotEmpty).toList(growable: false) ??
      const <VodPlayLine>[];

  @override
  Widget build(BuildContext context) {
    final tvTheme = context.tvTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeader(tvTheme),
        SizedBox(height: 20.ts(context)),
        Expanded(child: _buildBody(tvTheme)),
      ],
    );
  }

  Widget _buildHeader(TvThemeData tvTheme) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _menuInset.ts(context)),
      child: Row(
        children: [
          TvButton(
            title: i18n('vod_back'),
            icon: const Icon(Icons.arrow_back_rounded),
            iconPosition: TvIconPosition.left,
            size: TvButtonSize.medium,
            isSecondary: true,
            onTap: () => Navigator.of(context).maybePop(),
          ),
          SizedBox(width: 20.ts(context)),
          Expanded(
            child: Text(
              _detail?.name.isNotEmpty == true ? _detail!.name : widget.item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyles.t28.copyWith(
                fontWeight: FontWeight.w600,
                color: tvTheme.primaryTextColor,
                height: 1,
              ),
            ),
          ),
          if (_resolving)
            Padding(
              padding: EdgeInsets.only(left: 20.ts(context)),
              child: SizedBox(
                width: 26.ts(context),
                height: 26.ts(context),
                child: const CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          SizedBox(width: 20.ts(context)),
          Text(
            widget.site.name,
            style: AppTextStyles.t18.copyWith(color: tvTheme.secondaryTextColor),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(TvThemeData tvTheme) {
    if (_busy) {
      return const Center(child: CircularProgressIndicator());
    }
    final detail = _detail;
    if (detail == null) {
      return Padding(
        padding: EdgeInsets.all(_pagePadding.ts(context)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _error.isEmpty ? i18n('vod_detail_failed') : _error,
              style: AppTextStyles.t18.copyWith(color: tvTheme.secondaryTextColor),
            ),
            SizedBox(height: 20.ts(context)),
            TvButton(
              title: i18n('vod_retry'),
              size: TvButtonSize.small,
              isSecondary: true,
              onTap: _load,
            ),
          ],
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.only(left: _pagePadding.ts(context)),
          child: _buildPoster(detail),
        ),
        SizedBox(width: 28.ts(context)),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(right: _pagePadding.ts(context)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildMeta(detail, tvTheme),
                SizedBox(height: 12.ts(context)),
                if (detail.content.isNotEmpty)
                  Text(
                    detail.content,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyles.t16.copyWith(
                      color: tvTheme.secondaryTextColor,
                      height: 1.5,
                    ),
                  ),
                SizedBox(height: 18.ts(context)),
                if (_playableLines.length > 1) _buildLineTabs(tvTheme),
                if (_playableLines.length > 1) SizedBox(height: 12.ts(context)),
                Expanded(child: _buildEpisodes(tvTheme)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPoster(VodDetail detail) {
    final width = 240.ts(context);
    final inline = _inlineImage(detail.pic);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16.sp),
      child: SizedBox(
        width: width,
        height: width * 1.45,
        child: inline != null
            // 网盘配置中心把扫码登录的二维码塞在 vod_pic 里（data:image/base64）。
            // CachedNetworkImage 只认 http，会把内联图当坏链；这里直接解码内存图，
            // 并铺白底 + contain —— 二维码不能被裁切、也不能贴在深色背景上。
            ? Container(
                color: Colors.white,
                padding: EdgeInsets.all(10.ts(context)),
                child: Image.memory(
                  inline,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.none,
                ),
              )
            : detail.pic.isEmpty
                ? Container(color: Colors.black26, child: const Icon(Icons.movie_outlined, size: 48))
                : CachedNetworkImage(
                    imageUrl: detail.pic,
                    cacheManager: CustomImageCacheManager.instance,
                    memCacheWidth: 480,
                    fit: BoxFit.cover,
                    placeholder: (context, url) => Container(color: Colors.black26),
                    errorWidget: (context, url, error) =>
                        Container(color: Colors.black26, child: const Icon(Icons.movie_outlined, size: 48)),
                  ),
      ),
    );
  }

  /// 把 `data:image/...;base64,xxx` 解成内存图；不是内联图返回 null。
  static Uint8List? _inlineImage(String pic) {
    if (!pic.startsWith('data:image')) return null;
    final comma = pic.indexOf(',');
    if (comma < 0) return null;
    try {
      return base64Decode(pic.substring(comma + 1));
    } on FormatException {
      return null;
    }
  }

  Widget _buildMeta(VodDetail detail, TvThemeData tvTheme) {
    final parts = <String>[
      if (detail.year.isNotEmpty) detail.year,
      if (detail.area.isNotEmpty) detail.area,
      if (detail.remarks.isNotEmpty) detail.remarks,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          parts.join(' · '),
          style: AppTextStyles.t16.copyWith(color: tvTheme.secondaryTextColor),
        ),
        if (detail.actor.isNotEmpty || detail.director.isNotEmpty) ...[
          SizedBox(height: 6.ts(context)),
          Text(
            [
              if (detail.director.isNotEmpty) '${i18n('vod_director')}: ${detail.director}',
              if (detail.actor.isNotEmpty) '${i18n('vod_actor')}: ${detail.actor}',
            ].join('  '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyles.t16.copyWith(color: tvTheme.secondaryTextColor),
          ),
        ],
      ],
    );
  }

  Widget _buildLineTabs(TvThemeData tvTheme) {
    final lines = _playableLines;
    return SizedBox(
      height: 48.ts(context),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: lines.length,
        separatorBuilder: (_, __) => SizedBox(width: 10.ts(context)),
        itemBuilder: (context, index) {
          final selected = index == _lineIndex;
          return TvFocusable(
            onTap: () => setState(() => _lineIndex = index),
            builder: (context, isFocused, _) {
              final active = selected || isFocused;
              return Container(
                alignment: Alignment.center,
                padding: EdgeInsets.symmetric(horizontal: 18.ts(context)),
                decoration: BoxDecoration(
                  color: active
                      ? tvTheme.focusColor
                      : tvTheme.buttonSurface.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(12.sp),
                  border: Border.all(
                    color: isFocused
                        ? tvTheme.onFocusColor.withValues(alpha: 0.92)
                        : Colors.transparent,
                    width: 2.5.sp,
                  ),
                ),
                child: Text(
                  _lineLabel(lines[index].flag, index),
                  style: AppTextStyles.t16.copyWith(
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

  /// 线路名就是 TVBox 的 flag：常见 `m3u8`、`ckm3u8`、`kuyun`。个别站点的
  /// flag 是 `$$$` 分隔出来的一串乱码，退化成一号线路二号线路更好读。
  String _lineLabel(String flag, int index) {
    final text = flag.trim();
    if (text.isEmpty || text.length > 12) return i18n('vod_line_n', args: {'n': '${index + 1}'});
    return text;
  }

  Widget _buildEpisodes(TvThemeData tvTheme) {
    final line = _currentLine;
    if (line == null) {
      return Align(
        alignment: Alignment.topLeft,
        child: Text(
          _error.isEmpty ? i18n('vod_detail_no_episodes') : _error,
          style: AppTextStyles.t18.copyWith(color: tvTheme.secondaryTextColor),
        ),
      );
    }
    return GridView.builder(
      padding: EdgeInsets.only(bottom: 24.ts(context)),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 7,
        mainAxisSpacing: 12.ts(context),
        crossAxisSpacing: 12.ts(context),
        childAspectRatio: 2.2,
      ),
      itemCount: line.episodes.length,
      itemBuilder: (context, index) {
        final episode = line.episodes[index];
        // 选集格子是这一页最常按的控件，原来聚焦时只有默认缩放，
        // 一屏几十个格子根本看不出光标停在哪一集。
        return TvFocusable(
          onTap: () => _play(episode),
          builder: (context, isFocused, _) => Container(
            alignment: Alignment.center,
            padding: EdgeInsets.symmetric(horizontal: 8.ts(context)),
            decoration: BoxDecoration(
              color: isFocused
                  ? tvTheme.focusColor
                  : tvTheme.buttonSurface.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(12.sp),
              border: Border.all(
                color: isFocused
                    ? tvTheme.onFocusColor.withValues(alpha: 0.92)
                    : Colors.transparent,
                width: 2.5.sp,
              ),
            ),
            child: Text(
              episode.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyles.t16.copyWith(
                color: isFocused ? Colors.white : tvTheme.primaryTextColor,
                fontWeight: isFocused ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        );
      },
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
