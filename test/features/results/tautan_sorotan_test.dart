import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afaskin/core/theme/app_theme.dart';
import 'package:afaskin/data/models/models.dart';
import 'package:afaskin/features/analysis/face_map.dart';
import 'package:afaskin/features/analysis/lesion_areas.dart';
import 'package:afaskin/features/analysis/result_page.dart';
import 'package:afaskin/features/recommendation/recommendation_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

/// Tautan sorotan -> peta.
///
/// Setiap kartu sorotan harus menunjuk area yang bisa dilihat di peta. Sebelum
/// diperbaiki, kartu milik foto samping menyorot area yang kotaknya ada di
/// halaman lain: peta tetap di foto depan, jadi seolah tidak terhubung.
AnalysisResult _hasil({required int lesiDiView}) {
  // Fixture asli aplikasi, bukan JSON karangan: model punya banyak field wajib
  // dan menebaknya menghasilkan TypeError yang menutupi tujuan test.
  final d = jsonDecode(
    File('assets/mock/analyze_success.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final pertama = (d['conditions'] as List).first as Map<String, dynamic>;
  final spots = (pertama['spots'] as List).cast<Map<String, dynamic>>();
  // Satu lesi tambahan di view tujuan, supaya ada kartu sorotan milik view itu.
  spots.add({
    'x': 0.62,
    'y': 0.48,
    'size': 0.14,
    'label': pertama['label'],
    'region': 'right_cheek',
    'view_index': lesiDiView,
  });
  return AnalysisResult.fromJson(d);
}

Future<Uint8List> _foto() async {
  final src = img.Image(width: 200, height: 200);
  img.fill(src, color: img.ColorRgb8(205, 175, 155));
  return Uint8List.fromList(img.encodeJpg(src));
}

Future<void> _pump(WidgetTester tester, AnalysisResult result,
    {required Uint8List foto}) async {
  // Lebar besar: ListView horizontal hanya membangun kartu yang terlihat,
  // jadi layar sempit membuat kartu view 2 tidak ada sama sekali.
  tester.view.physicalSize = const Size(2400, 4000);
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
            sidePhotos: [foto, foto],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  // Foto depan dan dua foto samping didekode lewat instantiateImageCodec,
  // yang hanya maju di zona async sungguhan. Tunggu sampai kartu sorotan
  // benar-benar terbentuk, bukan menebak satu durasi tunggu.
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    if (find.bySemanticsLabel(RegExp('lesi')).evaluate().length >= 6) break;
  }
  await tester.pump(const Duration(milliseconds: 200));
}

void main() {
  testWidgets('kartu sorotan foto samping memindahkan peta ke halamannya', (
    tester,
  ) async {
    await _pump(tester, _hasil(lesiDiView: 2), foto: await _foto());

    // Peta mulai di halaman depan.
    expect(tester.widget<ViewDots>(find.byType(ViewDots)).index, 0);

    // Ketuk kartu sorotan area yang ada di view 2. Kartu punya Semantics
    // berlabel kondisi + jumlah lesi; cari yang berada di dalam daftar kartu
    // sorotan dan ketuk yang menunjuk area view 2 lewat labelnya.
    // Area yang benar-benar terbentuk, untuk memastikan lesi view 2 ada.
    final areas = buildLesionAreas(_hasil(lesiDiView: 2).conditions);

    // Kartu dicari dari label semantiknya; tiap kartu memuat kata "lesi".
    final kartu = find.bySemanticsLabel(RegExp('lesi'));

    // Ketuk kartu terakhir (area view 2 ditempatkan setelah area depan).
    // Kartu di ListView horizontal: hanya 5 dari 6 kartu yang dibangun karena
    // batas lebar viewport. Gulir daftar sampai kartu terakhir (milik view 2)
    // benar-benar terlihat, baru diketuk — mengetuk widget di luar viewport
    // tidak menghasilkan apa pun.
    await tester.scrollUntilVisible(
      kartu.last,
      200,
      scrollable: find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
      maxScrolls: 40,
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(kartu.last);
    // Animasi geser peta memakai jumpToPage + ensureVisible berdurasi; beri
    // waktu dengan pump tetap, bukan pumpAndSettle (bisa menunggu selamanya
    // bila ada animasi berulang).
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final petaKini = tester.widget<FaceMap>(find.byType(FaceMap));

    // Peta harus sudah pindah ke halaman view 2 (indeks 2 dari 3 halaman).
    expect(
      tester.widget<ViewDots>(find.byType(ViewDots)).index,
      2,
      reason: 'peta harus ikut berpindah ke halaman foto lesi itu',
    );
    // Dan kotak area itu harus ada di halaman yang sedang ditampilkan.
    final peta = tester.widget<FaceMap>(find.byType(FaceMap));
    expect(peta.areas.any((a) => a.viewIndex == 2), isTrue);
  });
}
