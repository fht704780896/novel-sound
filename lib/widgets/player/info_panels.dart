import 'package:material_ui/material_ui.dart';

import '../../models/audio_extra.dart';

/// 原著书卡（官方截图第二十二轮）：深色圆角条，白色小方徽 + 深色书本
/// 图标 + 「原著《书名》」14sp bold 白 + 8×16dp 右箭头（`info_arrow`），
/// 点击进原著详情页（`/related` kind=book，audio 页同一条跳转链路）。
///
/// 从 `_VideoPlayerChromeState._originalBookCard` 拆出为无状态 widget：只接收
/// 书卡数据与 `onOpenOriginalBook` 回调，不读播放器私有字段。
class OriginalBookCard extends StatelessWidget {
  const OriginalBookCard({
    super.key,
    required this.book,
    required this.onOpenOriginalBook,
    this.edgeToEdge = false,
  });

  final RelatedWork book;
  final VoidCallback? onOpenOriginalBook;
  final bool edgeToEdge;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: GestureDetector(
      key: const ValueKey('player-original-book'),
      onTap: onOpenOriginalBook,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 44,
        padding: EdgeInsets.symmetric(horizontal: edgeToEdge ? 16 : 12),
        decoration: BoxDecoration(
          color: edgeToEdge
              ? const Color(0xFF1C1C1C)
              : const Color(0x14FFFFFF),
          borderRadius: edgeToEdge
              ? const BorderRadius.vertical(bottom: Radius.circular(12))
              : BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Container(
              width: 20,
              height: 20,
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.all(Radius.circular(5)),
              ),
              child: const Icon(
                Icons.menu_book_rounded,
                size: 13,
                color: Color(0xFF1B1B1B),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '原著《${book.title}》',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 8,
              height: 16,
              child: Image.asset(
                'assets/images/drama/info_arrow.webp',
                fit: BoxFit.contain,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
