import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/router/route_names.dart';
import '../../../core/theme/app_radius.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/widgets/app_glass.dart';
import '../../../data/providers/resident_apartment_provider.dart';

/// Widget chọn căn hộ (Apartment Switcher) hiển thị trên header trang chủ cư dân.
class ApartmentSwitcherChip extends ConsumerWidget {
  final bool onDarkBackground;

  const ApartmentSwitcherChip({super.key, this.onDarkBackground = true});

  void _showApartmentSelectionSheet(
    BuildContext context,
    WidgetRef ref,
    List<Map<String, dynamic>> apartments,
    String? currentSelectedId,
  ) {
    HapticFeedback.lightImpact();
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Theme.of(ctx).colorScheme.outlineVariant,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          'Chọn căn hộ quản lý',
                          overflow: TextOverflow.ellipsis,
                          style: context.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: () {
                          Navigator.pop(ctx);
                          context.push(AppRoutes.residentLinkRequest);
                        },
                        icon: const Icon(Icons.add, size: 18),
                        label: Text('Thêm căn hộ', style: context.labelMedium),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: apartments.length,
                    separatorBuilder: (_, index) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final aptData = apartments[index];
                      final apt = aptData['apartments'] as Map<String, dynamic>?;
                      final aptId = aptData['apartment_id'] as String? ?? apt?['id'] as String? ?? '';
                      final code = apt?['code'] as String? ?? 'Chưa có';
                      final area = apt?['area'];
                      final role = aptData['relation_role'] == 'owner' ? 'Chủ hộ' : 'Người thuê';
                      final isSelected = (aptId == currentSelectedId) ||
                          (currentSelectedId == null && index == 0);

                      return ListTile(
                        leading: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: isSelected
                                ? AppTheme.primary.withValues(alpha: 0.15)
                                : Theme.of(context).colorScheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(
                            Icons.apartment,
                            color: isSelected
                                ? AppTheme.primary
                                : Theme.of(context).colorScheme.onSurfaceVariant,
                            size: 22,
                          ),
                        ),
                        title: Text(
                          'Căn hộ $code',
                          style: TextStyle(
                            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                            color: isSelected ? AppTheme.primary : null,
                          ),
                        ),
                        subtitle: Text(
                          '$role ${area != null ? "• ${area}m²" : ""}',
                          style: context.labelSmall,
                        ),
                        trailing: isSelected
                            ? const Icon(Icons.check_circle, color: AppTheme.primary)
                            : Icon(
                                Icons.radio_button_unchecked,
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                        onTap: () {
                          ref
                              .read(selectedApartmentIdProvider.notifier)
                              .selectApartment(aptId);
                          HapticFeedback.selectionClick();
                          Navigator.pop(ctx);
                        },
                      );
                    },
                  ),
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final apartmentsAsync = ref.watch(residentApartmentsProvider);
    final selectedApt = ref.watch(currentSelectedApartmentProvider);
    final selectedId = ref.watch(selectedApartmentIdProvider);

    return apartmentsAsync.when(
      data: (apartments) {
        final colorScheme = Theme.of(context).colorScheme;
        final fgColor =
            onDarkBackground ? Colors.white : colorScheme.onPrimaryContainer;
        final chipBgColor = onDarkBackground
            ? Colors.white.withValues(alpha: 0.2)
            : colorScheme.primaryContainer.withValues(alpha: 0.85);
        final chipBorderColor = onDarkBackground
            ? Colors.white.withValues(alpha: 0.35)
            : colorScheme.primary.withValues(alpha: 0.25);

        if (apartments.isEmpty) {
          // Chưa liên kết căn hộ
          return ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: Center(
              widthFactor: 1.0,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => context.push(AppRoutes.residentLinkRequest),
                child: onDarkBackground
                    ? AppGlassCard(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        borderRadius: AppRadius.rFull,
                        opacity: 0.2,
                        blur: 8.0,
                        borderColor: Colors.white.withValues(alpha: 0.3),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.add_link, color: fgColor, size: 16),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                'Liên kết căn hộ',
                                overflow: TextOverflow.ellipsis,
                                maxLines: 1,
                                style: context.labelMedium?.copyWith(
                                  color: fgColor,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    : Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: chipBgColor,
                          borderRadius: AppRadius.rFull,
                          border: Border.all(color: chipBorderColor),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.add_link, color: fgColor, size: 16),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                'Liên kết căn hộ',
                                overflow: TextOverflow.ellipsis,
                                maxLines: 1,
                                style: context.labelMedium?.copyWith(
                                  color: fgColor,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          );
        }

        final aptInfo = selectedApt?['apartments'] as Map<String, dynamic>?;
        final code = aptInfo?['code'] ?? 'Căn hộ';
        final hasMultiple = apartments.length > 1;

        final chipContent = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.apartment, color: fgColor, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                '$code',
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                style: context.labelMedium?.copyWith(
                  color: fgColor,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            if (hasMultiple) ...[
              const SizedBox(width: 4),
              Icon(
                Icons.arrow_drop_down,
                color: fgColor,
                size: 18,
              ),
            ],
          ],
        );

        return ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: Center(
            widthFactor: 1.0,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _showApartmentSelectionSheet(
                context,
                ref,
                apartments,
                selectedId,
              ),
              child: onDarkBackground
                  ? AppGlassCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      borderRadius: AppRadius.rFull,
                      opacity: 0.2,
                      blur: 8.0,
                      borderColor: chipBorderColor,
                      child: chipContent,
                    )
                  : Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: chipBgColor,
                        borderRadius: AppRadius.rFull,
                        border: Border.all(color: chipBorderColor),
                      ),
                      child: chipContent,
                    ),
            ),
          ),
        );
      },
      loading: () {
        final cs = Theme.of(context).colorScheme;
        final loadingFg = onDarkBackground
            ? Colors.white70
            : cs.onPrimaryContainer.withValues(alpha: 0.7);
        final loadingChild = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.apartment, color: loadingFg, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                'Đang tải...',
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                style: context.labelMedium?.copyWith(color: loadingFg),
              ),
            ),
          ],
        );
        return onDarkBackground
            ? AppGlassCard(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                borderRadius: AppRadius.rFull,
                opacity: 0.15,
                blur: 8.0,
                borderColor: Colors.white.withValues(alpha: 0.2),
                child: loadingChild,
              )
            : Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: 0.6),
                  borderRadius: AppRadius.rFull,
                  border: Border.all(color: cs.primary.withValues(alpha: 0.2)),
                ),
                child: loadingChild,
              );
      },
      error: (error, stack) => const SizedBox.shrink(),
    );
  }
}
