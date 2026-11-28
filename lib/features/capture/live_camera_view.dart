import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:afaskin/core/l10n/app_strings.dart';
import 'package:afaskin/core/theme/app_colors.dart';
import 'package:afaskin/core/theme/app_spacing.dart';
import 'package:afaskin/features/capture/capture_hold.dart';
import 'package:afaskin/features/capture/capture_services.dart';
import 'package:afaskin/features/capture/face_guidance.dart';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:material_ui/material_ui.dart';

/// Front camera preview with an oval guide and live ML Kit framing checks.
/// ML Kit is only used for guidance here; the analysis runs on the server.
class LiveCameraView extends StatefulWidget {
  const LiveCameraView({
    required this.onCaptured,
    required this.onUnavailable,
    super.key,
    this.active = true,
    this.config = const GuidanceConfig(),
    this.pose = CapturePose.front,
    this.avoidYawSign,
    this.onYawCaptured,
  });

  /// Raw JPEG bytes from the camera (temp file already deleted).
  final ValueChanged<Uint8List> onCaptured;

  /// Front or side photo; changes the guidance rule.
  final CapturePose pose;

  /// Side photo: sign of the yaw of the side photo already taken.
  final double? avoidYawSign;

  /// Called with the head yaw (degrees) at the moment of capture.
  final ValueChanged<double?>? onYawCaptured;

  /// No camera, or it failed to start.
  final VoidCallback onUnavailable;

  /// False while another route covers this one: stops the frame stream.
  final bool active;
  final GuidanceConfig config;

  @override
  State<LiveCameraView> createState() => _LiveCameraViewState();
}

