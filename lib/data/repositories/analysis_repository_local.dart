import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:afaskin/core/config/env.dart';
import 'package:afaskin/core/l10n/app_strings.dart';
import 'package:afaskin/core/network/failures.dart';
import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/capture/photo_processing.dart';
import 'package:afaskin/data/repositories/analysis_repository.dart';
import 'package:afaskin/ml/face_mesh.dart';
import 'package:afaskin/ml/fusion.dart';
import 'package:afaskin/ml/ml_engine.dart';
import 'package:afaskin/ml/ml_texts.dart';
import 'package:afaskin/ml/profile_store.dart';
import 'package:afaskin/ml/vision.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Semua analisis berjalan di HP: ML Kit Face Mesh -> quality gate & ROI ->
/// CNN tipe kulit + CNN kondisi kulit (TFLite) -> late fusion dengan kuesioner
/// -> rekomendasi dari katalog bawaan. Tidak ada server dan tidak butuh internet.
class AnalysisRepositoryLocal implements AnalysisRepository {
  AnalysisRepositoryLocal({
    required Future<MlEngine> engine,
    required this.profiles,
    required AssetBundle bundle,
    FaceMeshService? faceMesh,
  }) : _engine = engine,
       _bundle = bundle,
       _faceMesh = faceMesh ?? FaceMeshService();

