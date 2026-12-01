import 'package:material_ui/material_ui.dart';

/// 官方更多面板的开关行：整行可点、Switch 自身由行承担点击
/// （官方的 `SwitchButtonV2` 都调用 `setClickable(false)`）。
///
/// 从 `_VideoPlayerChromeState._sheetSwitch` 拆出：纯展示 + `onChanged` 回调，
/// 不含任何播放器状态。
class SheetSwitch extends StatelessWidget {
  const SheetSwitch({
    super.key,
    required this.rowKey,
    required this.switchKey,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String rowKey;
  final String switchKey;
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: ValueKey(rowKey),
    behavior: HitTestBehavior.opaque,
    onTap: () => onChanged(!value),
    child: Row(
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 14, color: Color(0xFF1B1B1B)),
        ),
        const Spacer(),
        Switch(key: ValueKey(switchKey), value: value, onChanged: onChanged),
      ],
    ),
  );
}
