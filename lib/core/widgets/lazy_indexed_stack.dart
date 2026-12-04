import 'package:flutter/material.dart';

/// Phiên bản lazy-load của [IndexedStack]:
/// Chỉ khởi tạo và mount cây widget con khi tab được người dùng truy cập lần đầu,
/// sau đó giữ nguyên trạng thái đã dựng để chuyển tab tức thì (60/120 FPS).
class LazyIndexedStack extends StatefulWidget {
  final int index;
  final List<Widget> children;

  const LazyIndexedStack({
    super.key,
    required this.index,
    required this.children,
  });

  @override
  State<LazyIndexedStack> createState() => _LazyIndexedStackState();
}

class _LazyIndexedStackState extends State<LazyIndexedStack> {
  late List<bool> _activated;

  @override
  void initState() {
    super.initState();
    _activated = List<bool>.filled(widget.children.length, false, growable: true);
    _activateIndex(widget.index);
  }

  @override
  void didUpdateWidget(covariant LazyIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_activated.length != widget.children.length) {
      final updated = List<bool>.filled(widget.children.length, false, growable: true);
      final minLen = _activated.length < updated.length ? _activated.length : updated.length;
      for (int i = 0; i < minLen; i++) {
        updated[i] = _activated[i];
      }
      _activated = updated;
    }
    _activateIndex(widget.index);
  }

  void _activateIndex(int idx) {
    if (idx >= 0 && idx < _activated.length) {
      _activated[idx] = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    return IndexedStack(
      index: widget.index,
      children: [
        for (int i = 0; i < widget.children.length; i++)
          if (_activated[i]) widget.children[i] else const SizedBox.shrink(),
      ],
    );
  }
}
