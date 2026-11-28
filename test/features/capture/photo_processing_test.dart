import 'dart:typed_data';
import 'dart:ui' show Rect;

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

  test('crop persegi dibatasi 1200 px, bukan mengikuti ukuran foto', () {
    // Foto galeri besar: setelah disiapkan 2048x1536, crop penuh meminta
    // sisi 1536 px. Keluarannya tetap 1200 karena ada batas atas di cropPhoto.
    // Test ini mengunci batas itu: kalau seseorang "memperbaiki" resolusi
    // dengan menaikkan kMaxUploadSide saja, angka ini tidak berubah dan
    // klaim perbaikan resolusi jadi keliru.
    final src = img.Image(width: 2048, height: 1536);
    img.fill(src, color: img.ColorRgb8(180, 140, 120));
    final out = cropPhoto(
      img.encodeJpg(src),
      const Rect.fromLTWH(0, 0, 2048, 1536),
      target: 1200,
    );
    final decoded = img.decodeJpg(out)!;
    expect((decoded.width, decoded.height), (1200, 1200));
  });

  test('crop foto kamera 1080x1920 menghasilkan 1080 persegi', () {
    // Jalur kamera: veryHigh beri 1080x1920, sisi terpendek 1080, jadi target
    // yang diminta layar "Atur posisi" adalah 1080 — di bawah batas 1200.
    final src = img.Image(width: 1080, height: 1920);
    img.fill(src, color: img.ColorRgb8(180, 140, 120));
    final out = cropPhoto(
      img.encodeJpg(src),
      const Rect.fromLTWH(0, 420, 1080, 1080),
      target: 1080,
    );
    final decoded = img.decodeJpg(out)!;
    expect((decoded.width, decoded.height), (1080, 1080));
  });
}
