import 'dart:io';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'capture_services.g.dart';

enum CameraPermissionState { granted, denied, permanentlyDenied }

/// Result of asking for the storage permission the gallery needs.
enum GalleryAccessState { granted, denied }

/// Thin wrapper over permission_handler so the UI can be tested.
abstract interface class CameraPermissionService {
  Future<CameraPermissionState> status();
  Future<CameraPermissionState> request();
  Future<void> openSettings();
}

class PluginCameraPermissionService implements CameraPermissionService {
  const PluginCameraPermissionService();

  static CameraPermissionState _map(PermissionStatus s) {
    if (s.isGranted || s.isLimited) return CameraPermissionState.granted;
    // "restricted" (parental controls) cannot be fixed by asking again.
    if (s.isPermanentlyDenied || s.isRestricted) {
      return CameraPermissionState.permanentlyDenied;
    }
    return CameraPermissionState.denied;
  }

  @override
  Future<CameraPermissionState> status() async =>
      _map(await Permission.camera.status);

  @override
  Future<CameraPermissionState> request() async =>
      _map(await Permission.camera.request());

  @override
  Future<void> openSettings() => openAppSettings();
}

/// Picks a photo from the gallery. Returns raw bytes, or null if cancelled.
abstract interface class GalleryPicker {
  Future<Uint8List?> pick();

  /// Asks for the permission the gallery needs on this Android version.
  ///
  /// Android 10-12 need READ_EXTERNAL_STORAGE to read the picked file. Without
  /// it image_picker still returns a path, but reading it throws
  /// `PlatformException(no_valid_image_uri)` — the user only sees the camera
  /// reopen with no message, which is indistinguishable from a broken button.
  Future<GalleryAccessState> ensureAccess();
}

class PluginGalleryPicker implements GalleryPicker {
  PluginGalleryPicker([ImagePicker? picker])
    : _picker = picker ?? ImagePicker();

  final ImagePicker _picker;

  @override
  Future<GalleryAccessState> ensureAccess() async {
    // JANGAN mencegah pengguna membuka galeri.
    //
    // Sejarahnya: fungsi ini dulu memblokir dengan pesan "butuh izin membaca
    // galeri" kalau `Permission.storage` ditolak. Di Android 13+ izin itu
    // memang tidak pernah diberikan, karena pemilih foto sistem memberi akses
    // per-berkas tanpa izin apa pun. Akibatnya tombol galeri mati total di
    // Android 13+ — terukur di emulator Pixel 8 (Android 15, API 35) dan
    // terbukti bukan soal pengguna menolak.
    //
    // Dua percobaan sebelumnya mencoba menebak versi Android (lewat
    // `PermissionStatus.isPermanentlyDenied`, lalu lewat
    // `Platform.operatingSystemVersion`) dan keduanya tetap memblokir. Jadi
    // pencegatan itu dibuang: izin tetap DIMINTA (supaya Android 10-12
    // memunculkan dialog seperti biasa), tetapi hasilnya tidak dipakai untuk
    // memblokir. Yang menentukan adalah hasil pemilihnya sendiri — kalau berkas
    // benar-benar tidak bisa dibuka, `pick()` melempar dan pesannya muncul dari
    // sana, bukan dari dugaan di sini.
    if (!Platform.isAndroid) return GalleryAccessState.granted;
    try {
      final status = await Permission.storage.status;
      if (!status.isGranted && !status.isLimited && !status.isPermanentlyDenied) {
        await Permission.storage.request();
      }
    } on Object {
      // permission_handler gagal (mis. izin tidak dideklarasikan). Bukan
      // alasan untuk memblokir; pemilih foto tetap dicoba.
    }
    return GalleryAccessState.granted;
  }

  @override
  Future<Uint8List?> pick() async {
    final file = await _picker.pickImage(source: ImageSource.gallery);
    if (file == null) return null;
    final bytes = await file.readAsBytes();
    // Foto dari galeri TIDAK PERNAH dihapus, termasuk salinan sementara yang
    // dibuat image_picker di cache aplikasi.
    //
    // Alasannya pengalaman pengguna, bukan teknis. `deleteIfOwnedCopy` hanya
    // menghapus berkas di dalam cache, dan untuk banyak versi image_picker itu
    // memang salinan — tetapi pada sebagian perangkat/pemilih path yang
    // dikembalikan menunjuk berkas asli, dan satu bug lama menghapus foto
    // pengguna. Aturan yang diminta tegas: foto dari galeri dibiarkan, hanya
    // foto hasil kamera yang dihapus. Salinan sementara di cache tidak perlu
    // dibersihkan di sini — Android membersihkan direktori cache sendiri, dan
    // ukurannya hanya beberapa ratus kilobyte per analisis.
    return bytes;
  }
}

/// Deletes a file only if it really is a temporary copy owned by this app.
///
/// HANYA untuk foto hasil kamera (`takePicture`). Foto dari galeri tidak boleh
/// melewati fungsi ini sama sekali: yang diminta adalah "foto dari galeri
/// dibiarkan, foto dari kamera dihapus".
///
/// The previous version deleted whatever path the picker returned. image_picker
/// usually copies the selection into the app's cache directory, but that is an
/// implementation detail — on some platforms and versions the path points at the
/// user's original gallery file, so deleting it blindly erased the user's photo.
/// Here the path is only removed when it lives inside our own cache directory.
Future<void> deleteIfOwnedCopy(String path) async {
  try {
    final cache = await getTemporaryDirectory();
    // Normalise BOTH sides: a plain string prefix check lets `cache/../lain/x`
    // through, and File.delete would then happily remove a file outside the
    // cache. `p.normalize` resolves "." and ".." so the comparison is real.
    final cachePath = p.normalize(p.absolute(cache.path));
    final target = p.normalize(p.absolute(path));
    if (target == cachePath) return;
    if (!p.isWithin(cachePath, target)) return;
    await File(target).delete();
  } on FileSystemException {
    // Already gone, or not ours to delete. Nothing to do.
  }
}

@Riverpod(keepAlive: true)
CameraPermissionService cameraPermission(Ref ref) =>
    const PluginCameraPermissionService();

@Riverpod(keepAlive: true)
GalleryPicker galleryPicker(Ref ref) => PluginGalleryPicker();
