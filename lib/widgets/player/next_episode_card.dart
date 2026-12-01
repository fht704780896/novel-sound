import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'player_cover.dart';
import 'player_video_layout.dart';

/// 横屏右下角「下一集」预告卡：16:9 封面卡，只露出左半在屏内（B站横屏同款；
/// 番茄官方横屏没有这一项），点击切到下一集。
///
/// 从 `_VideoPlayerChromeState._nextEpisodeCard` 拆出为无状态 widget：只接收
/// 已算好的尺寸/状态值和回调，不读播放器私有字段，也不碰自动隐藏定时器。
class NextEpisodeCard extends StatelessWidget {
  const NextEpisodeCard({
    super.key,
    required this.window,
    required this.insets,
    required this.currentIndex,
    required this.episodeCount,
    required this.fillScreen,
    required this.coverUrl,
    required this.videoSize,
    required this.fullScreen,
    required this.landscapeTopBarHeight,
    required this.landscapeLockShown,
    required this.onSelectEpisode,
  });

  final Size window;
  final EdgeInsets insets;
  final int currentIndex;
  final int episodeCount;
  final bool fillScreen;
  final String coverUrl;
  final Size videoSize;
  final bool fullScreen;
  final double landscapeTopBarHeight;
  final bool landscapeLockShown;
  final Future<void> Function(int index) onSelectEpisode;

  @override
  Widget build(BuildContext context) {
    final next = currentIndex + 1;
    if (next >= episodeCount) return const SizedBox.shrink();
    final video = PlayerVideoLayout.calculate(
      window: window,
      insets: insets,
      videoSize: videoSize,
      fit: PlayerVideoLayout.fitFor(
        fillScreen: fillScreen,
        fullScreen: fullScreen,
      ),
      fullScreen: fullScreen,
    ).video;
    // 顶栏（`insets.top + 行高`）与底条（`insets.bottom + 150`）占掉上下两截。
    // 行高与 `_topBar` 同源：大字号下顶栏会变高，卡片不能让进它的渐变里。
    final top = insets.top + landscapeTopBarHeight;
    final bottom = insets.bottom + 150;
    final bandHeight = window.height - top - bottom;
    // 「放不下就不画」的唯一门在下面两条分支里（无锁分支 48dp，锁分支按锁底
    // 余量判），这里不再另设一道更松的阈值。
    // 底条里「计时间」那一行只在左侧有字，右侧整段是空的：卡片可以压到
    // 进度条上沿（`height - 84`）为止，只留 6dp 呼吸，不去碰进度条本身。
    // 这样锁下方 42dp 的空间能用满到 66dp，16:9 卡高才不至于太短。
    final cardBottomLimit = window.height - insets.bottom - 84;
    // 锁按钮钉在右缘垂直中点（48dp），**位置不动**；卡片排在它正下方。
    final lockTop = math.max(insets.top, (window.height - 48) / 2);
    final double cardTop;
    final double height;
    if (landscapeLockShown) {
      cardTop = lockTop + 48 + 6;
      final available = cardBottomLimit - cardTop;
      // 锁下方塞不下「图 + 两行字」时宁可不摆，也不挤成一条缝。
      if (available < 48) return const SizedBox.shrink();
      // 空间不足就等比缩小（48–72dp），两行字始终完整。
      height = available.clamp(48.0, 72.0);
    } else {
      // 中间带连一张 48dp 的卡都放不下（大字号 + 极扁窗口）：宁可不画，
      // 也不给一张低于最小触控尺寸、比例被压扁的卡。
      if (bandHeight < 48) return const SizedBox.shrink();
      height = (bandHeight - 16).clamp(48.0, 72.0);
      cardTop = top + (bandHeight - height) / 2;
    }
    // 卡片是 16:9 的横框：封面是竖版剧照，`cover` 按宽度铺满后纵向只能露出
    // 约 1/3（9:16 的图放进 16:9 的框，可见高度 = 卡高的 1/3 左右），高度
    // 决定宽度，不再拉成横跨画面的长条。
    //
    // 右黑边宽度只用来给卡片限宽：黑边够宽（竖版片源）时不超过它；太窄
    // （16:9/更宽的片源）时按 200dp 封顶，卡片叠在画面右缘内侧。位置本身
    // 与黑边无关——见下面的 `right`（恒定推出半宽）。
    final bandWidth = window.width - insets.right - video.right;
    final maxWidth = bandWidth >= 96 ? bandWidth : 200.0;
    // 右半出屏后可见/可点的只有左半：宽度下限按「可见 ≥48dp」反推（≥96dp），
    // 空间极端时宁可略扁一点，也不做 44dp 的迷你热区。
    final width = math.max(96.0, math.min(height * 16 / 9, maxWidth));
    // 只留左半在屏内：`right` 是「距右缘的内缩量」，取负值才会把卡片推出
    // 右边缘半个宽度——右半溢出屏幕，露出的左半截仍带「下一集/第X集」。
    // 再让开右侧挖孔（`insets.right`）：挖孔区不承载可见内容，露出的半截
    // 要落在它左边，否则挖孔机型上会有 24–32dp 内容被切在孔里。
    // 纵向与锁定按钮的相对位置不变（仍排在它正下方）。
    final right = insets.right - width / 2;
    return Positioned(
      top: cardTop,
      right: right,
      width: width,
      height: height,
      child: Semantics(
        button: true,
        // 读屏要把「第N集」念出来：卡片上真正的信息是集数，不是「下一集」。
        label: '下一集，第${next + 1}集',
        // `excludeSemantics` 会丢掉子树的全部语义（含 GestureDetector 的
        // tap action），所以激活动作必须挂在 Semantics 自己身上，否则读屏
        // 能聚焦却点不动。
        onTap: () => unawaited(onSelectEpisode(next)),
        excludeSemantics: true,
        child: GestureDetector(
          key: const ValueKey('landscape-next-card'),
          behavior: HitTestBehavior.opaque,
          onTap: () => unawaited(onSelectEpisode(next)),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // 只露出封面 1/3：把图按「三倍卡高」铺进去、整体上移一个
                // 卡高，窗口正好切在中间那 1/3 上。竖版海报、横版横图都成立
                // （`cover` 先按三倍高度装填，再被卡片窗口裁掉上下两截）。
                Positioned(
                  left: 0,
                  right: 0,
                  top: -height,
                  height: height * 3,
                  child: PlayerCover(url: coverUrl),
                ),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [.45, 1],
                      colors: [Colors.transparent, Color(0xE6000000)],
                    ),
                  ),
                ),
                Positioned(
                  left: 6,
                  // 只排进屏的可见左半（另一半在屏外）：elision 才会落在
                  // 屏内。大字号下「第100集」会被省略号规整截断，而不是被
                  // 屏幕边缘硬切掉半个字。
                  right: width / 2 + 6,
                  bottom: 6,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        '下一集',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          height: 1.1,
                          color: Color(0xCCFFFFFF),
                        ),
                      ),
                      const SizedBox(height: 1),
                      // 极矮带里可见文字列只剩约 36dp：让集数等比缩到放得下，
                      // 而不是把「第100集」省略成「第…」。
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '第${next + 1}集',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            height: 1.2,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
