import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afaskin/core/theme/app_theme.dart';
import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/analysis/result_page.dart';
import 'package:afaskin/features/recommendation/recommendation_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart' show ByteData, FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Golden render peta carousel.
///
/// Bukan sekadar pemeriksaan angka: golden ini menyimpan hasil render supaya
/// tata letak tiga halaman peta (depan + dua samping) bisa dilihat langsung
/// dan dibandingkan setelah perubahan desain. Jalankan dengan
/// `flutter test --update-goldens test/features/results/peta_carousel_golden_test.dart`
/// untuk memperbarui gambar acuan.
AnalysisResult _hasil() {
  final d =
      jsonDecode(File('assets/mock/analyze_success.json').readAsStringSync())
          as Map<String, dynamic>;
  final pertama = (d['conditions'] as List).first as Map<String, dynamic>;
  (pertama['spots'] as List).add({
    'x': 0.62,
    'y': 0.48,
    'size': 0.16,
    'label': pertama['label'],
    'region': 'right_cheek',
    'view_index': 1,
  });
  return AnalysisResult.fromJson(d);
}

/// Memuat font aplikasi ke mesin render test.
///
/// Tanpa ini flutter_test memakai font Ahem yang menggambar setiap huruf
/// sebagai balok hitam, sehingga golden tidak bisa dinilai secara visual —
/// label "Depan" dan nama kondisi tampak sebagai kotak.
Future<void> _muatFont() async {
  final loader = FontLoader('Belleza')
    ..addFont(
      Future.value(
        ByteData.view(
          File('assets/fonts/belleza/Belleza-Regular.ttf')
              .readAsBytesSync()
              .buffer,
        ),
      ),
    );
  await loader.load();
  final etna = FontLoader('Etna')
    ..addFont(
      Future.value(
        ByteData.view(
          File('assets/fonts/etna/Placeholder-LeagueSpartan-Bold.ttf')
              .readAsBytesSync()
              .buffer,
        ),
      ),
    );
  await etna.load();
}

void main() {
  setUpAll(_muatFont);

  testWidgets('render peta carousel tiga halaman', (tester) async {
    final wajah = File('test/fixtures/vision_face.jpg').readAsBytesSync();
    final result = _hasil();

    tester.view.physicalSize = const Size(420, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          recommendationsProvider(
            analysisId: result.analysisId,
          ).overrideWith((ref) async => const <Product>[]),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(
            body: ResultView(
              result: result,
              photo: Uint8List.fromList(wajah),
              sidePhotos: [
                Uint8List.fromList(wajah),
                Uint8List.fromList(wajah),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // Tunggu gambar ter-decode supaya golden tidak menangkap kotak kosong.
    await tester.runAsync(() => Future<void>.delayed(
          const Duration(milliseconds: 500),
        ));
    await tester.pump(const Duration(milliseconds: 200));

    await expectLater(
      find.byType(ResultView),
      matchesGoldenFile('goldens/peta_carousel.png'),
    );
  });
}
