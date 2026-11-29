import 'dart:convert';
import 'dart:io';

import 'package:afaskin/core/theme/app_colors.dart';
import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/analysis/lesion_areas.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regresi: warna kotak lesi harus berbeda per kelas, DAN kotaknya harus
/// benar-benar terlihat sebagai warna itu di peta.
///
/// Kejadian nyata: legenda menampilkan "Jerawat 2" (merah) dan
/// "Bekas jerawat 5" (biru), tetapi seluruh kotak di peta tampak biru. Warna
/// per kelasnya sudah benar di `AppColors.conditionColor`; yang salah adalah
/// satu petak dimasukkan ke beberapa kelas sekaligus sehingga kotak Acne dan
/// kotak Scars digambar di posisi PERSIS sama, lalu kotak yang digambar
/// belakangan menutupi yang lebih dulu.
///
/// Tes ini mengunci dua hal:
///   1. setiap label punya warna sendiri dan tidak bertabrakan
///   2. dua lesi berlainan kelas yang berjauhan menghasilkan dua kotak dengan
///      warna berbeda (bukan satu warna seragam)
void main() {
  test('setiap kelas punya warna sendiri, tidak ada yang kembar', () {
    const kelas = [
      'Acne',
      'Purulent',
      'Papular',
      'Whitehead',
      'Blackhead',
      'Milium',
      'Cysts',
      'Scars',
      'Birthmark',
    ];
    final warna = <int, String>{};
    for (final k in kelas) {
      final c = AppColors.conditionColor(k.toLowerCase());
      // `conditionColor` harus mengenali nama huruf kecil (yang dipakai
      // SkinConditionLabel.name), bukan jatuh ke warna cadangan.
      expect(c, isNot(AppColors.caution),
          reason: '$k jatuh ke warna cadangan — namanya tidak dikenali');
      final v = c.toARGB32();
      expect(warna.containsKey(v), isFalse,
          reason: '$k punya warna yang sama dengan ${warna[v]}');
      warna[v] = k;
    }
    expect(warna.length, kelas.length);
  });

  test('dua kelas berbeda di peta menghasilkan dua warna berbeda', () {
    // Satu lesi Acne di pipi kiri, satu lesi Scars di pipi kanan — berjauhan,
    // jadi tidak boleh digabung dan tidak boleh berbagi warna.
    final areas = buildLesionAreas([
      SkinCondition(
        label: SkinConditionLabel.acne,
        probability: 0.5,
        regions: const [FaceRegion.leftCheek],
        spots: const [
          ConditionSpot(
            x: 0.32,
            y: 0.42,
            size: 0.08,
            label: SkinConditionLabel.acne,
            region: FaceRegion.leftCheek,
          ),
        ],
      ),
      SkinCondition(
        label: SkinConditionLabel.scars,
        probability: 0.4,
        regions: const [FaceRegion.rightCheek],
        spots: const [
          ConditionSpot(
            x: 0.70,
            y: 0.55,
            size: 0.08,
            label: SkinConditionLabel.scars,
            region: FaceRegion.rightCheek,
          ),
        ],
      ),
    ]);
    expect(areas, hasLength(2));
    final warna = {
      for (final a in areas) AppColors.conditionColor(a.label.name).toARGB32(),
    };
    expect(warna, hasLength(2),
        reason: 'dua kelas berbeda harus menghasilkan dua warna berbeda');
  });

  test('warna dari JSON hasil analisis juga dikenali', () {
    // `label` disimpan sebagai huruf kecil di JSON ('acne', 'scars'); pastikan
    // jalur itu juga menghasilkan warna kelas, bukan warna cadangan.
    for (final nama in ['acne', 'scars', 'papular', 'cysts', 'milium']) {
      final c = AppColors.conditionColor(nama);
      expect(c, isNot(AppColors.caution), reason: '$nama tidak dikenali');
    }
  });
}