class _LiveCameraViewState extends State<LiveCameraView>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  /// Ticker khusus cincin hitung mundur.
  ///
  /// Sebelumnya cincin digambar dari nilai yang hanya dihitung ulang saat build,
  /// dan build hanya dipicu oleh hasil deteksi wajah (satu tiap 300 ms). Akibatnya
  /// cincin maju dalam lompatan 300 ms — terlihat tersendat, bukan berputar.
  /// Ticker ini memaksa satu frame per layar sehingga geraknya mulus, dan hanya
  /// menyala selama hitungan berjalan supaya tidak ada frame terbuang saat
  /// pengguna sedang mengatur posisi.
  late final Ticker _holdTicker = createTicker((_) {
    // Satu frame per layar. Nilai progres dibaca dari jam di build(); ticker
    // hanya memastikan build() benar-benar dipanggil sesering layar.
    if (mounted) setState(() {});
  });

  CameraController? _controller;
  late CameraDescription _camera;
  late final FaceDetector _detector = FaceDetector(
    options: FaceDetectorOptions(minFaceSize: 0.15),
  );

  /// Jeda minimum antar deteksi. Satu deteksi ML Kit pada frame 1080p menyalin
  /// ~3 MB ke platform dan butuh ~60-100 ms. Tanpa jeda, 30 fps berarti 15
  /// deteksi/detik = sekitar 1,5-2 detik kerja per detik: pratinjau pasti
  /// tersendat. 300 ms membatasi ke ~3 detik/detik dan cukup responsif untuk
  /// memandu posisi wajah.
  ///
  /// Catatan: jangan menyalakan/mematikan startImageStream berulang sebagai
  /// pengganti jeda ini — start/stop sendiri membuat pratinjau tersendat.
  static const Duration _minDetectGap = Duration(milliseconds: 300);
  DateTime? _lastDetect;
  bool _detecting = false;
  bool _capturing = false;
  bool _streaming = false;
  GuidanceStatus _status = GuidanceStatus.noFace;

  /// Yaw of the single face in the last evaluated frame.
  double? _lastYaw;

  /// Aturan tahan-sebelum-potret; satu detik kondisi siap.
  final CaptureHold _hold = CaptureHold();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_start());
  }

  @override
  void didUpdateWidget(LiveCameraView old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) {
      unawaited(widget.active ? _startStream() : _stopStream());
    } else if (old.pose != widget.pose ||
        old.avoidYawSign != widget.avoidYawSign) {
      // Next photo of the three-view capture: re-evaluate from scratch (the
      // stream was stopped to take the previous picture).
      _status = GuidanceStatus.noFace; // build() follows didUpdateWidget
      // Foto berikutnya butuh hitungan tahan sendiri; penanda lama akan
      // membuatnya terpicu seketika sebelum wajah sempat stabil.
      _hold.reset();
      if (widget.active) unawaited(_startStream());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = _controller;
    if (state == AppLifecycleState.inactive) {
      // Release the camera when backgrounded (other apps may need it).
      _controller = null;
      _streaming = false;
      unawaited(c?.dispose());
      if (mounted) setState(() {});
    } else if (state == AppLifecycleState.resumed && c == null) {
      unawaited(_start());
    }
  }

  /// Begitu izin kamera diberikan, Android kadang belum langsung bisa membuka
  /// kamera (daftar kamera masih kosong atau initialize() melempar
  /// CameraException). Mencoba ulang beberapa kali menahannya, karena
  /// sebelumnya kegagalan pertama langsung dianggap "kamera tidak tersedia"
  /// tanpa jalan pulih kecuali keluar-masuk layar.
  static const int _initAttempts = 4;
  static const Duration _initRetryDelay = Duration(milliseconds: 400);

  Future<void> _start() async {
    for (var attempt = 1; attempt <= _initAttempts; attempt++) {
      if (!mounted) return;
      CameraController? controller;
      try {
        final cameras = await availableCameras();
        if (cameras.isEmpty) {
          throw CameraException('no_camera', 'availableCameras() kosong');
        }
        _camera = cameras.firstWhere(
          (c) => c.lensDirection == CameraLensDirection.front,
          orElse: () => cameras.first,
        );
        controller = CameraController(
          _camera,
          // 1920x1080: skin patches are only ~15% of the face width, so 720p
          // left lesions blurry (on-device diagnosis, Nov 2026).
          ResolutionPreset.veryHigh,
          enableAudio: false,
          imageFormatGroup: Platform.isIOS
              ? ImageFormatGroup.bgra8888
              : ImageFormatGroup.nv21,
        );
        await controller.initialize();
        await controller.lockCaptureOrientation(DeviceOrientation.portraitUp);
        if (!mounted) {
          await controller.dispose();
          return;
        }
        setState(() => _controller = controller);
        if (widget.active) await _startStream();
        return;
      } on CameraException catch (e) {
        debugPrint('Camera gagal (percobaan $attempt/$_initAttempts): '
            '${e.code} ${e.description}');
        if (controller != null) {
          await controller.dispose().catchError((_) {});
        }
        if (!mounted) return;
        setState(() => _controller = null);
        if (attempt == _initAttempts) {
          widget.onUnavailable();
          return;
        }
        await Future<void>.delayed(_initRetryDelay);
      }
    }
  }

  Future<void> _startStream() async {
    final c = _controller;
    if (c == null || _streaming || !c.value.isInitialized) return;
    _streaming = true;
    await c.startImageStream(_onFrame);
  }

  Future<void> _stopStream() async {
    final c = _controller;
    if (c == null || !_streaming) return;
    _streaming = false;
    await c.stopImageStream();
  }

  Future<void> _onFrame(CameraImage image) async {
    if (_detecting || _capturing) return;
    final now = DateTime.now();
    final last = _lastDetect;
    if (last != null && now.difference(last) < _minDetectGap) return;
    _lastDetect = now;
    _detecting = true;
    try {
      final status = await _evaluate(image);
      if (status != null && mounted) {
        // Cincin hanya perlu frame rapat selama hitungan berjalan. Saat pengguna
        // masih mengatur posisi, satu build setiap hasil deteksi sudah cukup.
        if (status != _status) {
          setState(() => _status = status);
        }
        // Urutannya penting: _maybeAutoCapture yang memulai tahanan, jadi
        // ticker baru punya progres setelah itu. Dibalik, cincin mulai dari
        // 30% pada deteksi berikutnya — persis lompatan yang ingin dihilangkan.
        _maybeAutoCapture(status);
        _syncHoldTicker(status);
      }
    } on Object catch (e) {
      debugPrint('Face detection error: $e');
    } finally {
      _detecting = false;
    }
  }

  /// Menyalakan ticker selama hitung mundur berjalan, mematikannya saat batal.
  ///
  /// Hitungan dianggap berjalan hanya bila kondisi siap dan sudah ada progres.
  /// Wajah yang bergeser keluar dari bingkai mengosongkan progres, sehingga
  /// cincin kembali ke nol dan ticker berhenti — tidak ada frame terbuang.
  void _syncHoldTicker(GuidanceStatus status) {
    final jalan = status.isReady && _hold.progress(DateTime.now()) > 0;
    if (jalan && !_holdTicker.isActive) {
      _holdTicker.start();
    } else if (!jalan && _holdTicker.isActive) {
      _holdTicker.stop();
      // Cincin harus langsung hilang, bukan menunggu deteksi berikutnya.
      if (mounted) setState(() {});
    }
  }

  /// Ambil foto sendiri setelah kondisi "siap" bertahan [_holdNeeded].
  ///
  /// Dipanggil dari alur deteksi, jadi tidak menambah beban: keputusannya
  /// memakai hasil deteksi yang sudah ada. Kondisi yang tidak siap
  /// mengosongkan penanda tahan, sehingga wajah yang lewat sekilas atau
  /// goyang tidak memicu foto.
  void _maybeAutoCapture(GuidanceStatus status) {
    if (_capturing) {
      _hold.reset();
      return;
    }
    if (_hold.shouldCapture(status, DateTime.now())) {
      unawaited(_capture());
    }
  }

  Future<GuidanceStatus?> _evaluate(CameraImage image) async {
    final camera = _camera;
    final rotation = _rotation(camera);
    if (rotation == null || image.planes.isEmpty) return null;

    final plane = image.planes.first;
    final isIOS = Platform.isIOS;
    final luminance = isIOS
        ? meanLumaBgra(
            plane.bytes,
            width: image.width,
            height: image.height,
            bytesPerRow: plane.bytesPerRow,
          )
        : meanLuma(
            plane.bytes,
            width: image.width,
            height: image.height,
            bytesPerRow: plane.bytesPerRow,
          );

    // ML Kit accepts single-plane NV21 (Android) or BGRA8888 (iOS).
    final format = switch (image.format.group) {
      ImageFormatGroup.nv21 => InputImageFormat.nv21,
      ImageFormatGroup.bgra8888 => InputImageFormat.bgra8888,
      _ => null,
    };
    if (format == null || image.planes.length != 1) return null;

    final faces = await _detector.processImage(
      InputImage.fromBytes(
        bytes: plane.bytes,
        metadata: InputImageMetadata(
          size: Size(image.width.toDouble(), image.height.toDouble()),
          rotation: rotation,
          format: format,
          bytesPerRow: plane.bytesPerRow,
        ),
      ),
    );

    // ML Kit reports boxes in the upright image; for 90/270 the axes swap.
    final swapped =
        rotation == InputImageRotation.rotation90deg ||
        rotation == InputImageRotation.rotation270deg;
    final w = (swapped ? image.height : image.width).toDouble();
    final h = (swapped ? image.width : image.height).toDouble();
    final mirror = camera.lensDirection == CameraLensDirection.front;
    _lastYaw = faces.length == 1 ? faces.single.headEulerAngleY : null;

    return evaluateGuidance(
      luminance: luminance,
      config: widget.config,
      pose: widget.pose,
      avoidYawSign: widget.avoidYawSign,
      faces: [
        for (final f in faces)
          FaceObservation(
            box: normalizeFaceBox(
              f.boundingBox,
              uprightWidth: w,
              uprightHeight: h,
              mirror: mirror,
            ),
            yaw: f.headEulerAngleY,
            pitch: f.headEulerAngleX,
          ),
      ],
    );
  }

  /// Rotation ML Kit needs to read the frame upright (portrait-locked UI).
  InputImageRotation? _rotation(CameraDescription camera) {
    final sensor = camera.sensorOrientation;
    if (Platform.isIOS) return InputImageRotationValue.fromRawValue(sensor);
    // Device is locked to portraitUp, so device rotation compensation is 0.
    return InputImageRotationValue.fromRawValue(sensor % 360);
  }

  Future<void> _capture() async {
    final c = _controller;
    if (c == null || _capturing || !_status.isReady) return;
    // Aliran frame berhenti selama memotret, jadi tidak ada lagi yang memanggil
    // _syncHoldTicker; tanpa baris ini ticker terus berputar tanpa guna.
    _holdTicker.stop();
    setState(() => _capturing = true);
    try {
      // Some Android devices fail to take a picture while streaming.
      await _stopStream();
      final yaw = _lastYaw;
      final file = await c.takePicture();
      final bytes = await file.readAsBytes();
      await deleteIfOwnedCopy(file.path);
      widget.onYawCaptured?.call(yaw);
      widget.onCaptured(bytes);
    } on CameraException catch (e) {
      debugPrint('Capture failed: ${e.code}');
      if (widget.active) await _startStream();
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _holdTicker.dispose();
    unawaited(_controller?.dispose());
    unawaited(_detector.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    final ready = _status.isReady;
    return Column(
      children: [
        Expanded(
          child: Center(
            child: c == null || !c.value.isInitialized
                ? const CircularProgressIndicator()
                : ClipRRect(
                    borderRadius: AppRadius.cardAll,
                    child: AspectRatio(
                      // Controller aspect is landscape (w/h); UI is portrait.
                      aspectRatio: 1 / c.value.aspectRatio,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          CameraPreview(c),
                          CustomPaint(
                            painter: GuideOvalPainter(
                              oval: widget.config.oval,
                              ready: ready,
                              hold: _capturing
                                  ? 0
                                  : _hold.progress(DateTime.now()),
                            ),
                          ),
                          Positioned(
                            left: AppSpacing.md,
                            right: AppSpacing.md,
                            top: AppSpacing.md,
                            child: GuidanceBanner(
                              status: _status,
                              holding: !_capturing &&
                                  _hold.progress(DateTime.now()) > 0,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        // No shutter button: the photo is taken by itself once the face has
        // been centred and steady for the hold duration. The oval shows a ring
        // that closes during the countdown, so the shot is never a surprise,
        // and moving out of the guide cancels it.
      ],
    );
  }
}

/// Status pill on top of the preview. A live region, so screen readers
/// announce each new instruction.
class GuidanceBanner extends StatelessWidget {
  const GuidanceBanner({
    required this.status,
    super.key,
    this.holding = false,
  });

  final GuidanceStatus status;

  /// True while the auto-capture countdown is running: the face is already
  /// ready and the shot fires shortly, so the copy switches from an
  /// instruction to a warning not to move.
  final bool holding;

  @override
  Widget build(BuildContext context) {
    final ready = status.isReady;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: AppColors.white,
          borderRadius: AppRadius.pillAll,
          boxShadow: const [],
          border: Border.all(
            color: ready ? AppColors.positive : AppColors.outline,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              ready ? Icons.check_circle_rounded : Icons.info_outline_rounded,
              size: 20,
              color: ready ? AppColors.positive : AppColors.ink,
            ),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                holding ? AppStrings.holdCapturing : status.message,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: ready ? AppColors.positive : AppColors.ink,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Dims everything outside the oval and strokes the oval (sage while
/// adjusting, positive when ready).
class GuideOvalPainter extends CustomPainter {
  GuideOvalPainter({
    required this.oval,
    required this.ready,
    this.hold = 0,
  });

  final Rect oval;
  final bool ready;

  /// Auto-capture countdown, 0..1. Drawn as a ring that closes around the
  /// guide so the user can see the shutter is about to fire and can still move
  /// away to cancel it.
  final double hold;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTWH(
      oval.left * size.width,
      oval.top * size.height,
      oval.width * size.width,
      oval.height * size.height,
    );
    final scrim = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addOval(r);
    canvas
      ..drawPath(scrim, Paint()..color = AppColors.scrim)
      ..drawOval(
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4
          ..color = ready ? AppColors.positive : AppColors.sage,
      );
    if (hold > 0) {
      // Start at 12 o'clock and sweep clockwise, like a shutter countdown.
      canvas.drawArc(
        r.deflate(6),
        -math.pi / 2,
        2 * math.pi * hold.clamp(0.0, 1.0),
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 8
          ..strokeCap = StrokeCap.round
          ..color = AppColors.positive,
      );
    }
  }

  @override
  bool shouldRepaint(GuideOvalPainter old) =>
      old.ready != ready || old.oval != oval || old.hold != hold;
}

/// Round shutter: ink fill with a white ring; outline when disabled.
class ShutterButton extends StatelessWidget {
  const ShutterButton({
    required this.enabled,
    required this.onPressed,
    super.key,
    this.busy = false,
  });

  final bool enabled;
  final bool busy;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      enabled: enabled,
      label: AppStrings.shutter,
      hint: enabled ? null : AppStrings.shutterDisabledHint,
      child: ExcludeSemantics(
        child: Material(
          shape: const CircleBorder(),
          color: enabled ? AppColors.ink : AppColors.outline,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: enabled ? onPressed : null,
            child: Container(
              width: 76,
              height: 76,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.white, width: 4),
              ),
              child: busy
                  ? const SizedBox.square(
                      dimension: 28,
                      child: CircularProgressIndicator(
                        strokeWidth: 3,
                        color: AppColors.white,
                      ),
                    )
                  : Icon(
                      Icons.photo_camera_rounded,
                      size: 32,
                      color: enabled
                          ? AppColors.white
                          : AppColors.disabledForeground,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
