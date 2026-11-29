import 'dart:math' as math;

import 'package:afaskin/ml/fusion.dart';
import 'package:flutter_test/flutter_test.dart';

/// Setelan tipe kulit yang diukur pada 133 subjek uji (outputs/skintype_v2).
///
/// Latar belakang. Pemanggil dulu memaksa `Q1 = 3` saat pengguna melewati
/// pertanyaan. Nilai 3 berarti "kulit normal" dengan keyakinan penuh, sehingga
/// kuesioner menang 75% berbanding 25% atas foto. Akurasi tipe kulit turun dari
/// 48,9% (CNN saja) ke 24,1% sementara layar menampilkan keyakinan 71,2%.
///
/// Aturan yang benar: ada jawaban -> kuesioner dipercaya; tidak ada jawaban ->
/// foto yang menentukan. Percobaan memakai entropi distribusi sebagai penentu
/// GAGAL di perangkat (jawaban tenang seperti Q1=3,Q4=3,Q5=1 menghasilkan
/// distribusi hampir datar sehingga foto menimpa jawaban yang sah), jadi tes ini
/// mengunci aturan ada/tidaknya jawaban.
void main() {
  final cfg = <String, dynamic>{
    'classes': ['dry', 'normal', 'oily'],
    'skin_mu': {'dry': 1.5, 'normal': 3.0, 'oily': 4.5},
    'skin_sigma': 0.9,
    'T': 1.2567972424476885,
    'alpha': 0.25,
    'alpha_tanpa_jawaban': 1.0,
    'rule': 'geometric',
    'T_fusion': 0.60,
    'T_fusion_tanpa_jawaban': 1.0,
  };

  group('questionnaireSkin', () {
    test('tanpa jawaban menghasilkan sebaran datar, bukan "normal"', () {
      final pq = questionnaireSkin(const {'Q1': null}, cfg);
      for (final v in pq) {
        expect(v, closeTo(1 / 3, 1e-9),
            reason: 'tidak ada jawaban = tidak ada informasi');
      }
    });

    test('Q1=3 tetap berarti normal bila memang dijawab', () {
      final pq = questionnaireSkin(const {'Q1': 3}, cfg);
      expect(pq[1], greaterThan(0.6), reason: 'Q1=3 memang "normal"');
    });

    test('Q1 ekstrem memberi keyakinan tinggi', () {
      final pq = questionnaireSkin(const {'Q1': 1}, cfg);
      expect(pq[0], greaterThan(0.85));
    });

    test('Q4 dan Q5 saja sudah cukup membentuk distribusi', () {
      final pq = questionnaireSkin(const {'Q4': 5, 'Q5': 1}, cfg);
      expect(pq[2], greaterThan(pq[0]),
          reason: 'T-zone berminyak dan tidak kering = oily');
    });
  });

  group('alphaTipeKulit', () {
    test('ada jawaban -> alpha dasar, kuesioner dipercaya', () {
      expect(
        alphaTipeKulit(
            punyaJawaban: true, alphaDasar: 0.25, alphaTanpaJawaban: 1.0),
        0.25,
      );
    });

    test('tanpa jawaban -> foto yang menentukan', () {
      expect(
        alphaTipeKulit(
            punyaJawaban: false, alphaDasar: 0.25, alphaTanpaJawaban: 1.0),
        1.0,
      );
    });
  });

  group('predictProfile', () {
    final condCfg = <String, dynamic>{
      'classes': ['Acne', 'Clear'],
      'beta': 3.0,
      'acne_group': ['Acne'],
      'comedo_group': <String>[],
    };
    final condModelCfg = <String, dynamic>{
      'T': 1.0,
      'alpha': 0.25,
      'rule': 'geometric',
      'T_fusion': 1.0,
    };

    SkinProfile jalankan(Answers a, List<double> cnn) => predictProfile(
          pSkinCnn: cnn,
          pCondCnn: const [0.5, 0.5],
          answers: a,
          skinCfg: cfg,
          condCfg: condCfg,
          condModelCfg: condModelCfg,
        );

    test('CNN yakin berminyak: tanpa jawaban, hasilnya berminyak', () {
      final p = jalankan(const {'Q1': null}, const [0.06, 0.08, 0.86]);
      expect(p.pSkin['oily']!, greaterThan(p.pSkin['dry']!));
      expect(p.pSkin['oily']!, greaterThan(p.pSkin['normal']!));
    });

    test('tanpa jawaban, keyakinan tidak mengklaim 70%', () {
      // Akurasi tipe kulit tanpa jawaban 48,9%; keyakinan di layar harus dekat.
      final p = jalankan(const {'Q1': null}, const [0.5, 0.3, 0.2]);
      final c = p.pSkin.values.reduce(math.max);
      expect(c, lessThan(0.70),
          reason: '70% adalah klaim yang tidak didukung data');
      expect(c, greaterThan(0.30));
    });

    test('jawaban sah tetap menentukan meski foto tidak sependapat', () {
      // Kasus nyata dari perangkat: Q1=3 Q4=3 Q5=1. Q5 rendah berarti jarang
      // terasa kering, dan kode memakai 6-Q5 = 5, jadi jawaban ini menunjuk
      // BERMINYAK walau Q1 menjawab "normal". Foto saat itu menunjuk kering
      // (0,52), tetapi kuesioner harus tetap didengar: hasilnya berminyak.
      // Ini yang membedakan "ada jawaban" dari "tidak ada jawaban".
      final p = jalankan(
          const {'Q1': 3, 'Q4': 3, 'Q5': 1}, const [0.52, 0.15, 0.33]);
      expect(p.pSkin['oily']!, greaterThan(p.pSkin['dry']!),
          reason: '6-Q5=5 menunjuk berminyak; jawaban sah tidak boleh diabaikan');
    });

    test('jawaban tegas menaikkan keyakinan di atas kasus tanpa jawaban', () {
      final tegas = jalankan(const {'Q1': 5}, const [0.5, 0.3, 0.2]);
      final kosong = jalankan(const {'Q1': null}, const [0.5, 0.3, 0.2]);
      final cT = tegas.pSkin.values.reduce(math.max);
      final cK = kosong.pSkin.values.reduce(math.max);
      expect(cT, greaterThan(cK));
      expect(tegas.pSkin['oily']!, greaterThan(0.8),
          reason: 'Q1=5 adalah pernyataan kuat');
    });

    test('semua probabilitas berjumlah 1', () {
      final p = jalankan(const {'Q1': 3}, const [0.5, 0.3, 0.2]);
      expect(p.pSkin.values.reduce((a, b) => a + b), closeTo(1.0, 1e-3));
    });
  });
}
