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

Future<void> _pump(
  WidgetTester tester,
  AnalysisResult result, {
  List<Uint8List> samping = const [],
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
            photo: Uint8List.fromList([1, 2, 3]),
            sidePhotos: samping,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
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