  final Future<MlEngine> _engine;
  final ProfileStore profiles;
  final AssetBundle _bundle;
  final FaceMeshService _faceMesh;

  Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on Failure {
      rethrow;
    } on Object catch (e, st) {
      debugPrint('Local analysis error: $e\n$st');
      // Sebutkan sebabnya: "coba lagi" saja tidak memberi tahu apa yang salah.
      throw ServerFailure(
        message: '${AppStrings.errorLocalAnalysis} ${localFailureCause(e)}',
      );
    }
  }


  @override
  Future<HealthStatus> health() => _guard(() async {
    final e = await _engine;
    return HealthStatus(
      status: 'ok',
      modelVersion: '${e.config['version']} | tipe kulit ${e.skinCfg['arch']} | kondisi ${e.conditionModel} | offline',
    );
  });

  @override
  Future<Questionnaire> getQuestionnaire() async => Questionnaire.fromJson(
    jsonDecode(await _bundle.loadString('assets/mock/questionnaire.json')) as Map<String, dynamic>,
  );

  @override
  Future<AnalysisResult> analyze({
    required Uint8List imageJpeg,
    required AnalyzePayload payload,
    List<Uint8List> sideImagesJpeg = const [],
    void Function(AnalysisStage stage)? onStage,
  }) => _guard(() async {
    final e = await _engine;
    onStage?.call(AnalysisStage.quality);
    final sw = Stopwatch()..start();

    final debug = <String, Object?>{};
    // Foto depan: wajib lolos quality gate.
    final ViewOutput front;
    try {
      final mesh = await _faceMesh.detect(imageJpeg);
      debug['front'] = {'faces': mesh.faces, 'points_mlkit': _pts(mesh.points)};
      front = await e.runView(jpeg: imageJpeg, points: mesh.points, faces: mesh.faces, side: false);
      (debug['front']! as Map)['points'] = _pts(front.points);
    } on QualityRejection catch (q) {
      throw QualityRejected(
        reasons: q.reasons,
        serverMessage: '${q.reasons.map((r) => MlTexts.qualityMessage[r] ?? r).join('. ')}.',
      );
    }
    onStage?.call(AnalysisStage.regions);
    final views = <String, String>{'front': 'ok'};
    final tiles = [...front.tileProbs];
    final regions = [...front.tileRegions];
    final rects = [...front.tileRects];
    final tileView = [for (var i = 0; i < front.tileProbs.length; i++) 0];
    final timing = <String, Map<String, int>>{'front': front.millis};
    // Foto samping disimpan bersama ROI-nya supaya sorotan area bisa memotong
    // dari foto samping, bukan hanya foto depan.
    final sideViews = <Map<String, Object>>[];

    // Foto samping (opsional): gagal quality gate -> diabaikan saja.
    for (final (i, side) in sideImagesJpeg.take(2).indexed) {
      final name = 'side_${i + 1}';
      try {
        final mesh = await _faceMesh.detect(side);
        debug[name] = {'faces': mesh.faces, 'points_mlkit': _pts(mesh.points)};
        final v = await e.runView(jpeg: side, points: mesh.points, faces: mesh.faces, side: true);
        (debug[name]! as Map)['points'] = _pts(v.points);
        (debug[name]! as Map)['tiles'] = v.tileProbs;
        (debug[name]! as Map)['regions'] = v.tileRegions;
        tiles.addAll(v.tileProbs);
        regions.addAll(v.tileRegions);
        rects.addAll(v.tileRects);
        tileView.addAll([for (var i = 0; i < v.tileProbs.length; i++) sideViews.length + 1]);
        sideViews.add({'jpeg': side, 'rois': v.rois});
        views[name] = 'ok';
        timing[name] = v.millis;
      } on QualityRejection catch (q) {
        views[name] = 'ignored: ${q.reasons.join(',')}';
      } on Object catch (e) {
        // Foto samping bersifat opsional. Sebelumnya hanya QualityRejection
        // yang ditangkap, sehingga satu kegagalan model pada foto samping
        // membatalkan analisis yang foto depannya sudah berhasil.
        debugPrint('Foto samping $name gagal, diabaikan: $e');
        views[name] = 'ignored: error ${e.runtimeType}';
      }
    }

    // Foto depan harus punya minimal satu petak; tanpa petak tidak ada yang
    // bisa dinilai dan seluruh perhitungan di bawah membagi nol.
    if (front.tileProbs.isEmpty) {
      throw StateError('no_tiles: tidak ada area kulit yang bisa dinilai');
    }

    onStage?.call(AnalysisStage.condition);
    final condClasses = (e.condCfg['classes'] as List).cast<String>();
    final scan = e.scanCfg;
    final agg = aggregateTiles(
      tiles,
      regions,
      condClasses,
      topK: scan['top_k'] as int,
      mode: (scan['aggregation'] as String?) ?? 'top_k',
    );
    final gateConf = ((scan['gate_conf'] as num?) ?? 0.6).toDouble();
    // Ambang untuk MENGGAMBAR kotak, terpisah dari ambang bukti visual.
    //
    // Sebelumnya keduanya 0,22 sehingga konsisten, tetapi pada wajah dengan
    // sebaran tajam hal itu menyembunyikan lesi: pada satu analisis nyata
    // (105 petak) agregat Acne 0,033 dan top-4 0,340, jadi kondisinya lolos
    // gerbang tampil, tetapi hanya 3-4 petak yang melewati 0,22 dan setelah
    // digabung tersisa SATU kotak. Pengguna melihat "banyak lesi tidak
    // dipetakkan" padahal lesinya terdeteksi.
    //
    // Kotak tetap diturunkan dari petak yang memang memilih kelas itu, bukan
    // dari nilai di bawah ambang acak, supaya peta tidak penuh kotak palsu.
    final boxConf = ((scan['box_conf'] as num?) ?? gateConf).toDouble();
    // Petak hanya digambar bila kelas ini benar-benar unggul di petak tersebut.
    final butuhJuaraKelas = (scan['box_requires_winner'] as bool? ?? false);
    final evidence = visualEvidence(tiles, condClasses, conf: gateConf);
    final q = payload.questionnaire;
    // Kunci jawaban dari kuesioner adalah huruf KECIL (`q1`..`q7`) — lihat
    // `_answers` di questionnaire_page.dart dan `assets/mock/questionnaire.json`.
    // Dulu di sini dibaca `q['q$i']` lalu dipetakan ke `Q$i`, sehingga
    // `answers['Q1']` SELALU null: seluruh jawaban pengguna dibuang tanpa
    // terlihat, dan keyakinan tipe kulit keluar sebagai CNN mentah (terukur
    // 52% di emulator padahal jawaban lengkap sudah diisi).
    //
    // Sekarang dibaca apa adanya dengan kunci kecil, dan `fusion.dart` memakai
    // kunci kecil yang sama.
    final answers = <String, int?>{for (var i = 1; i <= 7; i++) 'q$i': q['q$i']};
    // Q1 sengaja TIDAK dipaksa 3. Nilai 3 berarti "kulit normal" dengan
    // keyakinan penuh, sementara pengguna yang melewati pertanyaan tidak
    // menyatakan apa pun. Diukur pada 133 subjek uji: paksaan itu menurunkan
    // akurasi tipe kulit 48,9% -> 24,1% seraya menampilkan keyakinan 71,2%.
    // Tanpa jawaban, questionnaireSkin mengembalikan sebaran datar dan bobot
    // otomatis berpindah ke foto (lihat alphaAdaptif di fusion.dart).
    answers['q3'] ??= 1;
    // Foto samping sengaja tidak menghasilkan tipe kulit, dan model bisa gagal
    // memberi keluaran walau petaknya ada. Dulu `front.pSkin!` di sini melempar
    // TypeError dan seluruh analisis berhenti dengan pesan "kesalahan saat
    // menjalankan model". Sekarang jatuh ke sebaran datar: hasilnya dianggap
    // tidak informatif, bukan menggagalkan analisis.
    final pSkinFront = front.pSkin;
    final pSkinUse = (pSkinFront != null && pSkinFront.length == 3)
        ? pSkinFront
        : const <double>[1 / 3, 1 / 3, 1 / 3];
    final prof = predictProfile(
      pSkinCnn: pSkinUse,
      pCondCnn: agg.probs,
      answers: answers,
      skinCfg: e.skinCfg,
      condCfg: e.condCfg,
      condModelCfg: e.condModelCfg,
    );

    final skin = prof.pSkin.entries.isEmpty
        ? 'normal'
        : prof.pSkin.entries.reduce((a, b) => b.value > a.value ? b : a).key;
    final minP = (scan['min_condition_p'] as num).toDouble();

    // Keyakinan yang ditampilkan = P(kondisi ini ADA di wajah), bukan porsi di
    // dalam distribusi 10 kelas. Dulu jerawat bisa tampil 13% pada wajah yang
    // jelas berjerawat, karena jerawat dan bekas jerawat berebut satu jatah
    // 100%. Sekarang tiap kondisi dinilai sendiri-sendiri, jadi dua kondisi
    // yang benar-benar ada bisa sama-sama tinggi.
    final presence = presenceProbs(
      tiles,
      condClasses,
      (e.condModelCfg['presence'] as Map?)?.cast<String, dynamic>() ?? const {},
    );

    // Tampil hanya kalau (1) keyakinan akhir cukup dan (2) model citra
    // sendiri melihat kondisi itu di cukup banyak patch. Pengecualian: kelas yang
    // Model v2 sudah bisa melihat bekas jerawat dari foto (AUC 0,926 pada 158
    // gambar berlabel), jadi jalur `questionnaire_only` untuk Scars dihapus:
    // setiap kondisi kini wajib punya bukti visual dari model.
    // Bukti visual: rata-rata k patch terkuat untuk kelas ini.
    //
    // Ambang "jumlah patch di atas X" yang lama membuang lesi selfie: lesi di
    // selfie hanya terlihat di 4-5 patch dari 26, dan patch-patch itu pun
    // keyakinannya rendah karena lesinya kecil. Diukur pada 947 wajah uji:
    // aturan lama (min 3 patch >= 0,35) menemukan kondisi pada 57,9% wajah
    // berlesi; rata-rata top-4 dengan ambang 0,38 menemukan 79,1%, dan wajah
    // bersih yang tetap kosong hanya turun 95,0% -> 88,4%.
    final topK = (scan['gate_top_k'] as int?) ?? 4;
    final topA = ((scan['gate_top_conf'] as num?) ?? 0.38).toDouble();
    // Ambang bukti visual boleh berbeda per kelas. Model yang dilatih ulang pada
    // label yang diperbaiki (spot bukan Scars, kotak hampa dibuang) memberi bukti
    // Scars jauh lebih tipis daripada Acne di petak wajah utuh: top-4 Scars hanya
    // 0,150 median pada wajah berbekas, sementara Acne 0,374 pada wajah berjerawat.
    // Satu ambang 0,38 untuk semua kelas karena itu menyembunyikan Scars sepenuhnya
    // (0 dari 12 wajah berbekas). Ambang per kelas memulihkannya tanpa menaikkan
    // false positive di wajah bersih, yang top-4 Scars-nya 0,039 median.
    final byClass =
        (scan['gate_top_conf_by_class'] as Map?)?.cast<String, dynamic>() ?? const {};

    // Yang tampil tetap dipilih dengan aturan lama (porsi pCond + bukti visual)
    // supaya perilaku "kondisi mana yang muncul" tidak berubah; yang diganti
    // hanya angka keyakinan yang dibaca pengguna.
    // Yang tampil dipilih dengan bukti visual saja. Syarat rata-rata seluruh
    // petak dicabut: ia menahan lesi terlokalisasi (dahi) tanpa pernah menahan
    // wajah bersih. Alasannya dan angkanya ada di `layakTampil` (fusion.dart).
    final conds = [
      for (final c in prof.pCond.entries)
        if (c.key != 'Clear' &&
            condClasses.contains(c.key) &&
            layakTampil(
              buktiVisual: topKMean(
                tiles,
                condClasses.indexOf(c.key),
                topK,
              ),
              ambangVisual:
                  (byClass[c.key] as num?)?.toDouble() ?? topA,
              minRata: minP,
            ))
          MapEntry(c.key, presence[c.key] ?? c.value),
    ];
    mergeSortDesc(conds, (c) => c.value);

    // Lokasi lesi: patch yang probabilitasnya untuk kondisi ini melampaui
    // ambang bukti visual. Kotak yang saling menumpuk digabung supaya lesi
    // tidak tampil sebagai tumpukan kotak yang warnanya jadi tidak jelas.
    final spotsByCond = <String, List<Map<String, Object>>>{};
    for (var i = 0; i < tiles.length && i < rects.length; i++) {
      final probs = tiles[i];

      // SATU PETAK HANYA BOLEH MENJADI SATU KOTAK.
      //
      // Dulu setiap kelas yang lolos `boxConf` membuat kotaknya sendiri untuk
      // petak yang sama. Akibatnya satu petak menghasilkan kotak Acne dan kotak
      // Scars di posisi yang PERSIS sama; kotak yang digambar belakangan
      // menutupi yang lebih dulu. Terukur di emulator: legenda menampilkan
      // "Jerawat 2" (merah) dan "Bekas jerawat 5" (biru), tetapi seluruh kotak
      // di peta tampak biru karena 2 kotak merah tertimbun kotak biru — warna
      // per kelasnya benar, hanya tidak pernah terlihat.
      //
      // Perbaikannya: pilih satu kelas terbaik per petak dari kelas yang MEMANG
      // sedang ditampilkan. Cakupan tidak berkurang (petak yang lolos tetap
      // menghasilkan kotak), yang hilang hanya kotak kembar yang menimpa.
      var ciTerbaik = -1;
      var pTerbaik = 0.0;
      for (final c in conds) {
        final ci = condClasses.indexOf(c.key);
        if (ci < 0 || ci >= probs.length || probs[ci] < boxConf) continue;
        if (probs[ci] > pTerbaik) {
          pTerbaik = probs[ci];
          ciTerbaik = ci;
        }
      }
      if (ciTerbaik < 0) continue;
      final c = conds.firstWhere((e) => condClasses.indexOf(e.key) == ciTerbaik);
      if (butuhJuaraKelas) {
        var juara = 0;
        for (var j = 1; j < probs.length; j++) {
          if (probs[j] > probs[juara]) juara = j;
        }
        // Petak yang dimenangkan kelas lain tidak boleh menjadi kotak kelas
        // ini: itu sumber kotak palsu pada peta wajah bersih.
        if (juara != ciTerbaik) continue;
      }
      final r = rects[i];
      (spotsByCond[c.key] ??= []).add({
        'x': r[0] + r[2] / 2,
        'y': r[1] + r[3] / 2,
        'size': r[2],
        // Nama enum di JSON berhuruf kecil ('acne'), sedangkan c.key
        // berhuruf besar ('Acne'). Tanpa toLowerCase, spot dibaca kembali
        // sebagai `unknown` sehingga warnanya jatuh ke warna cadangan.
        'label': c.key.toLowerCase(),
        'region': regions[i],
        // Model membaca kunci ini sebagai `view_index`. Sebelumnya ditulis
        // 'view', sehingga seluruh lesi dari foto samping terbaca sebagai
        // foto depan dan kotaknya menempel di posisi yang salah pada foto
        // wajah depan.
        'view_index': tileView[i],
      });
    }
    // Patch bertumpuk (stride 0,6 patch) menghasilkan beberapa kotak untuk satu
    // lesi; gabungkan dulu, lalu sisakan yang paling kuat buktinya supaya peta
    // tidak penuh kotak. Tanpa batas ini satu wajah bisa tampil 40+ kotak dan
    // lesinya justru tidak terbaca.
    // Pagu ini memotong dari belakang setelah kotak diurutkan menurut bukti.
    // Dengan satu lesi menyumbang 2-4 petak (stride 0,55), pagu 16 hanya
    // menyisakan 4-5 lesi nyata — catatan di ml_config mencatat satu foto punya
    // 26 lesi sementara aplikasi berhenti di 8 sebelum pagu dinaikkan. Nilai
    // 24 memberi ruang ~8-12 lesi tanpa membuat peta penuh: penggabungan sudah
    // dibatasi luas 2,2 kali sisi petak, jadi kotak tidak bisa menelan bidang.
    final maxSpots = (scan['max_spots_per_condition'] as int?) ?? 8;
    for (final entry in spotsByCond.entries) {
      final merged = gabungBertumpuk(entry.value);
      spotsByCond[entry.key] = merged.length > maxSpots
          ? merged.sublist(0, maxSpots)
          : merged;
    }
    final createdAt = DateTime.now();
    final id = _uuid();
    await profiles.save(id, prof, createdAt);
    debugPrint(
      'AFASkin analisis lokal: ${sw.elapsedMilliseconds} ms, '
      'model kondisi ${e.conditionModel}, ${tiles.length} patch, views=$views, waktu=$timing',
    );
    debugPrint(
      'AFASkin CNN: skin=${front.pSkin} | kondisi (agregat)=${agg.probs.map((v) => v.toStringAsFixed(3)).toList()} '
      '| bukti visual=${{for (final e in evidence.entries) if (e.value.count > 0) e.key: e.value.count}} '
      '| top4=${{for (var i = 0; i < condClasses.length; i++) condClasses[i]: topKMean(tiles, i, topK).toStringAsFixed(3)}} '
      '| fusion=${prof.toJson()} | tampil=${conds.map((c) => c.key).toList()}',
    );
    if (Env.mlDebug) {
      (debug['front']! as Map)
        ..['tiles'] = front.tileProbs
        ..['regions'] = front.tileRegions
        ..['rois'] = front.rois
        ..['p_skin_cnn'] = front.pSkin;
      debug
        ..['aggregated'] = agg.probs
        ..['answers'] = answers
        ..['profile'] = prof.toJson()
        ..['condition_model'] = e.conditionModel;
      await _writeDebug(id, imageJpeg, sideImagesJpeg, debug);
    }

    return AnalysisResult.fromJson({
      'analysis_id': id,
      'created_at': createdAt.toIso8601String(),
      'quality': {'passed': true, 'sharpness': front.sharpness, 'brightness': front.brightness},
      'skin_type': {'label': skin, 'confidence': prof.pSkin[skin], 'probs': prof.pSkin},
      'conditions': [
        for (final c in conds.take(e.scanCfg['max_conditions'] as int))
          {
            'label': c.key.toLowerCase(),
            'probability': c.value,
            'regions': agg.where[c.key],
            'spots': spotsByCond[c.key] ?? const <Map<String, Object>>[],
            'labels': [
              for (final r in (agg.where[c.key] ?? const <String>[]))
                MlTexts.regionLabelOf(r),
            ],
            'description': c.key == 'Acne'
                // Jerawat di dagu, hidung dan pipi punya pemicu berbeda, jadi
                // kalimatnya mengikuti area lesi terbanyak alih-alih satu teks
                // umum yang terbaca sebagai tempelan.
                ? MlTexts.acneDescription([
                    for (final r in (agg.where[c.key] ?? const <String>[]))
                      MlTexts.regionLabelOf(r),
                  ])
                : MlTexts.condition[c.key.toLowerCase()]?.$2,
          },
      ],
      'rois': front.rois,
      'fusion': {'alpha': e.condModelCfg['alpha']},
      'disclaimer': MlTexts.disclaimer,
    });
  });

  SkinProfile _profile(String analysisId) {
    final p = profiles.read(analysisId);
    if (p == null) throw const ServerFailure(statusCode: 404, message: 'Analisis tidak ditemukan.');
    return p;
  }

  @override
  Future<List<Product>> getRecommendations({
    required String analysisId,
    ProductCategory? category,
    int? maxPrice,
  }) => _guard(() async {
    final e = await _engine;
    final items = e.recommender.recommend(
      _profile(analysisId),
      category: category == null || category == ProductCategory.unknown ? null : category.name,
      maxPrice: maxPrice,
    );
    return [for (final m in items) Product.fromJson(m)];
  });

  @override
  Future<Product> getProduct(String id) => _guard(() async {
    final e = await _engine;
    final x = e.recommender.byId[id];
    if (x == null) throw const ServerFailure(statusCode: 404, message: 'Produk tidak ditemukan.');
    // Alasan & peringatan mengikuti analisis terbaru.
    final p = profiles.latest() ??
        const SkinProfile(pSkin: {'normal': 1}, pCond: {'Clear': 1}, sensitive: false);
    return Product.fromJson(e.recommender.item(x, e.recommender.scoreOf(id, p), p, detail: true));
  });
}

