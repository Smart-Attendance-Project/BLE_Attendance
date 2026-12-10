import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Semantic severity styles for [showAppNotice].
enum AppNoticeKind { success, warning, error, info }

OverlayEntry? _activeNoticeEntry;

/// Removes any currently visible Option 9 notification overlay immediately.
void dismissCurrentAppNotice() {
  final entry = _activeNoticeEntry;
  _activeNoticeEntry = null;
  if (entry != null && entry.mounted) {
    entry.remove();
  }
}

/// Displays an elevated Option 9 status card positioned cleanly above bottom
/// action docks (instead of a default bottom `SnackBar`).
void showAppNotice(
  BuildContext context, {
  required String title,
  required String message,
  AppNoticeKind kind = AppNoticeKind.info,
  Duration duration = const Duration(seconds: 3),
  double bottomOffset = 88,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;

  dismissCurrentAppNotice();

  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (ctx) => _AppNoticeOverlayItem(
      title: title,
      message: message,
      kind: kind,
      duration: duration,
      bottomOffset: bottomOffset,
      onDismissed: () {
        if (_activeNoticeEntry == entry) {
          _activeNoticeEntry = null;
        }
        if (entry.mounted) {
          entry.remove();
        }
      },
    ),
  );

  _activeNoticeEntry = entry;
  overlay.insert(entry);
}

class _AppNoticePalette {
  const _AppNoticePalette({
    required this.accent,
    required this.softBg,
    required this.softBorder,
    required this.icon,
  });

  final Color accent;
  final Color softBg;
  final Color softBorder;
  final IconData icon;

  static _AppNoticePalette of(AppNoticeKind kind) {
    switch (kind) {
      case AppNoticeKind.success:
        return const _AppNoticePalette(
          accent: Color(0xFF15803D),
          softBg: Color(0xFFF0FDF4),
          softBorder: Color(0xFFBBF7D0),
          icon: Icons.check_circle_outline_rounded,
        );
      case AppNoticeKind.warning:
        return const _AppNoticePalette(
          accent: Color(0xFFB45309),
          softBg: Color(0xFFFFFBEB),
          softBorder: Color(0xFFFDE68A),
          icon: Icons.cloud_off_rounded,
        );
      case AppNoticeKind.error:
        return const _AppNoticePalette(
          accent: Color(0xFFB91C1C),
          softBg: Color(0xFFFEF2F2),
          softBorder: Color(0xFFFECACA),
          icon: Icons.error_outline_rounded,
        );
      case AppNoticeKind.info:
        return const _AppNoticePalette(
          accent: Color(0xFF1565C0),
          softBg: Color(0xFFEFF4FF),
          softBorder: Color(0xFFBFDBFE),
          icon: Icons.info_outline_rounded,
        );
    }
  }
}

class _AppNoticeOverlayItem extends StatefulWidget {
  const _AppNoticeOverlayItem({
    required this.title,
    required this.message,
    required this.kind,
    required this.duration,
    required this.bottomOffset,
    required this.onDismissed,
  });

  final String title;
  final String message;
  final AppNoticeKind kind;
  final Duration duration;
  final double bottomOffset;
  final VoidCallback onDismissed;

  @override
  State<_AppNoticeOverlayItem> createState() => _AppNoticeOverlayItemState();
}

class _AppNoticeOverlayItemState extends State<_AppNoticeOverlayItem>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fade;
  late final Animation<Offset> _slide;
  Timer? _dismissTimer;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 160),
    );
    _fade = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.25),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));

    _controller.forward();
    _dismissTimer = Timer(widget.duration, _close);
  }

  Future<void> _close() async {
    if (_closing || !mounted) return;
    _closing = true;
    _dismissTimer?.cancel();
    _dismissTimer = null;
    try {
      await _controller.reverse();
    } catch (_) {}
    if (mounted) {
      widget.onDismissed();
    }
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final safeBottom = math.max(media.viewPadding.bottom, media.viewInsets.bottom);
    final bottom = safeBottom + widget.bottomOffset;
    final palette = _AppNoticePalette.of(widget.kind);

    return Positioned(
      left: 14,
      right: 14,
      bottom: bottom,
      child: Material(
        type: MaterialType.transparency,
        child: FadeTransition(
          opacity: _fade,
          child: SlideTransition(
            position: _slide,
            child: GestureDetector(
              onTap: _close,
              onVerticalDragEnd: (details) {
                if ((details.primaryVelocity ?? 0) > 120) {
                  _close();
                }
              },
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 11,
                ),
                decoration: BoxDecoration(
                  color: palette.softBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: palette.accent, width: 1.5),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x280F294A),
                      blurRadius: 18,
                      offset: Offset(0, 8),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: palette.softBorder),
                      ),
                      child: Icon(
                        palette.icon,
                        size: 18,
                        color: palette.accent,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            widget.title,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                              color: palette.accent,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.message,
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF0F294A),
                              height: 1.32,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(
                      Icons.close_rounded,
                      size: 16,
                      color: palette.accent.withAlpha(180),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
