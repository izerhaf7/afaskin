import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:afaskin/core/theme/app_colors.dart';
import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/analysis/face_map.dart';
import 'package:afaskin/features/analysis/lesion_areas.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';

/// Membuktikan warna kotak lesi benar-benar BERBEDA per kelas di layar.
///
/// Ini menjaga bug yang nyata terjadi: legenda menyebut "Jerawat 2" (merah) dan
/// "Bekas jerawat 5" (biru), tetapi semua kotak di peta tampak biru. Sebabnya
/// satu petak dimasukkan ke beberapa kelas sekaligus, jadi kotak Acne dan kotak
/// Scars digambar di posisi persis sama dan yang belakangan menutupi yang dulu.
///
/// Tes ini merender peta dengan dua kelas di posisi berjauhan, lalu membaca
/// piksel hasil render: harus ada piksel merah bata (Acne) DAN piksel biru baja
/// (Scars). Membaca piksel, bukan warna konstanta, supaya kegagalan gambar
/// tertangkap.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Selisih warna maksimum per kanal agar dianggap cocok.
  bool dekat(ui.Color a, ui.Color b, {int tol = 26}) =>
      (a.r - b.r).abs() * 255 <= tol &&
      (a.g - b.g).abs() * 255 <= tol &&
      (a.b - b.b).abs() * 255 <= tol;

  testWidgets('peta menggambar dua warna berbeda untuk dua kelas', (
    tester,
  ) async {
    const acneSpot = ConditionSpot(
      x: 0.30,
      y: 0.40,
      size: 0.10,
      label: SkinConditionLabel.acne,
      region: FaceRegion.leftCheek,
    );
    const scarsSpot = ConditionSpot(
      x: 0.70,
      y: 0.60,
      size: 0.10,
      label: SkinConditionLabel.scars,
      region: FaceRegion.rightCheek,
    );
    final areas = buildLesionAreas([
      const SkinCondition(
        label: SkinConditionLabel.acne,
        probability: 0.6,
        regions: [FaceRegion.leftCheek],
        spots: [acneSpot],
      ),
      const SkinCondition(
        label: SkinConditionLabel.scars,
        probability: 0.5,
        regions: [FaceRegion.rightCheek],
        spots: [scarsSpot],
      ),
    ]);
    expect(areas, hasLength(2));

    // Tangkap peta sebagai gambar.
    final kunci = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RepaintBoundary(
            key: kunci,
            child: SizedBox(
              width: 400,
              height: 400,
              child: FaceMap(areas: areas),
            ),
          ),
        ),
      ),
    );
    // `pumpAndSettle` tidak dipakai: peta tanpa foto memakai siluet skematik
    // yang beranimasi, sehingga settle tidak pernah selesai dan tes menggantung.
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    final batas = kunci.currentContext!.findRenderObject() as RenderRepaintBoundary;
    // `toImage` harus dijalankan di zona async sungguhan, bukan zona
    // TestWidgetsFlutterBinding yang memalsukan waktu.
    ByteData? data;
    await tester.runAsync(() async {
      final gambar = await batas.toImage();
      data = await gambar.toByteData(format: ui.ImageByteFormat.rawRgba);
    });
    expect(data, isNotNull);
    final piksel = data!.buffer.asUint8List();

    final merah = AppColors.conditionColor('acne');
    final biru = AppColors.conditionColor('scars');
    var adaMerah = false;
    var adaBiru = false;
    for (var i = 0; i + 3 < piksel.length; i += 4) {
      if (piksel[i + 3] < 40) continue; // lewati yang transparan
      final c = ui.Color.fromARGB(
        piksel[i + 3],
        piksel[i],
        piksel[i + 1],
        piksel[i + 2],
      );
      if (!adaMerah && dekat(c, merah)) adaMerah = true;
      if (!adaBiru && dekat(c, biru)) adaBiru = true;
      if (adaMerah && adaBiru) break;
    }
    expect(adaMerah, isTrue, reason: 'kotak Acne (merah) tidak tergambar');
    expect(adaBiru, isTrue, reason: 'kotak Scars (biru) tidak tergambar');
  });
}
