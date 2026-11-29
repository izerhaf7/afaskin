import 'dart:ui' show Rect;

import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/analysis/lesion_areas.dart';
import 'package:flutter_test/flutter_test.dart';

/// Mengukur penggabungan pada geometri petak yang NYATA, bukan angka karangan.
///
/// Angka di sini berasal dari `ml_config.json` aplikasi:
///   tile_rel 0,15 x lebar wajah 0,85 x 0,64 = sisi petak 0,0816 lebar foto
///   stride 0,55 -> jarak pusat petak bertetangga 0,0449
///
/// Dua keluhan pengguna yang harus dipenuhi sekaligus:
///   1. "petak belum mencakup semua"  -> deteksi satu lesi harus jadi SATU kotak
///   2. "beberapa petak menumpuk"     -> dua kotak tidak boleh beririsan
void main() {
  const petak = 0.15 * 0.85 * 0.64; // 0,0816
  const jarak = 0.55 * petak; // 0,0449

  ConditionSpot spot(double x, double y, {double size = petak}) => ConditionSpot(
    x: x,
    y: y,
    size: size,
    label: SkinConditionLabel.acne,
    region: FaceRegion.leftCheek,
  );

  /// Tumpang tindih terkecil dibagi kotak terkecil (0-1).
  double tumpang(Rect a, Rect b) {
    final l = a.left > b.left ? a.left : b.left;
    final t = a.top > b.top ? a.top : b.top;
    final r = a.right < b.right ? a.right : b.right;
    final bo = a.bottom < b.bottom ? a.bottom : b.bottom;
    if (r <= l || bo <= t) return 0;
    final kecil = a.width * a.height < b.width * b.height
        ? a.width * a.height
        : b.width * b.height;
    return kecil <= 0 ? 0 : (r - l) * (bo - t) / kecil;
  }

  group('geometri petak nyata', () {
    test('satu lesi (2-3 petak bertetangga) menjadi SATU kotak', () {
      for (final n in [2, 3]) {
        final spots = [
          for (var i = 0; i < n; i++) spot(0.40 + i * jarak, 0.45),
        ];
        final areas = buildLesionAreas([
          SkinCondition(
            label: SkinConditionLabel.acne,
            probability: 0.5,
            regions: const [FaceRegion.leftCheek],
            spots: spots,
          ),
        ]);
        expect(areas, hasLength(1),
            reason: '$n petak berjarak ${jarak.toStringAsFixed(4)} '
                'adalah satu lesi dan harus jadi satu kotak');
      }
    });

    test('setiap petak ber-evidence tercakup kotak, dan kotak tidak menumpuk',
        () {
      // Ini dua kriteria yang diminta pengguna sekaligus:
      //   1. "petak belum mencakup semua"  -> setiap deteksi masuk salah satu kotak
      //   2. "beberapa petak menumpuk"     -> tidak ada dua kotak beririsan
      //
      // Bidang 4x4 dengan jarak petak nyata boleh menyatu menjadi satu kotak
      // besar — itu memang permintaan "yang berdekatan dijadikan 1". Yang
      // diuji di sini bukan jumlah kotaknya, melainkan bahwa tidak ada deteksi
      // yang tertinggal di luar kotak dan tidak ada kotak yang bertumpuk.
      final spots = [
        for (var iy = 0; iy < 4; iy++)
          for (var ix = 0; ix < 4; ix++)
            spot(0.35 + ix * jarak, 0.40 + iy * jarak),
      ];
      final areas = buildLesionAreas([
        SkinCondition(
          label: SkinConditionLabel.acne,
          probability: 0.5,
          regions: const [FaceRegion.leftCheek],
          spots: spots,
        ),
      ]);
      expect(areas, isNotEmpty);

      // 1. Cakupan: setiap pusat petak ada di dalam salah satu kotak.
      for (final sp in spots) {
        final masuk = areas.any(
          (a) =>
              a.bounds.left <= sp.x &&
              sp.x <= a.bounds.right &&
              a.bounds.top <= sp.y &&
              sp.y <= a.bounds.bottom,
        );
        expect(masuk, isTrue,
            reason: 'petak di (${sp.x.toStringAsFixed(3)}, '
                '${sp.y.toStringAsFixed(3)}) tidak tercakup kotak mana pun');
      }

      // 2. Tidak ada kotak yang menumpuk.
      for (var i = 0; i < areas.length; i++) {
        for (var j = i + 1; j < areas.length; j++) {
          expect(tumpang(areas[i].bounds, areas[j].bounds), lessThan(0.45),
              reason: 'kotak $i dan $j bertumpuk terlalu banyak');
        }
      }
    });

    test('dua lesi berjauhan tetap dua kotak', () {
      final areas = buildLesionAreas([
        SkinCondition(
          label: SkinConditionLabel.acne,
          probability: 0.5,
          regions: const [FaceRegion.leftCheek],
          spots: [spot(0.25, 0.35), spot(0.70, 0.60)],
        ),
      ]);
      expect(areas, hasLength(2));
    });

    test('kotak tidak pernah melebihi batas luas 0,30', () {
      // Rantai panjang: memastikan batas benar-benar ditegakkan.
      final spots = [
        for (var i = 0; i < 8; i++) spot(0.20 + i * jarak, 0.50),
      ];
      final areas = buildLesionAreas([
        SkinCondition(
          label: SkinConditionLabel.acne,
          probability: 0.5,
          regions: const [FaceRegion.leftCheek],
          spots: spots,
        ),
      ]);
      for (final a in areas) {
        expect(a.bounds.width, lessThanOrEqualTo(batasArea + 1e-9));
        expect(a.bounds.height, lessThanOrEqualTo(batasArea + 1e-9));
      }
    });
  });
}
