import 'package:flutter/services.dart';

class ScreenState {
  final int max;
  final int current;
  const ScreenState({required this.max, required this.current});
}

/// Screen brightness through the console's SceAVConfig module (and the
/// system brightness registry key for the user's baseline).
class ScreenVita {
  static const _channel = MethodChannel('vita/screen', JSONMethodCodec());

  static Future<ScreenState?> state() async {
    try {
      final r = await _channel.invokeMethod<Map<Object?, Object?>>('state');
      if (r == null) return null;
      final max = (r['max'] as num?)?.toInt() ?? 0;
      final current = (r['current'] as num?)?.toInt() ?? 0;
      if (max <= 0 || current <= 0) return null;
      return ScreenState(max: max, current: current);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> setBrightness(int brightness) async {
    try {
      await _channel.invokeMethod<void>('set', {'brightness': brightness});
      return true;
    } catch (_) {
      return false;
    }
  }
}
