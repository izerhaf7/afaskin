import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:afaskin/ml/vision.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:flutter_test/flutter_test.dart';

/// Anggaran petak menentukan waktu analisis, jadi pemilihannya harus
/// deterministik dan tidak boleh menghapus satu region pun.
void main() {
  List<({int i, String region})> petak(int n, String region) =>
      [for (var i = 0; i < n; i++) (i: i, region: region)];

  List<({int i, String region})> semua() => [
        ...petak(49, 'forehead'),
        ...petak(100, 'left_cheek'),
        ...petak(100, 'right_cheek'),
        ...petak(16, 'nose'),
        ...petak(36, 'chin'),
      ];

  test('tanpa anggaran, semua petak dipakai', () {
    final semuaPetak = semua();
    final hasil = batasiPetak(
      semuaPetak,
      regionDari: (p) => p.region,
      budget: null,
    );
    expect(hasil.length, semuaPetak.length);
  });

  test('anggaran dipatuhi persis', () {
    for (final budget in [1, 10, 35, 60, 300]) {
      final hasil = batasiPetak(
        semua(),
        regionDari: (p) => p.region,
        budget: budget,
      );
      expect(hasil.length, lessThanOrEqualTo(budget),
          reason: 'anggaran $budget tidak boleh terlampaui');
    }
  });

  test('setiap region tetap terwakili', () {
    final hasil = batasiPetak(
      semua(),
      regionDari: (p) => p.region,
      budget: 20,
    );
    final region = {for (final p in hasil) p.region};
    expect(region, containsAll(<String>[
      'forehead',
      'left_cheek',
      'right_cheek',
      'nose',
      'chin',
    ]), reason: 'tidak boleh ada area yang hilang dari pemindaian');
  });

  test('hasilnya deterministik untuk foto yang sama', () {
    final a = batasiPetak(semua(), regionDari: (p) => p.region, budget: 30);
    final b = batasiPetak(semua(), regionDari: (p) => p.region, budget: 30);
    expect([for (final p in a) '$p'], [for (final p in b) '$p']);
  });

  test('petak tersebar, bukan menumpuk di awal region', () {
    final satuRegion = petak(100, 'cheek');
    final hasil = batasiPetak(
      satuRegion,
      regionDari: (p) => p.region,
      budget: 10,
    );
    final indeks = [for (final p in hasil) p.i];
    expect(indeks.first, 0);
    // Petak terakhir region ikut terambil: jarak seragam, bukan potong ekor.
    expect(indeks.last, greaterThan(80));
  });

  test('config bawaan tidak membatasi petak (0 = tanpa batas)', () {
    // Regresi yang dijaga: anggaran 24 petak sempat aktif dan membuat model
    // kondisi berhenti mendeteksi lesi, karena gating memakai rata-rata top-3
    // dan petak berlesi sering tidak ikut terpilih. Test ini mengunci agar
    // anggaran tidak diam-diam diaktifkan lagi.
    final cfg = jsonDecode(
      File('assets/ml/ml_config.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final scan = cfg['scan'] as Map<String, dynamic>;
    final budget = (scan['max_tiles_per_view'] as num?)?.toInt() ?? 0;
    expect(budget, 0, reason: 'konfigurasi bawaan harus memakai semua petak');

    // Dan dengan nilai itu, semua kandidat memang dipakai.
    final semuaPetak = semua();
    final hasil = batasiPetak(
      semuaPetak,
      regionDari: (p) => p.region,
      budget: budget > 0 ? budget : null,
    );
    expect(hasil.length, semuaPetak.length);
  });

  test('budget lebih besar dari jumlah petak tidak mengubah apa pun', () {
    final semuaPetak = semua();
    final hasil = batasiPetak(
      semuaPetak,
      regionDari: (p) => p.region,
      budget: 10000,
    );
    expect(hasil.length, semuaPetak.length);
  });
}
