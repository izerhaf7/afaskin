import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afaskin/core/theme/app_theme.dart';
import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/analysis/face_map.dart';
import 'package:afaskin/features/analysis/result_page.dart';
import 'package:afaskin/features/recommendation/recommendation_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

/// Peta wajah harus punya satu halaman per foto yang dianalisis.
///
/// Sebelumnya hanya foto depan yang dipetakan, sehingga lesi di pipi samping
/// dideteksi model (tileView menandainya) tetapi tidak pernah tergambar. Test
/// ini mengunci jumlah halaman agar regresi itu tidak kembali.
Map<String, dynamic> _mock() =>
    jsonDecode(File('assets/mock/analyze_success.json').readAsStringSync())
        as Map<String, dynamic>;

/// Fixture asli aplikasi, dengan satu lesi tambahan di `viewIndex` tertentu.
AnalysisResult _hasil({int? lesiDiView}) {
  final d = _mock();
  if (lesiDiView != null) {
    final pertama = (d['conditions'] as List).first as Map<String, dynamic>;
    (pertama['spots'] as List).add({
      'x': 0.6,
      'y': 0.45,
      'size': 0.14,
      'label': pertama['label'],
      'region': 'right_cheek',
      'view_index': lesiDiView,
    });
  }
  return AnalysisResult.fromJson(d);
}

/// JPEG persegi kecil (120x120), meniru hasil crop analisis.
Future<Uint8List> _fotoPersegi() async {
  final src = img.Image(width: 120, height: 120);
  img.fill(src, color: img.ColorRgb8(200, 170, 150));
  return Uint8List.fromList(img.encodeJpg(src));
}

Future<void> _pump(
  WidgetTester tester,
  AnalysisResult result, {
  List<Uint8List> samping = const [],
  Uint8List? foto,
}) async {
  tester.view.physicalSize = const Size(420, 9000);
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
            photo: foto,
            sidePhotos: samping,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  // Peta men-decode JPEG lewat instantiateImageCodec, yang butuh event loop
  // sungguhan; tanpa runAsync gambarnya tidak pernah selesai dan peta jatuh ke
  // mode skema berasio 3:4, sehingga rasio persegi tidak pernah teruji.
  if (foto != null || samping.isNotEmpty) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('tanpa foto samping hanya satu peta, tanpa carousel', (
    tester,
  ) async {
    await _pump(tester, _hasil());
    expect(find.byType(PageView), findsNothing);
    expect(find.byType(FaceMap), findsOneWidget);
  });

  testWidgets('dengan foto samping, peta menjadi carousel satu halaman per foto',
      (tester) async {
    final samping = [
      Uint8List.fromList([4, 5, 6]),
      Uint8List.fromList([7, 8, 9]),
    ];
    await _pump(
      tester,
      _hasil(lesiDiView: 2),
      samping: samping,
    );

    expect(find.byType(PageView), findsOneWidget);
    // Satu halaman per view (depan + 2 samping). Jumlahnya dibuktikan dengan
    // menggeser sampai halaman terakhir, karena PageView membangun halaman
    // secara lazy sehingga find.byType menghitung yang terlihat saja.

    // Halaman pertama = foto depan, hanya memuat lesi view 0.
    expect(
      tester.widget<FaceMap>(find.byType(FaceMap)).areas.every(
            (a) => a.viewIndex == 0,
          ),
      isTrue,
      reason: 'halaman depan tidak boleh memuat lesi dari view lain',
    );

    // Geser ke halaman terakhir: lesi view 2 harus tergambar di sana, bukan
    // dibuang seperti sebelumnya.
    for (var i = 0; i < 2; i++) {
      await tester.drag(find.byType(PageView), const Offset(-400, 0));
      await tester.pumpAndSettle();
    }

    expect(
      tester.widget<FaceMap>(find.byType(FaceMap)).areas.any(
            (a) => a.viewIndex == 2,
          ),
      isTrue,
      reason: 'lesi dari foto samping harus muncul di peta samping',
    );
  });

  testWidgets('penanda halaman menunjukkan jumlah foto yang dianalisis', (
    tester,
  ) async {
    await _pump(
      tester,
      _hasil(),
      samping: [
        Uint8List.fromList([4, 5, 6]),
        Uint8List.fromList([7, 8, 9]),
      ],
    );
    // Tiga foto = tiga titik. Dibaca dari widget, bukan dari piksel golden:
    // pembacaan visual pernah salah menghitung, sedangkan angka ini pasti.
    expect(tester.widget<ViewDots>(find.byType(ViewDots)).count, 3);
  });

  testWidgets('ukuran peta sama dengan sebelum ada carousel, dan persegi', (
    tester,
  ) async {
    // Foto nyata, bukan byte palsu: dengan byte palsu peta jatuh ke mode skema
    // berasio 3:4 sehingga rasio persegi tidak pernah teruji. Foto analisis
    // selalu hasil crop persegi, jadi fixture-nya persegi.
    final foto = await _fotoPersegi();

    await _pump(tester, _hasil(), foto: foto);
    final tunggal = tester.getSize(find.byType(FaceMap));

    await _pump(
      tester,
      _hasil(),
      foto: foto,
      samping: [await _fotoPersegi(), await _fotoPersegi()],
    );
    final carousel = tester.getSize(find.byType(FaceMap));

    expect(carousel, tunggal,
        reason: 'carousel tidak boleh mengubah ukuran peta');
    // Peta harus PERSEGI. Versi yang memaksa tinggi = lebar membuat peta
    // menyusut 300x400 -> 225x300; versi 4/3 membuatnya persegi panjang.
    expect(carousel.width / carousel.height, closeTo(1.0, 0.01));
  });

  testWidgets('label view menyebut depan', (tester) async {
    await _pump(
      tester,
      _hasil(),
      samping: [
        Uint8List.fromList([4, 5, 6]),
        Uint8List.fromList([7, 8, 9]),
      ],
    );
    expect(find.text('Depan'), findsOneWidget);
  });
}