/// ML_DEBUG saja: simpan bahan diagnosis ke folder aplikasi (bisa ditarik lewat adb).
Future<void> _writeDebug(String id, Uint8List front, List<Uint8List> sides, Map<String, Object?> data) async {
  try {
    final base = await getExternalStorageDirectory();
    if (base == null) return;
    final dir = Directory('${base.path}/ml_debug/$id')..createSync(recursive: true);
    File('${dir.path}/front.jpg').writeAsBytesSync(front);
    for (final (i, s) in sides.indexed) {
      File('${dir.path}/side_${i + 1}.jpg').writeAsBytesSync(s);
    }
    File('${dir.path}/debug.json').writeAsStringSync(jsonEncode(data));
    debugPrint('AFASkin ML_DEBUG: ${dir.path}');
  } on Object catch (e) {
    debugPrint('AFASkin ML_DEBUG gagal: $e');
  }
}

List<List<double>>? _pts(List<(double, double)>? p) => p?.map((q) => [q.$1, q.$2]).toList();

String _uuid() {
  final r = math.Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// Gabungkan kotak lesi yang benar-benar bertumpuk menjadi satu area.
///
/// Patch dipotong dengan stride separuh sisi patch, jadi satu lesi memunculkan
/// 2-4 kotak yang saling menimpa. Dua petak dianggap satu lesi bila kotaknya
/// bersentuhan/bertumpuk, atau pusatnya lebih dekat dari 0,75 sisi petak.
///
/// Penyatuan hanya terjadi antar kelas yang sama dan pada foto yang sama.
/// Sebelumnya tidak ada syarat itu, sehingga jerawat dan bekas jerawat yang
/// berdekatan digabung menjadi satu kotak dan salah satunya hilang dari peta.
///
/// Setelah kelompok terbentuk, ada **tahap akhir** yang menggabungkan kotak
/// mana pun yang masih bertumpuk lebih dari separuh luasnya. Dua kelompok yang
/// tumbuh dari titik berbeda bisa berakhir saling menimpa, dan itulah yang di
/// layar terlihat sebagai tumpukan kotak berantakan. Tahap ini mengulang sampai
/// tidak ada lagi kotak yang bertumpuk.
///
/// Kotak hasil gabungan memakai **kotak pembatas** seluruh anggotanya (bukan
/// tetap seukuran satu patch), supaya lesi luas tampil seluas areanya. Sisi
/// dibatasi 0,45 lebar foto agar satu area tidak menelan seluruh peta.
List<Map<String, Object>> gabungBertumpuk(List<Map<String, Object>> spots) {
  if (spots.length < 2) return spots;

  // Dibaca dengan nilai cadangan: fungsi ini dulu melempar Null check dan
  // menggagalkan seluruh analisis hanya karena satu kunci tidak ada.
  double angka(Map<String, Object> m, String kunci, [double cadangan = 0]) =>
      (m[kunci] as num?)?.toDouble() ?? cadangan;

  (double, double, double, double) kotak(Map<String, Object> m) {
    final x = angka(m, 'x'), y = angka(m, 'y'), s = angka(m, 'size');
    return (x - s / 2, y - s / 2, x + s / 2, y + s / 2);
  }

  /// Bagian luas kotak terkecil yang bertumpuk dengan kotak lain (0-1).
  double tumpang(Map<String, Object> a, Map<String, Object> b) {
    final (al, at, ar, ab) = kotak(a);
    final (bl, bt, br, bb) = kotak(b);
    final l = math.max(al, bl), t = math.max(at, bt);
    final r = math.min(ar, br), b0 = math.min(ab, bb);
    if (r <= l || b0 <= t) return 0;
    final irisan = (r - l) * (b0 - t);
    final kecil = math.min((ar - al) * (ab - at), (br - bl) * (bb - bt));
    return kecil <= 0 ? 0 : irisan / kecil;
  }

  // Batas sebaran satu kelompok, sebagai proporsi lebar/tinggi foto.
  //
  // Menyambung petak yang bertumpuk saja tidak cukup: dengan berantai, seluruh
  // bidang jerawat di satu pipi ikut menyatu menjadi satu kotak raksasa dan lesi
  // lain tidak terpetakan — persis keluhan "banyak lesi tapi cuma 2 kotak".
  //
  // Batas sebaran dihitung dari ukuran kotak yang benar-benar tergambar, bukan
  // angka tetap. Angka tetap 0,16 dulu salah untuk dua jenis masukan sekaligus:
  //
  //   spot dari aplikasi: `size` = sisi petak 0,15, tetapi kotak yang digambar
  //   hanya 0,5 x size = 0,075. Dengan batas tetap 0,16, dua petak berjarak
  //   0,041 (sebaran + sisi petak = 0,19) GAGAL menyatu padahal jelas satu lesi.
  //
  //   data uji memakai `size` = 0,15 sebagai kotak tergambar. Batas 0,16 di
  //   bawah dua kotak (0,20) sehingga tiga kotak berderet tidak menyatu.
  //
  // Karena itu batasnya relatif terhadap `size`, sama dengan ukuran yang dipakai
  // `sebaran()` menghitung luas kotak pembatas. Dengan faktor 2,2:
  //
  //   geometri aplikasi (size 0,074): batas 0,163
  //     dua petak   (0,041 + 0,074 = 0,115) menyatu
  //     tiga petak  (0,082 + 0,074 = 0,158) menyatu
  //     empat petak (0,123 + 0,074 = 0,197) dipisah
  //
  //   data uji lama (size 0,15): batas 0,330, jadi dua sampai tiga kotak
  //   berjarak 0,05-0,10 tetap menyatu seperti yang diharapkan tesnya.
  //
  // Dua sampai tiga kotak yang menutupi satu lesi menyatu (sesuai permintaan
  // "yang berdekatan jadi satu kotak besar"), empat ke atas dipisah supaya
  // bidang jerawat tidak kembali menjadi satu kotak raksasa.
  const faktorSebaran = 2.2;

  /// Sebaran kotak kelompok bila [calon] ikut masuk.
  double sebaran(List<Map<String, Object>> grup, Map<String, Object> calon) {
    var x1 = double.infinity, y1 = double.infinity;
    var x2 = -double.infinity, y2 = -double.infinity;
    for (final m in [...grup, calon]) {
      final (l, t, r, b) = kotak(m);
      x1 = math.min(x1, l);
      y1 = math.min(y1, t);
      x2 = math.max(x2, r);
      y2 = math.max(y2, b);
    }
    return math.max(x2 - x1, y2 - y1);
  }

  /// Dua petak dianggap satu lesi bila kotaknya bersentuhan/bertumpuk, atau
  /// pusatnya lebih dekat dari 0,75 sisi petak (satu lesi memang muncul di
  /// beberapa petak bertetangga karena stride 0,55).
  ///
  /// Hanya antar kelas yang sama dan pada foto yang sama. Sebelumnya syarat itu
  /// tidak ada, sehingga jerawat dan bekas jerawat yang berdekatan digabung
  /// menjadi satu kotak dan salah satunya hilang dari peta.
  bool sejenis(Map<String, Object> a, Map<String, Object> b) {
    if (((a['view_index'] as int?) ?? 0) != ((b['view_index'] as int?) ?? 0)) {
      return false;
    }
    if ((a['label'] as String?) != (b['label'] as String?)) return false;
    if (tumpang(a, b) > 0.05) return true;
    final dx = angka(a, 'x') - angka(b, 'x');
    final dy = angka(a, 'y') - angka(b, 'y');
    final batas = math.min(angka(a, 'size'), angka(b, 'size')) * 0.75;
    return dx * dx + dy * dy < batas * batas;
  }

  /// Kotak pembatas seluruh anggota, sisi dibatasi 0,45 lebar foto.
  Map<String, Object> rangkum(List<Map<String, Object>> anggota) {
    var x1 = double.infinity, y1 = double.infinity;
    var x2 = -double.infinity, y2 = -double.infinity;
    for (final a in anggota) {
      final (l, t, r, b) = kotak(a);
      x1 = math.min(x1, l);
      y1 = math.min(y1, t);
      x2 = math.max(x2, r);
      y2 = math.max(y2, b);
    }
    final awal = anggota.first;
    return {
      'x': (x1 + x2) / 2,
      'y': (y1 + y2) / 2,
      'size': math.min(math.max(x2 - x1, y2 - y1), 0.45),
      // Jumlah patch pendukung: dipakai untuk mengurutkan kotak, supaya yang
      // tampil lebih dulu adalah lesi dengan bukti terkuat.
      'support': anggota.fold<int>(0, (n, a) => n + ((a['support'] as int?) ?? 1)),
      'label': (awal['label'] as String?) ?? 'clear',
      'region': (awal['region'] as String?) ?? 'unknown',
      // Kuncinya 'view_index', sama dengan yang ditulis saat menyusun spot dan
      // yang dibaca ConditionSpot.fromJson. Sebelumnya di sini masih 'view',
      // sehingga `awal['view']!` melempar "Null check operator used on a null
      // value" setiap kali ada dua lesi atau lebih untuk digabung. Akibatnya
      // setiap analisis yang menemukan lebih dari satu lesi gagal total dengan
      // pesan "kesalahan saat menjalankan model", dan hanya wajah tanpa lesi
      // yang tampak "berhasil".
      'view_index': (awal['view_index'] as int?) ?? 0,
    };
  }

  final sisa = List<Map<String, Object>>.from(spots);
  final hasil = <Map<String, Object>>[];

  while (sisa.isNotEmpty) {
    final anggota = <Map<String, Object>>[sisa.removeAt(0)];

    // Ulangi sampai tidak ada petak lain yang menyentuh kelompok yang sedang
    // membesar, supaya rangkaian petak berderet ikut menyatu — tetapi berhenti
    // begitu kelompoknya melebar melewati batasSebaran.
    var berubah = true;
    while (berubah) {
      berubah = false;
      for (var j = sisa.length - 1; j >= 0; j--) {
        final calon = sisa[j];
        final nyambung =
            anggota.any((a) => sejenis(a, calon)) &&
            sebaran(anggota, calon) <=
                faktorSebaran * angka(calon, 'size');
        if (!nyambung) continue;
        anggota.add(sisa.removeAt(j));
        berubah = true;
      }
    }
    hasil.add(rangkum(anggota));
  }

  // Tahap akhir: dua kelompok yang tumbuh dari titik berbeda masih bisa saling
  // menimpa, dan itulah yang di layar terlihat sebagai tumpukan kotak
  // berantakan. Gabungkan sampai tidak ada lagi kotak yang bertumpuk lebih dari
  // separuh luasnya, dengan syarat hasil gabungannya masih di bawah batas
  // sebaran supaya tidak kembali menjadi kotak raksasa.
  var adaTumpuk = true;
  while (adaTumpuk) {
    adaTumpuk = false;
    for (var i = 0; i < hasil.length && !adaTumpuk; i++) {
      for (var j = i + 1; j < hasil.length; j++) {
        final a = hasil[i], b = hasil[j];
        if (!sejenis(a, b)) continue;
        if (tumpang(a, b) <= 0.5) continue;
        if (sebaran([a], b) > faktorSebaran * angka(b, 'size')) continue;
        hasil[i] = rangkum([a, b]);
        hasil.removeAt(j);
        adaTumpuk = true;
        break;
      }
    }
  }

  // Bukti terkuat lebih dulu; batas jumlah kotak memotong dari belakang.
  hasil.sort((a, b) =>
      ((b['support'] as int?) ?? 0).compareTo((a['support'] as int?) ?? 0));

  // Kotak yang bertumpuk lebih dari separuh tetapi tidak boleh disatukan
  // (karena gabungannya akan melewati batasSebaran) tetap terlihat berantakan
  // kalau dibiarkan. Buang yang buktinya lebih lemah: satu lesi cukup satu
  // kotak, dan kotak yang kalah hanya menambah kekacauan tanpa menambah
  // informasi.
  final bersih = <Map<String, Object>>[];
  for (final k in hasil) {
    final tabrak = bersih.any((b) => sejenis(k, b) && tumpang(k, b) > 0.5);
    if (!tabrak) bersih.add(k);
  }
  return bersih;
}


/// Sebab kegagalan analisis lokal dalam bahasa yang bisa dibaca pengguna.
///
/// Dipisah dari kelas supaya bisa diuji tanpa menjalankan model: pengguna perlu
/// tahu kenapa analisisnya gagal, bukan hanya "coba lagi". Setiap sebab yang
/// mungkin disebut harus punya kalimat sendiri, karena "kesalahan saat
/// menjalankan model (StateError)" tidak memberi tahu apa pun yang bisa
/// ditindaklanjuti.
String localFailureCause(Object error) {
  if (error is StateError) {
    final m = error.message;
    if (m.contains('no_face')) return 'wajah tidak terdeteksi di foto.';
    if (m.contains('no_tiles')) {
      return 'tidak ada area kulit yang bisa dinilai. Coba foto ulang dengan '
          'wajah lebih dekat dan pencahayaan lebih terang.';
    }
    if (m.contains('model tidak memberi keluaran') ||
        m.contains('tidak bulat per petak')) {
      return 'model tidak selesai menghitung. Coba analisis ulang; kalau tetap '
          'gagal, tutup lalu buka lagi aplikasinya.';
    }
    return 'model menolak foto ($m).';
  }
  if (error is PhotoDecodeException) return 'foto tidak bisa dibaca.';
  if (error is RangeError) {
    return 'data hasil model tidak lengkap. Coba analisis ulang.';
  }
  if (error is TypeError) {
    return 'model memberi hasil yang tidak dikenali. Coba analisis ulang.';
  }
  if (error is OutOfMemoryError) {
    return 'memori perangkat tidak cukup. Tutup aplikasi lain lalu coba lagi.';
  }
  return 'terjadi kesalahan saat menjalankan model (${error.runtimeType}). '
      'Coba analisis ulang.';
}
