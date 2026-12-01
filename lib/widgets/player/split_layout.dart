import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../home/home_design.dart';
import 'player_video_layout.dart';

/// 分屏分隔条：竖屏上下拖改视频盒高度，横屏左右拖改视频宽度；点一下
/// 收起整个下半区/右侧栏，把画面留成整屏。
///
/// 从 `_VideoPlayerChromeState._splitDivider` 拆出：纯布局 + 回调，不含任何
/// 播放器状态，也不读拖动比例——比例读写仍由调用方的接线完成。
class SplitDivider extends StatelessWidget {
  const SplitDivider({
    super.key,
    required this.vertical,
    required this.extent,
    required this.fallback,
    required this.palette,
    required this.onCollapse,
    required this.onDrag,
  });

  final bool vertical;
  final double extent;
  final double fallback;
  final HomePalette palette;
  final VoidCallback onCollapse;
  final void Function(
    double delta,
    double extent,
    double fallback, {
    required bool sideBySide,
  })
  onDrag;

  @override
  Widget build(BuildContext context) {
    final handle = Container(
      width: vertical ? 42 : 4,
      height: vertical ? 4 : 42,
      decoration: BoxDecoration(
        color: palette.muted.withValues(alpha: .6),
        borderRadius: BorderRadius.circular(2),
      ),
    );
    return GestureDetector(
      key: const ValueKey('player-split-divider'),
      behavior: HitTestBehavior.opaque,
      onTap: onCollapse,
      onVerticalDragUpdate: vertical
          ? (details) => onDrag(
              details.delta.dy,
              extent,
              fallback,
              sideBySide: !vertical,
            )
          : null,
      onHorizontalDragUpdate: vertical
          ? null
          : (details) => onDrag(
              details.delta.dx,
              extent,
              fallback,
              sideBySide: !vertical,
            ),
      child: Semantics(
        label: vertical ? '上下拖动调整分屏比例，点击收起' : '左右拖动调整分屏比例，点击收起',
        child: MouseRegion(
          cursor: vertical
              ? SystemMouseCursors.resizeRow
              : SystemMouseCursors.resizeColumn,
          child: SizedBox(
            height: vertical
                ? PlayerVideoLayout.splitDividerExtent
                : double.infinity,
            width: vertical
                ? double.infinity
                : PlayerVideoLayout.splitDividerExtent,
            child: Center(child: handle),
          ),
        ),
      ),
    );
  }
}
