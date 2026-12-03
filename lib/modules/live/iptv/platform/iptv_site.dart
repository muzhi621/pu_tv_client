import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/modules/live/iptv/data/database.dart';

/// 部分订阅把地址写成 `http://127.0.0.1:1/proxy?yds=xxx&url=<真实地址>`：
/// 那是给某个盒子上的本地代理用的占位写法，普通设备连 127.0.0.1 必然失败。
/// 只在播放映射这一层解包，不改数据库里的原始行，源站哪天修好了也不受影响。
String iptvPlayableUrl(String raw) {
  final text = raw.trim();
  final uri = Uri.tryParse(text);
  if (uri == null) return text;
  final host = uri.host.toLowerCase();
  if (host != '127.0.0.1' && host != 'localhost' && host != '::1') return text;
  // Uri.queryParameters 已经做过 percent-decoding，不需要再 decode 一次。
  final inner = uri.queryParameters['url']?.trim() ?? '';
  return inner.startsWith('http://') || inner.startsWith('https://') ? inner : text;
}

class IptvSite implements LiveSite, LiveSiteRecordRoomResolver {
  @override
  String id = Sites.iptvSite;

  @override
  String name = i18n('network');

  String defaultAvatar =
      "https://img95.699pic.com/xsj/0q/x6/7p.jpg%21/fw/700/watermark/url/L3hzai93YXRlcl9kZXRhaWwyLnBuZw/align/southeast";

  /// The subtitle a channel card shows: the group the channel was filed under,
  /// which is the source label a TV viewer expects, or the playlist's own name
  /// when it ships no groups so the line is never blank.
  static String _sourceLabel(String? group, String fallback) {
    final value = group?.trim() ?? '';
    return value.isEmpty ? fallback : value;
  }

  /// Provider display names by id. The system hot list is imported from a file
  /// called `hot`, which is not a name a viewer should read on a card.
  Future<Map<String, String>> _providerNames() async {
    final providers = await DbService.to.db.getAllProviders();
    return {
      for (final provider in providers)
        provider.id: provider.id == FileUtils.systemHotProviderId || provider.name == 'hot'
            ? i18n('hot')
            : provider.name,
    };
  }

  /// Global IPTV request headers under the channel's own directives: a channel
  /// that carries its own UA/Referer/Cookie keeps them; a channel with none
  /// still plays with the configured ones instead of bare defaults.
  static Map<String, String> _channelHeaders(Map<String, String>? channelHeaders) {
    final settings = SettingsService.to.iptvState;
    final customUa = settings.customIptvUserAgent.trim();
    final referer = settings.customIptvReferer.trim();
    final cookie = settings.customIptvCookie.trim();
    return Map.unmodifiable(<String, String>{
      if (customUa.isNotEmpty) 'user-agent': customUa,
      if (referer.isNotEmpty) 'referer': referer,
      if (cookie.isNotEmpty) 'cookie': cookie,
      ...?channelHeaders,
    });
  }

  @override
  Future<List<LiveCategory>> getCategores(int page, int pageSize) async {
    final db = DbService.to.db;
    final providers = await db.getAllProviders();

    // One query for every visible channel, then group in memory: issuing a query
    // per provider scales badly once several playlists are installed.
    final channelsByProvider = <String, List<Channel>>{};
    for (final channel in await db.getAllVisibleChannels()) {
      (channelsByProvider[channel.providerId] ??= []).add(channel);
    }

    final categoryTypes = <LiveCategory>[];
    for (final provider in providers) {
      if (provider.id == FileUtils.systemHotProviderId || provider.name == 'hot') {
        continue;
      }
      final channels = channelsByProvider[provider.id];
      if (channels == null || channels.isEmpty) continue;
      categoryTypes.add(
        LiveCategory(
          id: provider.id,
          name: provider.name,
          children: [
            for (final ch in channels)
              LiveArea(
                areaId: ch.id,
                areaName: ch.name,
                areaPic: ch.tvgLogo ?? '',
                typeName: provider.name,
                areaType: provider.id,
                platform: Sites.iptvSite,
              ),
          ],
        ),
      );
    }
    return categoryTypes;
  }

  // =========================================================
  // Channels inside a category.
  // =========================================================

