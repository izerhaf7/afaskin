import 'dart:typed_data';
import 'dart:ui';

import 'package:afaskin/features/capture/face_guidance.dart';
import 'package:flutter_test/flutter_test.dart';

const _cfg = GuidanceConfig();

/// A face centered in the oval, sized at 85% of the oval width.
FaceObservation _face({
  double dx = 0,
  double dy = 0,
  // 0,95: wajah yang mengisi oval. Ambang "terlalu jauh" sekarang 0,90 (dulu
  // 0,75), jadi fixture default harus wajah yang benar-benar pas di bingkai.
  double scale = 0.95,
  double? yaw = 0,
  double? pitch = 0,
}) {
  final w = _cfg.oval.width * scale;
  final h = w * 1.25;
  final c = _cfg.oval.center + Offset(dx, dy);
  return FaceObservation(
    box: Rect.fromCenter(center: c, width: w, height: h),
    yaw: yaw,
    pitch: pitch,
  );
}

GuidanceStatus _eval(List<FaceObservation> faces, {double? lum = 130}) =>
    evaluateGuidance(faces: faces, luminance: lum);

void main() {
  group('evaluateGuidance', () {
    test('ready when centered, frontal, well lit', () {
      expect(_eval([_face()]), GuidanceStatus.ready);
      expect(GuidanceStatus.ready.isReady, isTrue);
    });

    test('no face / multiple faces', () {
      expect(_eval([]), GuidanceStatus.noFace);
      expect(_eval([_face(), _face(dx: 0.1)]), GuidanceStatus.multipleFaces);
    });

    test('lighting', () {
      expect(_eval([_face()], lum: 40), GuidanceStatus.tooDark);
      // Darkness wins even with no face (detection is unreliable then).
      expect(_eval([], lum: 40), GuidanceStatus.tooDark);
      expect(_eval([_face()], lum: 240), GuidanceStatus.tooBright);
      // Unknown luminance skips the light check.
      expect(_eval([_face()], lum: null), GuidanceStatus.ready);
    });

    test('distance', () {
      expect(_eval([_face(scale: 0.4)]), GuidanceStatus.tooFar);
      // Batas atas sekarang 1,40; 1,5 jelas di atasnya.
      expect(_eval([_face(scale: 1.5)]), GuidanceStatus.tooClose);
    });

    test('position inside the oval', () {
      expect(_eval([_face(dx: 0.15)]), GuidanceStatus.offCenter);
      expect(_eval([_face(dy: -0.15)]), GuidanceStatus.offCenter);
      expect(_eval([_face(dx: 0.03)]), GuidanceStatus.ready);
      // Auto-capture fires without the user pressing anything, so a face that
      // is clearly off the guide must not be photographed. The offset is
      // measured in oval radii: dx 0,06 / (0,64/2) = 0,19 passes, 0,09 = 0,28
      // does not.
      expect(_eval([_face(dx: 0.09)]), GuidanceStatus.offCenter);
      expect(_eval([_face(dx: 0.06)]), GuidanceStatus.ready);
    });

    test('head angle within +-15 degrees', () {
      expect(_eval([_face(yaw: 20)]), GuidanceStatus.notFrontal);
      expect(_eval([_face(pitch: -16)]), GuidanceStatus.notFrontal);
      expect(_eval([_face(yaw: 14.9, pitch: -14.9)]), GuidanceStatus.ready);
      expect(_eval([_face(yaw: null, pitch: null)]), GuidanceStatus.ready);
    });

    test('side photo: turn 20-50 degrees, second side the other way', () {
      GuidanceStatus side(double? yaw, {double? avoid}) => evaluateGuidance(
        faces: [_face(yaw: yaw)],
        luminance: 130,
        pose: CapturePose.side,
        avoidYawSign: avoid,
      );
      expect(side(5), GuidanceStatus.turnHead);
      expect(side(-19.9), GuidanceStatus.turnHead);
      expect(side(30), GuidanceStatus.ready);
      expect(side(-30), GuidanceStatus.ready);
      expect(side(60), GuidanceStatus.turnLess);
      // First side photo was +30: the second must turn to negative yaw.
      expect(side(30, avoid: 1), GuidanceStatus.turnOtherSide);
      expect(side(-30, avoid: 1), GuidanceStatus.ready);
      // No yaw from the detector: leave it to the server.
      expect(side(null), GuidanceStatus.ready);

      // A turned head projects a narrower box. At 45 degrees the width is ~0,71
      // of frontal, which used to trip "too far" and made side photos
      // impossible to capture. The check now normalises by cos(yaw).
      GuidanceStatus sized(double yaw, double widthRatio) => evaluateGuidance(
        faces: [
          FaceObservation(
            box: Rect.fromCenter(
              center: const Offset(0.5, 0.5),
              width: widthRatio * 0.64,
              height: 0.62,
            ),
            yaw: yaw,
          ),
        ],
        luminance: 130,
        pose: CapturePose.side,
      );
      // 0,70 frontal fill x cos(45°) = 0,49: previously tooFar, now ready.
      expect(sized(45, 0.70), GuidanceStatus.ready);
      // A genuinely distant face must still be rejected after the compensation:
      // 0,50 / cos(30°) = 0,58, below the floor.
      expect(sized(30, 0.50), GuidanceStatus.tooFar);

      // The floor is 0,90 of the oval width: the face must fill the guide,
      // because at 0,75 the user judged the face looked too far away in the
      // photo. The boundary is asserted on the front pose — a side pose with
      // zero yaw is turnHead, not a distance problem — so the number cannot
      // drift back without a test failing.
      GuidanceStatus frontal(double widthRatio) => evaluateGuidance(
        faces: [
          FaceObservation(
            box: Rect.fromCenter(
              center: const Offset(0.5, 0.5),
              width: widthRatio * 0.64,
              height: 0.62,
            ),
            yaw: 0,
          ),
        ],
        luminance: 130,
        pose: CapturePose.front,
      );
      expect(frontal(0.79), GuidanceStatus.tooFar);
      expect(frontal(0.81), GuidanceStatus.ready);
      // Wajah yang pas di oval menghasilkan rasio 0,92-0,99 dan harus lolos.
      expect(frontal(0.95), GuidanceStatus.ready);
      // Sedikit lebih besar dari oval juga diterima, bukan "terlalu dekat".
      expect(frontal(1.30), GuidanceStatus.ready);
      expect(frontal(1.45), GuidanceStatus.tooClose);

      // The front photo rule is unchanged.
      expect(_eval([_face(yaw: 30)]), GuidanceStatus.notFrontal);
    });

    test('every status has an Indonesian message', () {
      for (final s in GuidanceStatus.values) {
        expect(s.message, isNotEmpty);
      }
      expect(GuidanceStatus.tooFar.message, 'Dekatkan wajah');
      expect(GuidanceStatus.tooDark.message, 'Cari tempat lebih terang');
      expect(GuidanceStatus.notFrontal.message, 'Hadapkan wajah lurus');
    });
  });

  test('normalizeFaceBox mirrors x for the front camera', () {
    const box = Rect.fromLTRB(100, 200, 300, 500);
    final plain = normalizeFaceBox(
      box,
      uprightWidth: 1000,
      uprightHeight: 1000,
      mirror: false,
    );
    expect(plain, const Rect.fromLTRB(0.1, 0.2, 0.3, 0.5));
    final mirrored = normalizeFaceBox(
      box,
      uprightWidth: 1000,
      uprightHeight: 1000,
      mirror: true,
    );
    expect(mirrored.left, closeTo(0.7, 1e-9));
    expect(mirrored.right, closeTo(0.9, 1e-9));
  });

  test('meanLuma / meanLumaBgra', () {
    final y = Uint8List(64 * 64)..fillRange(0, 64 * 64, 100);
    expect(meanLuma(y, width: 64, height: 64, bytesPerRow: 64), 100);
    final bgra = Uint8List(16 * 16 * 4);
    for (var i = 0; i < bgra.length; i += 4) {
      bgra
        ..[i] = 200
        ..[i + 1] = 200
        ..[i + 2] = 200
        ..[i + 3] = 255;
    }
    expect(
      meanLumaBgra(bgra, width: 16, height: 16, bytesPerRow: 64),
      closeTo(200, 0.01),
    );
  });
}
