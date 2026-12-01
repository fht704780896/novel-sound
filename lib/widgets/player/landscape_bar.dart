import 'package:material_ui/material_ui.dart';

/// 官方横屏文字/图标阴影（`c0i`/`c0h`：`@color/da`=#33000000，dx/dy 1、
/// 半径 1）。
const landShadow = Shadow(
  color: Color(0x33000000),
  offset: Offset(1, 1),
  blurRadius: 1,
);

/// 横屏横排里的文字按钮。[minSize] 是命中区下限：横屏底条给 40，
/// 分屏紧凑条只有 32 高，必须传 32 才不会撑破那一行。
///
/// 从 `_VideoPlayerChromeState._landText` 拆出：纯展示 + `onPressed` 回调。
class LandText extends StatelessWidget {
  const LandText({
    super.key,
    required this.keyValue,
    required this.label,
    required this.onPressed,
    this.minSize = 40,
  });

  final String keyValue;
  final String label;
  final VoidCallback onPressed;
  final double minSize;

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: ValueKey(keyValue),
    behavior: HitTestBehavior.opaque,
    onTap: onPressed,
    child: ConstrainedBox(
      constraints: BoxConstraints(minWidth: minSize, minHeight: minSize),
      child: Align(
        widthFactor: 1,
        child: Text(
          label,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: Colors.white,
            shadows: [landShadow],
          ),
        ),
      ),
    ),
  );
}

/// 横屏底条的图标按钮（播放/下一集等）。从 `_VideoPlayerChromeState._landIconButton`
/// 拆出：纯展示 + `onPressed` 回调。
class LandIconButton extends StatelessWidget {
  const LandIconButton({
    super.key,
    required this.keyValue,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.minSize = 32,
  });

  final String keyValue;
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final double minSize;

  @override
  Widget build(BuildContext context) => IconButton(
    key: ValueKey(keyValue),
    tooltip: tooltip,
    onPressed: onPressed,
    padding: EdgeInsets.zero,
    constraints: BoxConstraints(minWidth: minSize, minHeight: minSize),
    color: Colors.white,
    iconSize: 32,
    icon: Icon(icon, shadows: const [landShadow]),
  );
}

/// 横屏顶栏的两行标题：剧名与集数同行（剧名加粗），第二行给集数与
/// 连载状态——都是已有数据，不新拉接口。
///
/// 从 `_VideoPlayerChromeState._landscapeTitle` 拆出：纯展示，只接收已算好的
/// 文案与状态。
class LandscapeTitle extends StatelessWidget {
  const LandscapeTitle({
    super.key,
    required this.episodeCount,
    required this.seriesStatus,
    required this.completeCatalogue,
    required this.seriesTitle,
    required this.episodeNumberLabel,
  });

  final int episodeCount;
  final String? seriesStatus;
  final bool completeCatalogue;
  final String seriesTitle;
  final String episodeNumberLabel;

  @override
  Widget build(BuildContext context) {
    final meta = [
      if (completeCatalogue && episodeCount > 1) '全$episodeCount集',
      if (seriesStatus != null && seriesStatus!.isNotEmpty) seriesStatus!,
    ].join(' · ');
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$seriesTitle｜$episodeNumberLabel',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 15,
            height: 1.2,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (meta.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            meta,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0x99FFFFFF),
              fontSize: 11.5,
              height: 1.2,
            ),
          ),
        ],
      ],
    );
  }
}
