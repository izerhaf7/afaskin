import 'dart:typed_data';

import 'package:afaskin/features/capture/photo_processing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  test('resizes, applies orientation, strips EXIF, JPEG output', () {
    // 3000x2250 landscape pixels with EXIF orientation 6 (rotate 90 CW) and
    // a GPS tag, like a phone photo taken in portrait. Larger than the cap, so
    // the resize branch is actually exercised.
    final src = img.Image(width: 3000, height: 2250)
      ..exif.imageIfd.orientation = 6
      ..exif.gpsIfd['GPSLatitudeRef'] = img.IfdValueAscii('S');
    img.fill(src, color: img.ColorRgb8(200, 150, 120));
    final input = img.encodeJpg(src);
    expect(img.decodeJpg(input)!.exif.gpsIfd.isEmpty, isFalse);

    final out = preparePhotoForUpload(input);
    final decoded = img.decodeJpg(out)!;

    // Portrait after orientation is applied; longest side capped at the
    // configured limit. The cap is asserted through the constant so raising it
    // for resolution (1600 -> 2048) cannot silently leave this test behind.
    expect(decoded.height, kMaxUploadSide);
    expect(decoded.width, kMaxUploadSide * 3 ~/ 4);
    // No metadata left.
    expect(decoded.exif.gpsIfd.isEmpty, isTrue);
    expect(decoded.exif.imageIfd.orientation, anyOf(isNull, 1));
    expect(decoded.exif.isEmpty, isTrue);
    // JPEG magic bytes.
    expect(out.sublist(0, 2), [0xFF, 0xD8]);
  });

  test('small images are not upscaled', () {
    final src = img.Image(width: 640, height: 480);
    final out = img.decodeJpg(preparePhotoForUpload(img.encodePng(src)))!;
    expect((out.width, out.height), (640, 480));
  });

  test('garbage input throws PhotoDecodeException', () {
    expect(
      () => preparePhotoForUpload(Uint8List.fromList([1, 2, 3, 4, 5])),
      throwsA(isA<PhotoDecodeException>()),
    );
  });
}
