import 'package:flutter/material.dart';
import '../theme/app_radius.dart';
import '../theme/app_spacing.dart';
import '../theme/app_typography.dart';

/// Thanh phân trang chuẩn B2B SaaS cho các bảng `DataTable` lớn,
/// đảm bảo chỉ render số dòng cố định trên mỗi khung hình (60/120 FPS)
/// và co giãn an toàn không tràn ở mọi độ rộng.
class AppTablePaginationBar extends StatelessWidget {
  final int totalItems;
  final int currentPage;
  final int pageSize;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<int>? onPageSizeChanged;
  final List<int> pageSizeOptions;

  const AppTablePaginationBar({
    super.key,
    required this.totalItems,
    required this.currentPage,
    required this.pageSize,
    required this.onPageChanged,
    this.onPageSizeChanged,
    this.pageSizeOptions = const [20, 25, 50, 100],
  });

  @override
  Widget build(BuildContext context) {
    if (totalItems <= 0) return const SizedBox.shrink();

    final colorScheme = Theme.of(context).colorScheme;
    final totalPages = (totalItems / pageSize).ceil().clamp(1, 999999);
    final safePage = currentPage.clamp(0, totalPages - 1);
    final start = safePage * pageSize + 1;
    final end = ((safePage + 1) * pageSize).clamp(1, totalItems);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(color: colorScheme.outlineVariant),
        ),
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          Text(
            'Hiển thị $start–$end / $totalItems dòng',
            style: context.bodySmall
                ?.copyWith(color: colorScheme.onSurfaceVariant)
                .tabularFigures(),
          ),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              if (onPageSizeChanged != null) ...[
                Text(
                  'Số dòng:',
                  style: context.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: colorScheme.surface,
                    borderRadius: AppRadius.r8,
                    border: Border.all(color: colorScheme.outlineVariant),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      value: pageSizeOptions.contains(pageSize)
                          ? pageSize
                          : pageSizeOptions.first,
                      isDense: true,
                      items: pageSizeOptions
                          .map(
                            (size) => DropdownMenuItem<int>(
                              value: size,
                              child: Text(
                                '$size',
                                style: context.bodySmall?.tabularFigures(),
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val != null) onPageSizeChanged!(val);
                      },
                    ),
                  ),
                ),
                AppSpacing.w4,
              ],
              Text(
                'Trang ${safePage + 1}/$totalPages',
                style: context.labelMedium
                    ?.copyWith(fontWeight: FontWeight.w600)
                    .tabularFigures(),
              ),
              IconButton(
                tooltip: 'Trang trước',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.chevron_left_rounded),
                onPressed: safePage > 0
                    ? () => onPageChanged(safePage - 1)
                    : null,
              ),
              IconButton(
                tooltip: 'Trang sau',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.chevron_right_rounded),
                onPressed: safePage + 1 < totalPages
                    ? () => onPageChanged(safePage + 1)
                    : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
