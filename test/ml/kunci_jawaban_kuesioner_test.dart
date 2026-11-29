import 'dart:convert';
import 'dart:io';

import 'package:afaskin/ml/fusion.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regresi: kunci jawaban kuesioner harus huruf KECIL.
///
/// Pernah terjadi seluruh jawaban pengguna dibuang tanpa terlihat. Sumber
/// datanya (`assets/mock/questionnaire.json`) memakai id `q1`..`q7`, tetapi
/// `analysis_repository_local.dart` memetakannya ke `Q1`..`Q7` lalu
/// `fusion.dart` juga membaca `Q1`/`Q4`/`Q5`. Karena kuncinya tidak pernah
/// cocok, `questionnaireSkin` mengembalikan sebaran datar dan yang tampil
/// hanyalah CNN mentah — terukur di emulator: kuesioner sudah diisi lengkap
/// tetapi keyakinan tipe kulit tetap 52%, persis nilai CNN tanpa kuesioner.
///
/// Tes ini tidak menulis kunci secara manual. Kuncinya DIBACA dari
/// `questionnaire.json` supaya kalau id pertanyaannya berubah, tes gagal
/// sebelum bugnya kembali.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> idPertanyaan;
  late Map<String, dynamic> skinCfg;
  late Map<String, dynamic> condCfg;

  setUpAll(() async {
    final akar = Directory.current.path;
    final q = jsonDecode(
      File('$akar/assets/mock/questionnaire.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    idPertanyaan = [
      for (final x in (q['questions'] as List)) (x as Map)['id'] as String,
    ];
    final cfg = jsonDecode(
      File('$akar/assets/ml/ml_config.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    skinCfg = (cfg['skin_type'] as Map).cast<String, dynamic>();
    condCfg = (cfg['condition'] as Map? ?? cfg['condition_type'] as Map)
        .cast<String, dynamic>();
  });

  test('id pertanyaan memang huruf kecil', () {
    expect(idPertanyaan, ['q1', 'q2', 'q3', 'q4', 'q5', 'q6', 'q7']);
  });

  test('jawaban dengan kunci dari sumber data benar-benar memengaruhi tipe kulit',
      () {
    // Jawaban ekstrem: sangat berminyak (q1=5, q4=5) dan tidak pernah iritasi.
    final Answers jawaban = {
      for (final id in idPertanyaan) id: null,
      'q1': 5,
      'q4': 5,
      'q5': 1,
    };
    final pq = questionnaireSkin(jawaban, skinCfg);
    final kelas = (skinCfg['classes'] as List).cast<String>();
    final oily = pq[kelas.indexOf('oily')];

    // Sebaran datar akan memberi tepat 1/3 untuk setiap kelas. Kalau nilainya
    // 1/3, artinya jawaban tidak terbaca — itulah bug yang dijaga tes ini.
    expect(oily, greaterThan(0.6),
        reason: 'jawaban ekstrem berminyak harus membuat pq(oily) tinggi, '
            'bukan sebaran datar. pq=$pq');
  });

  test('tanpa jawaban sama sekali tetap sebaran datar', () {
    final Answers kosong = {for (final id in idPertanyaan) id: null};
    final pq = questionnaireSkin(kosong, skinCfg);
    for (final v in pq) {
      expect(v, closeTo(1 / pq.length, 1e-9));
    }
  });

  test('jawaban kondisi (q3) terbaca oleh questionnaireCondition', () {
    final cfg = (skinCfg['condition'] as Map?) == null
        ? condCfg
        : (skinCfg['condition'] as Map).cast<String, dynamic>();
    final cfgPakai = cfg.containsKey('acne_group') ? cfg : condCfg;
    final tanpa = questionnaireCondition(
      {for (final id in idPertanyaan) id: null},
      cfgPakai,
    );
    final dengan = questionnaireCondition(
      {for (final id in idPertanyaan) id: null, 'q3': 5, 'q6': 5, 'q7': 5},
      cfgPakai,
    );
    expect(dengan, isNot(equals(tanpa)),
        reason: 'jawaban jerawat/komedo/bekas harus mengubah sebaran kondisi');
  });
}