  @override
  Future<List<LiveRoom>> getCategoryRooms(LiveArea category, {int page = 1, int pageSize = 30}) async {
    final db = DbService.to.db;
    final items = <LiveRoom>[];

    final ch = await db.getChannelById(category.areaId);
    if (ch == null) return [];

    items.add(roomOf(ch, sourceLabel: _sourceLabel(ch.groupTitle, category.typeName)));

    return items;
  }

  /// 数据库频道行 → 可播放房间。
  ///
  /// 播放页的换台列表（同一节目源的全部频道）也走这里：同一频道在目录卡片、
  /// 左侧列表和换台后的会话里必须是同一份映射，否则封面 / 请求头 / 回看参数
  /// 会随入口不同而变。
  LiveRoom roomOf(Channel ch, {String? sourceLabel}) => LiveRoom(
    roomId: ch.id,
    title: ch.name,
    nick: sourceLabel ?? _sourceLabel(ch.groupTitle, ''),
    cover: ch.tvgLogo ?? '',
    area: ch.groupTitle ?? '',
    watching: '',
    avatar: defaultAvatar,
    status: true,
    liveStatus: LiveStatus.live,
    platform: Sites.iptvSite,
    link: iptvPlayableUrl(ch.streamUrl),
    data: iptvPlayableUrl(ch.streamUrl),
    catchUpMode: ch.catchupMode,
    catchUpSource: ch.catchupSource,
    catchUpDays: ch.catchupDays,
    catchUpCorrectionHours: ch.catchupCorrectionHours,
    httpHeaders: _channelHeaders(HttpHeaderPolicy.decode(ch.httpHeadersJson)),
  );

  // =========================================================
  // Room details.
  // =========================================================

  @override
  Future<LiveRoom> getRoomDetail(LiveRoom room) async {
    final roomId = room.roomId;
    final db = DbService.to.db;
    final channel = await db.getChannelById(roomId);
    if (channel == null) {
      // 频道表里查不到：点播伪房间（openVodPlayback 的 `vod-标题-地址` 种子）
      // 和已删除频道都走这里。调用方带来的房间就是现有最准确的信息——种子
      // 房间的 data 就是已解析好的点播地址，绝不能造一个 `data: roomId` 的
      // 壳去覆盖它：withHintFallbackFrom 的「payload 以应答为准」会把伪 id
      // 当播放地址喂给播放器（报错表现为 "Last attempt: vod-… on mpv"）。
      final dynamic payload = room.data;
      final bool hasPayload = payload != null &&
          payload is! Exception &&
          payload.toString().trim().isNotEmpty;
      if (hasPayload) return room;
      // 调用方本身没有播放载荷：如实报告「查不到」，壳不携带伪地址，
      // data 留空让上层走「无可播清晰度」而不是把 id 当 URL 播。
      return LiveRoom(
        cover: '',
        watching: '',
        roomId: roomId,
        area: '',
        title: '',
        nick: '',
        avatar: defaultAvatar,
        introduction: '',
        notice: '',
        status: true,
        liveStatus: LiveStatus.live,
        platform: Sites.iptvSite,
        link: '',
        data: null,
      );
    }
    return _buildLiveRoom(channel);
  }

  @override
  Future<LiveRoom> getRoomDetailForRecording(LiveRoom room) {
    // Imported channels already store their playback URL as room data. The
    // database lookup is authoritative and does not use a presentation
    // fallback, so the same loader is the strict recording contract.
    return getRoomDetail(room);
  }

  LiveRoom _buildLiveRoom(Channel channel) {
    return LiveRoom(
      roomId: channel.id,
      title: channel.name,
      nick: channel.tvgName ?? channel.name,
      cover: channel.tvgLogo ?? '',
      area: channel.groupTitle ?? '',
      watching: '',
      avatar: defaultAvatar,
      status: true,
      liveStatus: LiveStatus.live,
      platform: Sites.iptvSite,
      link: iptvPlayableUrl(channel.streamUrl),
      data: iptvPlayableUrl(channel.streamUrl),
      catchUpMode: channel.catchupMode,
      catchUpSource: channel.catchupSource,
      catchUpDays: channel.catchupDays,
      catchUpCorrectionHours: channel.catchupCorrectionHours,
      httpHeaders: _channelHeaders(HttpHeaderPolicy.decode(channel.httpHeadersJson)),
    );
  }

