// The PS Vita build's binding: Flutter's own, plus one change. Every image the
// app decodes is capped at 512 px on its longer side. A server's cover is often
// 1000 x 1500 or more, which decodes to megabytes of pixels on a console with
// 256 MB, overflows the small image cache, and is evicted and decoded again;
// that is why covers came and went. Skia decodes JPEGs at a reduced scale when
// asked to, so the cap also saves most of the decode time.
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class VitaBinding extends BindingBase
    with
        GestureBinding,
        SchedulerBinding,
        ServicesBinding,
        PaintingBinding,
        SemanticsBinding,
        RendererBinding,
        WidgetsBinding {
  static bool _created = false;

  /// Like WidgetsFlutterBinding.ensureInitialized, with the image cap.
  static WidgetsBinding ensureInitialized() {
    if (!_created) {
      _created = true;
      VitaBinding();
    }
    return WidgetsBinding.instance;
  }

  static const int _maxSide = 512;

  @override
  Future<ui.Codec> instantiateImageCodecWithSize(
    ui.ImmutableBuffer buffer, {
    ui.TargetImageSizeCallback? getTargetSize,
  }) {
    return super.instantiateImageCodecWithSize(
      buffer,
      getTargetSize: (int width, int height) {
        final asked = getTargetSize?.call(width, height);
        final tw = asked?.width;
        final th = asked?.height;
        // The size it would decode to: what was asked for, or the native size.
        final dw = tw ?? (th != null ? (width * th / height).round() : width);
        final dh = th ?? (tw != null ? (height * tw / width).round() : height);
        if (dw <= _maxSide && dh <= _maxSide) {
          return ui.TargetImageSize(width: tw, height: th);
        }
        final k = _maxSide / (dw > dh ? dw : dh);
        return ui.TargetImageSize(
          width: (dw * k).round().clamp(1, dw),
          height: (dh * k).round().clamp(1, dh),
        );
      },
    );
  }
}
