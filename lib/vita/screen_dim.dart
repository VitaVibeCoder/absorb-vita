// Adapted from Absorb Vita's screen_dim.dart, Copyright (c) 2026 psychomantium,
// MIT License - see NOTICE.md. Modified 2026-12-28 for Absorb.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_vita/flutter_vita.dart';
import 'package:screen_vita/screen_vita.dart';

/// Dims the PS Vita screen after a while without a touch or button press. The
/// press that wakes it does nothing else.
class VitaScreenDim extends StatefulWidget {
  final Widget child;
  const VitaScreenDim({super.key, required this.child});

  /// Button handlers check this and ignore presses while it is true.
  static bool dimmed = false;

  static const after = Duration(minutes: 2);

  @override
  State<VitaScreenDim> createState() => _VitaScreenDimState();
}

class _VitaScreenDimState extends State<VitaScreenDim>
    with WidgetsBindingObserver {
  StreamSubscription<VitaNavEvent>? _pad;
  Timer? _timer;
  int? _baseline;
  bool _dark = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pad = VitaPad.nav().listen((_) => _activity());
    _restart();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pad?.cancel();
    _timer?.cancel();
    if (_dark) _wake();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _activity();

  void _restart() {
    _timer?.cancel();
    _timer = Timer(VitaScreenDim.after, _dim);
  }

  void _activity() {
    if (_dark) {
      _wake();
    } else {
      _restart();
    }
  }

  Future<void> _dim() async {
    // Read each time, so a brightness changed in the Vita's settings is kept.
    final state = await ScreenVita.state();
    if (state == null || !mounted) return;
    _baseline = state.current.clamp(21, state.max);
    VitaScreenDim.dimmed = true;
    setState(() => _dark = true);
    await ScreenVita.setBrightness(21);
    await FlutterVita.configure(pad: PadMode.none);
  }

  Future<void> _wake() async {
    _dark = false;
    if (mounted) setState(() {});
    _restart();
    await ScreenVita.setBrightness(_baseline!);
    await FlutterVita.configure(pad: PadMode.focus);
    // Cleared late, so other listeners still ignore the waking press.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    if (!_dark) VitaScreenDim.dimmed = false;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _activity(),
        child: widget.child,
      ),
      if (_dark)
        Positioned.fill(
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => _activity(),
          ),
        ),
    ]);
  }
}
