/// 音乐板块里的一首曲目。
///
/// 当前版本使用内置示例歌单；`url` 直接交给 NativePlayer，空 `keyHex`
/// 表示明文音频。后续接入真实接口时只需替换 [MusicCatalog] 的数据来源，
/// 页面与播放器不需要改动。
class MusicTrack {
  const MusicTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.url,
  });

  final String id;
  final String title;
  final String artist;
  final String album;
  final String url;
}
