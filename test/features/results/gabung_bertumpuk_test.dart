import 'package:afaskin/data/repositories/analysis_repository_local.dart';
import 'package:flutter_test/flutter_test.dart';

/// `gabungBertumpuk` dulu membaca kunci `view`, padahal spot ditulis dengan
/// kunci `view_index`. Akibatnya setiap analisis yang menemukan dua lesi atau
/// lebih melempar "Null check operator used on a null value" dan seluruh
/// analisis gagal dengan pesan "kesalahan saat menjalankan model". Wajah tanpa
/// lesi tetap "berhasil", jadi bug ini sulit terlihat.
///
/// Tes ini mengunci bentuk masukan yang sebenarnya dipakai aplikasi.
Map<String, Object> _spot({
  required double x,
  required double y,
  // 0,074 = sisi petak nyata (tile_rel 0,15 x lebar wajah relatif), dan di
  // bawah batas luas gabung 0,10 supaya satu petak bisa bergabung.
  double size = 0.074,
  String label = 'acne',
  String region = 'forehead',
  int viewIndex = 0,
}) => {
  'x': x,
  'y': y,
  'size': size,
  'label': label,
  'region': region,
  'view_index': viewIndex,
};

void main() {
  group('gabungBertumpuk', () {
    test('dua lesi berdekatan tidak melempar dan tetap membawa view_index', () {
      final hasil = gabungBertumpuk([
        _spot(x: 0.30, y: 0.30),
        _spot(x: 0.33, y: 0.32),
      ]);
      expect(hasil, hasLength(1));
      expect(hasil.first['view_index'], 0);
      expect(hasil.first['label'], 'acne');
      expect(hasil.first['region'], 'forehead');
    });

    test('beberapa petak yang menutupi satu lesi menyatu', () {
      // Sebaran pusat 0,024 + sisi petak 0,074 = 0,098, masih di bawah batas
      // 0,10, jadi ini satu lesi dan harus satu kotak.
      final hasil = gabungBertumpuk([
        for (var i = 0; i < 4; i++) _spot(x: 0.30 + i * 0.008, y: 0.30),
      ]);
      expect(hasil, hasLength(1));
      expect(hasil.first['support'], 4);
    });

    test('lesi jauh tetap terpisah', () {
      final hasil = gabungBertumpuk([
        _spot(x: 0.20, y: 0.20),
        _spot(x: 0.80, y: 0.80),
      ]);
      expect(hasil, hasLength(2));
    });

    test('foto samping tidak bercampur dengan foto depan', () {
      final hasil = gabungBertumpuk([
        _spot(x: 0.30, y: 0.30, viewIndex: 0),
        _spot(x: 0.31, y: 0.31, viewIndex: 1),
      ]);
      final views = hasil.map((h) => h['view_index']).toSet();
      expect(views, containsAll(<int>[0, 1]),
          reason: 'penanda view tidak boleh hilang atau tertukar');
    });

    test('kunci yang hilang tidak menggagalkan penggabungan', () {
      // Masukan cacat: tanpa region dan view_index. Dulu ini melempar.
      final cacat = <Map<String, Object>>[
        {'x': 0.4, 'y': 0.4, 'size': 0.1, 'label': 'acne'},
        {'x': 0.42, 'y': 0.41, 'size': 0.1, 'label': 'acne'},
      ];
      late List<Map<String, Object>> hasil;
      expect(() => hasil = gabungBertumpuk(cacat), returnsNormally);
      expect(hasil, hasLength(1));
      expect(hasil.first['view_index'], 0);
    });

    test('satu lesi dikembalikan apa adanya', () {
      final satu = [_spot(x: 0.5, y: 0.5)];
      expect(gabungBertumpuk(satu), same(satu));
    });

    test('kotak gabungan tidak melebar melebihi batas 0,45', () {
      final hasil = gabungBertumpuk([
        _spot(x: 0.10, y: 0.50, size: 0.30),
        _spot(x: 0.90, y: 0.50, size: 0.30),
      ]);
      for (final h in hasil) {
        expect(h['size']! as double, lessThanOrEqualTo(0.45));
      }
    });
  });


  group('aturan peta: berdekatan jadi satu', () {
    // Keluhan pengguna: "hasil petak masih belum mencakup semua, tapi malah
    // beberapa petak menumpuk". Aturan yang dipilih adalah versi lama —
    // petak yang berdekatan disatukan menjadi satu area.
    //
    // Pendekatan lain sudah diukur dan ditolak pada geometri petak aplikasi
    // (scripts/eksperimen/banding_gabung.py, 24 wajah sintetis):
    //
    //   buang tumpukan (aturan sekarang) : cakupan 95,0%, tumpuk 6,0
    //   gabung semua tanpa batas         : cakupan 92,2%, tumpuk 0,0, tetapi
    //                                      satu kotak 5,5x sisi petak (raksasa)
    //   gabung semua batas 2,4x          : cakupan 95,7%, tumpuk 22,7
    //   NMS radius 1,0x                  : cakupan 48,1% (ikut membuang lesi)
    //
    // NMS membuang lesi sungguhan, dan "gabung semua" menukar tumpukan dengan
    // kotak raksasa. Jadi aturan lama dipertahankan; yang diperbaiki adalah
    // lesi yang TIDAK terpetakkan, lewat ambang kotak yang terpisah dari
    // ambang bukti visual (box_conf).

    test('tiga petak yang menutupi satu lesi menjadi satu area', () {
      // Jarak pusat WAJIB sesuai stride aplikasi: 0,55 x sisi petak. Dengan
      // size 0,074 jaraknya 0,0407, bukan 0,045. Memakai jarak yang lebih
      // lebar membuat penggabungan meleset dan tesnya mengukur kesalahan
      // fixture, bukan perilaku kode: 3 petak berjarak 0,045 menghasilkan
      // sebaran 0,164 yang memang di atas batas 2,2 x 0,074 = 0,163.
      const size = 0.074;
      const jarak = 0.55 * size;
      final hasil = gabungBertumpuk([
        _spot(x: 0.30, y: 0.30, size: size),
        _spot(x: 0.30 + jarak, y: 0.30, size: size),
        _spot(x: 0.30 + 2 * jarak, y: 0.30, size: size),
      ]);
      expect(hasil, hasLength(1),
          reason: 'petak berdekatan satu lesi = satu kotak');
    });

    test('empat petak berderet mulai terpecah (batas 2,2 sisi petak)', () {
      // Batas ini disengaja: kalau semua panjang ikut menyatu, satu baris pipi
      // menjadi satu kotak raksasa.
      const size = 0.074;
      const jarak = 0.55 * size;
      final hasil = gabungBertumpuk([
        for (var i = 0; i < 4; i++)
          _spot(x: 0.30 + i * jarak, y: 0.30, size: size),
      ]);
      expect(hasil.length, greaterThan(1));
      for (final h in hasil) {
        expect(h['size'] as double, lessThanOrEqualTo(2.2 * size + 1e-9),
            reason: 'tidak ada kotak yang melewati batas sebaran');
      }
    });

    test('bidang jerawat yang lebar tetap terpecah, bukan satu kotak', () {
      final spots = <Map<String, Object>>[
        for (var iy = 0; iy < 4; iy++)
          for (var ix = 0; ix < 4; ix++)
            _spot(x: 0.40 + ix * 0.06, y: 0.55 + iy * 0.06),
      ];
      expect(gabungBertumpuk(spots).length, greaterThan(1),
          reason: 'satu bidang tidak boleh menelan seluruh pipi');
    });

    test('kondisi berbeda tidak pernah disatukan', () {
      final hasil = gabungBertumpuk([
        _spot(x: 0.30, y: 0.30, label: 'acne'),
        _spot(x: 0.31, y: 0.31, label: 'scars'),
      ]);
      expect(hasil, hasLength(2));
    });
  });
}
