import '../models/music_track.dart';

/// 内置示例歌单。
///
/// 这些是公开可用的示例音频（SoundHelix），不是番茄畅听的版权曲库：
/// 当前仓库没有该服务的授权接口，先把板块和播放链路搭起来。要接真实
/// 曲库时，把这个类换成 API 数据源即可，[MusicTrack] 的字段保持不变。
class MusicCatalog {
  static const List<MusicTrack> tracks = [
    MusicTrack(
      id: 'sample-1',
      title: '示例曲目 一',
      artist: 'SoundHelix',
      album: '示例歌单',
      url: 'https://www.soundhelix.com/examples/mp3/SoundHelix-Song-1.mp3',
    ),
    MusicTrack(
      id: 'sample-2',
      title: '示例曲目 二',
      artist: 'SoundHelix',
      album: '示例歌单',
      url: 'https://www.soundhelix.com/examples/mp3/SoundHelix-Song-2.mp3',
    ),
    MusicTrack(
      id: 'sample-3',
      title: '示例曲目 三',
      artist: 'SoundHelix',
      album: '示例歌单',
      url: 'https://www.soundhelix.com/examples/mp3/SoundHelix-Song-3.mp3',
    ),
    MusicTrack(
      id: 'sample-4',
      title: '示例曲目 四',
      artist: 'SoundHelix',
      album: '示例歌单',
      url: 'https://www.soundhelix.com/examples/mp3/SoundHelix-Song-4.mp3',
    ),
  ];
}
