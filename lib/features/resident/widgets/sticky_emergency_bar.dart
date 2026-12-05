import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import '../../../core/router/route_names.dart';
import '../../../core/theme/app_radius.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/widgets/app_glass.dart';
import '../../../data/providers/announcement_provider.dart';

/// Widget banner nổi bật hiển thị các thông báo khẩn cấp hoặc bảo trì đang diễn ra
class StickyEmergencyBar extends ConsumerWidget {
  final bool topSafeArea;

  const StickyEmergencyBar({
    super.key,
    this.topSafeArea = true,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final emergencies = ref.watch(activeEmergencyAnnouncementsProvider);
    if (emergencies.isEmpty) {
      return const SizedBox.shrink();
    }

    final topEmergency = emergencies.first;
    final isEmergency = topEmergency.category == 'emergency' || topEmergency.isUrgent;
    final isElevator = topEmergency.category == 'elevator_maintenance';
    final isUtility = topEmergency.category == 'utility_outage';

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final errorAccent = AppTheme.getSemanticError(context);
    final warningAccent = AppTheme.getSemanticWarning(context);
    final Color borderColor = isEmergency ? errorAccent : warningAccent;
    final Color textColor = isEmergency
        ? (isDark ? Colors.red.shade200 : errorAccent)
        : (isDark ? Colors.amber.shade200 : warningAccent);
    final IconData icon = isEmergency
        ? Icons.warning_amber_rounded
        : (isElevator
            ? Icons.elevator_outlined
            : (isUtility ? Icons.power_off_outlined : Icons.campaign_outlined));

    String timeText = '';
    if (topEmergency.eventStartAt != null && topEmergency.eventEndAt != null) {
      timeText = ' (${DateFormat('HH:mm').format(topEmergency.eventStartAt!)} - ${DateFormat('HH:mm dd/MM').format(topEmergency.eventEndAt!)})';
    }

    final card = AppGlassCard(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      borderRadius: AppRadius.rMd,
      borderColor: borderColor,
      borderWidth: 1.5,
      opacity: 0.85,
      blur: 10.0,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: borderColor.withValues(alpha: 0.2),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: textColor, size: 20),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      topEmergency.categoryDisplayName.toUpperCase(),
                      style: context.labelSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                        color: textColor,
                      ),
                    ),
                    if (topEmergency.isOngoing) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: textColor,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          'Đang diễn ra',
                          style: context.labelSmall?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(context).colorScheme.surface,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${topEmergency.title}$timeText',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.bodySmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: textColor,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: const Size(48, 48),
              tapTargetSize: MaterialTapTargetSize.padded,
              backgroundColor: textColor.withValues(alpha: 0.14),
              foregroundColor: textColor,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () {
              context.push(
                AppRoutes.residentAnnouncementDetail,
                extra: topEmergency,
              );
            },
            child: Text(
              'Chi tiết',
              style: context.labelSmall?.copyWith(
                fontWeight: FontWeight.bold,
                color: textColor,
              ),
            ),
          ),
        ],
      ),
    );

    if (!topSafeArea) return card;
    return SafeArea(bottom: false, child: card);
  }
}

