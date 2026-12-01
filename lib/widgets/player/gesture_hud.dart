import 'package:material_ui/material_ui.dart';

/// 分屏视频盒上下滑手势的作用对象。
enum GestureKind { brightness, volume }

/// 手势 HUD 的状态：类型 + 当前档位（0..1）。
class GestureHudState {
  const GestureHudState(this.kind, this.value, {this.unavailable = false});

  final GestureKind kind;
  final double value;

  /// 原生读不到设备档位（Activity 未附着等）。此时手势无法生效，HUD 改成
  /// 「暂不可用」，不能让用户以为滑动被吞了。
  final bool unavailable;
}

/// 上下滑亮度/音量的档位 HUD：纯展示 [GestureHudState]，不含任何播放器状态。
///
/// 从 `_VideoPlayerChromeState._gestureHudOverlay` 拆出；亮度/音量的档位
/// 归一化与下发仍在调用方的接线里（`_applyGestureLevel` / `PlaybackGestureLevels`）。
class GestureHudOverlay extends StatelessWidget {
  const GestureHudOverlay({super.key, required this.state});

  final GestureHudState state;

  @override
  Widget build(BuildContext context) {
    final brightness = state.kind == GestureKind.brightness;
    final unavailable = state.unavailable;
    return IgnorePointer(
      child: Align(
        alignment: Alignment.center,
        child: Container(
          key: const ValueKey('player-gesture-hud'),
          width: 168,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xCC000000),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    unavailable
                        ? Icons.error_outline_rounded
                        : brightness
                        ? Icons.brightness_6_rounded
                        : Icons.volume_up_rounded,
                    size: 18,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    unavailable
                        ? (brightness ? '亮度不可用' : '音量不可用')
                        : (brightness ? '亮度' : '音量'),
                    key: ValueKey(
                      unavailable
                          ? 'player-gesture-unavailable'
                          : 'player-gesture-label',
                    ),
                    style: const TextStyle(fontSize: 12, color: Colors.white),
                  ),
                  const Spacer(),
                  Text(
                    unavailable ? '--' : '${(state.value * 100).round()}%',
                    key: const ValueKey('player-gesture-percent'),
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: unavailable ? 0 : state.value,
                  minHeight: 3,
                  backgroundColor: const Color(0x4DFFFFFF),
                  valueColor: AlwaysStoppedAnimation<Color>(
                    unavailable
                        ? const Color(0x66FFFFFF)
                        : const Color(0xFFFA6725),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