  // =========================================================
  // Recommendations (popular).
  // =========================================================

  @override
  Future<List<LiveRoom>> getRecommendRooms({int page = 1, int pageSize = 30}) async {
    var channels = await IptvRepository().getChannels(FileUtils.systemHotProviderId);
    if (channels.isEmpty) {
      await AutoSyncScheduler.instance.loadHotResources();
    }
    channels = await IptvRepository().getChannels(FileUtils.systemHotProviderId);
    final providerNames = await _providerNames();
    final items = <LiveRoom>[];
    for (final ch in channels) {
      items.add(
        LiveRoom(
          roomId: ch.id,
          title: ch.name,
          nick: _sourceLabel(ch.groupTitle, providerNames[ch.providerId] ?? ''),
          cover: ch.tvgLogo ?? '',
          area: ch.groupTitle ?? '',
          watching: '',
          avatar: defaultAvatar,
          introduction: ch.name,
          notice: '',
          status: true,
          liveStatus: LiveStatus.live,
          platform: Sites.iptvSite,
          link: iptvPlayableUrl(ch.streamUrl),
          data: iptvPlayableUrl(ch.streamUrl),
          catchUpMode: ch.catchupMode,
          catchUpSource: ch.catchupSource,
          catchUpDays: ch.catchupDays,
          catchUpCorrectionHours: ch.catchupCorrectionHours,
          httpHeaders: _channelHeaders(ch.httpHeaders),
        ),
      );
    }

    return items;
  }

  // =========================================================
  // Playback quality.
  // =========================================================

  @override
  Future<List<LivePlayQuality>> getPlayQualites({required LiveRoom detail}) async {
    final url = detail.data?.toString().trim() ?? '';
    if (url.isEmpty) return const <LivePlayQuality>[];
    return [
      LivePlayQuality(quality: i18n('default_option'), id: 'default', sort: 1, data: <String>[url]),
    ];
  }

  // =========================================================
  // Playback address.
  // =========================================================

  @override
  Future<List<String>> getPlayUrls({required LiveRoom detail, required LivePlayQuality quality}) async {
    final data = quality.data;
    if (data is! List) return const <String>[];
    return data.map((item) => item.toString().trim()).where((url) => url.isNotEmpty).toList(growable: false);
  }

  // =========================================================
  // Danmaku.
  // =========================================================

  @override
  LiveDanmaku getDanmaku() => EmptyDanmaku();

  // =========================================================
  // Live status.
  // =========================================================

  @override
  Future<bool> getLiveStatus(LiveRoom room) async {
    return true;
  }

  // =========================================================
  // Super chat.
  // =========================================================

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({required String roomId}) async {
    return [];
  }

  // =========================================================
  // Search anchors.
  // =========================================================

  @override
  Future<List<LiveAnchorItem>> searchAnchors(String keyword, {int page = 1, int pageSize = 30}) async {
    return [];
  }

  // =========================================================
  // Search channels.
  // =========================================================

  @override
  Future<List<LiveRoom>> searchRooms(String keyword, {int page = 1, int pageSize = 30}) async {
    final db = DbService.to.db;
    if (keyword.trim().isEmpty) return [];
    final matched = await db.searchChannelsByName(keyword);
    final providerNames = await _providerNames();
    final items = matched.map((ch) {
      return LiveRoom(
        roomId: ch.id,
        title: ch.name,
        nick: _sourceLabel(ch.groupTitle, providerNames[ch.providerId] ?? ''),
        cover: ch.tvgLogo ?? '',
        area: ch.groupTitle ?? '',
        watching: '',
        avatar: defaultAvatar,
        status: true,
        liveStatus: LiveStatus.live,
        platform: Sites.iptvSite,
        link: iptvPlayableUrl(ch.streamUrl),
        data: iptvPlayableUrl(ch.streamUrl),
        catchUpMode: ch.catchupMode,
        catchUpSource: ch.catchupSource,
        catchUpDays: ch.catchupDays,
        catchUpCorrectionHours: ch.catchupCorrectionHours,
        httpHeaders: _channelHeaders(HttpHeaderPolicy.decode(ch.httpHeadersJson)),
      );
    }).toList();
    return items;
  }
}
