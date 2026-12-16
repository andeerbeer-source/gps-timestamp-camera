import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_compass/flutter_compass.dart';
import 'package:gal/gal.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';

List<CameraDescription> _cameras = [];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    _cameras = await availableCameras();
  } catch (_) {}
  runApp(const GpsCameraApp());
}

class GpsCameraApp extends StatelessWidget {
  const GpsCameraApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'GPS Timestamp Camera',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: const CameraStampScreen(),
    );
  }
}

class CameraStampScreen extends StatefulWidget {
  const CameraStampScreen({super.key});

  @override
  State<CameraStampScreen> createState() => _CameraStampScreenState();
}

class _CameraStampScreenState extends State<CameraStampScreen> {
  CameraController? _cameraController;
  int _selectedCameraIdx = 0;
  FlashMode _flashMode = FlashMode.off;

  // Key khusus untuk menangkap kartu watermark saja (bukan preview kamera)
  final GlobalKey _watermarkKey = GlobalKey();
  bool _isSaving = false;

  String _alamatUtama = 'Mendeteksi alamat lokasi...';
  String _alamatSub = 'Memuat wilayah & kode pos...';
  String _koordinatText = 'Mencari koordinat GPS...';
  String _waktuText = '';
  String _suhuText = '--°C';
  String _ketinggianText = '-- m';
  String _kompasText = '-';
  String? _mapTileUrl;

  Timer? _clockTimer;
  StreamSubscription<Position>? _posSub;
  StreamSubscription<CompassEvent>? _compassSub;

  @override
  void initState() {
    super.initState();
    _initCamera(_selectedCameraIdx);
    _startClock();
    _initLocationAndSensors();
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    _clockTimer?.cancel();
    _posSub?.cancel();
    _compassSub?.cancel();
    super.dispose();
  }

  Future<void> _initCamera(int index) async {
    if (_cameras.isEmpty) return;
    final prev = _cameraController;
    if (mounted) {
      setState(() => _cameraController = null);
    }
    await prev?.dispose();

    final ctrl = CameraController(
      _cameras[index],
      ResolutionPreset.high,
      enableAudio: false,
    );
    try {
      await ctrl.initialize();
      try {
        await ctrl.setFlashMode(_flashMode);
      } catch (_) {
        _flashMode = FlashMode.off;
      }
      if (mounted) {
        setState(() => _cameraController = ctrl);
      } else {
        await ctrl.dispose();
      }
    } catch (_) {
      await ctrl.dispose();
    }
  }

  void _startClock() {
    _updateClock();
    _clockTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _updateClock(),
    );
  }

  void _updateClock() {
    final now = DateTime.now();
    final formatted = DateFormat('EEE d MMM • h:mm a').format(now);
    if (mounted) {
      setState(() => _waktuText = '$formatted WIB');
    }
  }

  Future<void> _initLocationAndSensors() async {
    await _compassSub?.cancel();
    _compassSub = FlutterCompass.events?.listen((event) {
      final heading = event.heading;
      if (heading != null && mounted) {
        final arah = _headingToDirection(heading);
        setState(() {
          _kompasText = '${heading.toStringAsFixed(0)}° $arah';
        });
      }
    });

    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (mounted) {
        setState(() => _alamatUtama = 'GPS HP nonaktif. Aktifkan Lokasi.');
      }
      return;
    }

    LocationPermission perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      if (mounted) {
        setState(() => _alamatUtama = 'Izin lokasi tidak diberikan.');
      }
      return;
    }

    try {
      final initialPos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      await _onPositionUpdated(initialPos, fetchWeather: true);

      await _posSub?.cancel();
      _posSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 10,
        ),
      ).listen(
        (pos) => _onPositionUpdated(pos, fetchWeather: false),
        onError: (_) {
          if (mounted) {
            setState(() => _alamatUtama = 'Gagal menerima pembaruan GPS.');
          }
        },
      );
    } catch (_) {
      if (mounted) {
        setState(() => _alamatUtama = 'Lokasi GPS belum tersedia.');
      }
    }
  }

  Future<void> _onPositionUpdated(
    Position pos, {
    required bool fetchWeather,
  }) async {
    final latDir = pos.latitude >= 0 ? 'N' : 'S';
    final lngDir = pos.longitude >= 0 ? 'E' : 'W';
    final latStr = '${pos.latitude.abs().toStringAsFixed(6)}°$latDir';
    final lngStr = '${pos.longitude.abs().toStringAsFixed(6)}°$lngDir';
    final tileUrl = _latLngToOsmTileUrl(pos.latitude, pos.longitude, 16);

    if (mounted) {
      setState(() {
        _koordinatText = '$latStr, $lngStr';
        _ketinggianText = '${pos.altitude.toStringAsFixed(0)} m';
        _mapTileUrl = tileUrl;
      });
    }

    try {
      final placemarks = await placemarkFromCoordinates(
        pos.latitude,
        pos.longitude,
      );
      if (placemarks.isNotEmpty && mounted) {
        final p = placemarks.first;
        final jalan = [p.street, p.subLocality, p.locality]
            .where((e) => e != null && e.trim().isNotEmpty)
            .toSet()
            .join(', ');
        final wilayah = [p.administrativeArea, p.postalCode]
            .where((e) => e != null && e.trim().isNotEmpty)
            .join(' • ');

        setState(() {
          _alamatUtama = jalan.isNotEmpty ? jalan : 'Lokasi Terdeteksi';
          _alamatSub = wilayah.isNotEmpty ? wilayah : 'Indonesia';
        });
      }
    } catch (_) {}

    if (fetchWeather) {
      try {
        final url = Uri.parse(
          'https://api.open-meteo.com/v1/forecast?latitude=${pos.latitude}&longitude=${pos.longitude}&current_weather=true',
        );
        final res = await http.get(url).timeout(const Duration(seconds: 8));
        if (res.statusCode == 200 && mounted) {
          final data = jsonDecode(res.body);
          final temp = data['current_weather']?['temperature'];
          if (temp != null) {
            setState(() => _suhuText = '${(temp as num).round()}°C');
          }
        }
      } catch (_) {}
    }
  }

  String _latLngToOsmTileUrl(double lat, double lon, int zoom) {
    final n = math.pow(2.0, zoom);
    final x = ((lon + 180.0) / 360.0 * n).floor();
    final safeLat = lat.clamp(-85.05112878, 85.05112878);
    final latRad = safeLat * math.pi / 180.0;
    final y = ((1.0 -
                math.log(math.tan(latRad) + 1.0 / math.cos(latRad)) /
                    math.pi) /
            2.0 *
            n)
        .floor();
    return 'https://tile.openstreetmap.org/$zoom/$x/$y.png';
  }

  String _headingToDirection(double heading) {
    const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    final normalized = (heading % 360 + 360) % 360;
    final idx = (((normalized + 22.5) % 360) / 45).floor();
    return dirs[idx];
  }

  Future<ui.Image> _decodeImage(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    codec.dispose();
    return frame.image;
  }

  Future<void> _ambilDanSimpanFoto() async {
    final controller = _cameraController;
    if (controller == null ||
        !controller.value.isInitialized ||
        controller.value.isTakingPicture ||
        _isSaving) {
      return;
    }

    setState(() => _isSaving = true);
    File? rawTempFile;
    File? stampedTempFile;
    ui.Image? photoImage;
    ui.Image? watermarkImage;
    ui.Image? composedImage;

    try {
      final hasAccess = await Gal.hasAccess(toAlbum: true);
      if (!hasAccess) {
        final granted = await Gal.requestAccess(toAlbum: true);
        if (!granted) {
          throw StateError('Izin penyimpanan galeri ditolak.');
        }
      }

      // 1. Ambil foto asli langsung dari sensor kamera
      final rawFile = await controller.takePicture();
      rawTempFile = File(rawFile.path);
      final rawBytes = await rawTempFile.readAsBytes();
      photoImage = await _decodeImage(rawBytes);

      // 2. Render kartu watermark GPS menjadi ui.Image
      final wmContext = _watermarkKey.currentContext;
      if (wmContext == null) {
        throw StateError('Kartu watermark belum siap.');
      }
      final renderObject = wmContext.findRenderObject();
      if (renderObject is! RenderRepaintBoundary) {
        throw StateError('Tidak dapat membaca kartu watermark.');
      }
      watermarkImage = await renderObject.toImage(pixelRatio: 3.0);

      // 3. Gabungkan foto asli + kartu watermark di atas Canvas
      final double outWidth = photoImage.width.toDouble();
      final double outHeight = photoImage.height.toDouble();

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);

      // Gambar foto penuh dari kamera
      canvas.drawImage(photoImage, Offset.zero, Paint());

      // Hitung ukuran & posisi watermark di bagian bawah foto
      final double margin = outWidth * 0.035;
      final double targetWmWidth = outWidth - (margin * 2);
      final double scale = targetWmWidth / watermarkImage.width.toDouble();
      final double targetWmHeight = watermarkImage.height.toDouble() * scale;

      final dstRect = Rect.fromLTWH(
        margin,
        outHeight - targetWmHeight - margin,
        targetWmWidth,
        targetWmHeight,
      );
      final srcRect = Rect.fromLTWH(
        0,
        0,
        watermarkImage.width.toDouble(),
        watermarkImage.height.toDouble(),
      );

      canvas.drawImageRect(
        watermarkImage,
        srcRect,
        dstRect,
        Paint()..filterQuality = FilterQuality.high,
      );

      final picture = recorder.endRecording();
      composedImage = await picture.toImage(
        photoImage.width,
        photoImage.height,
      );
      picture.dispose();

      final byteData = await composedImage.toByteData(
        format: ui.ImageByteFormat.png,
      );
      if (byteData == null) {
        throw StateError('Gagal mengolah gambar akhir.');
      }

      final pngBytes = byteData.buffer.asUint8List();
      final tempDir = await getTemporaryDirectory();
      final fileName =
          'GPS_CAM_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.png';
      stampedTempFile = File('${tempDir.path}/$fileName');
      await stampedTempFile.writeAsBytes(pngBytes, flush: true);

      await Gal.putImage(stampedTempFile.path, album: 'GPS Camera');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Foto GPS tersimpan ke Galeri ($fileName)'),
            backgroundColor: Colors.green.shade700,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Gagal menyimpan foto: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      photoImage?.dispose();
      watermarkImage?.dispose();
      composedImage?.dispose();

      if (mounted) {
        setState(() => _isSaving = false);
      }
      try {
        if (rawTempFile != null && await rawTempFile.exists()) {
          await rawTempFile.delete();
        }
        if (stampedTempFile != null && await stampedTempFile.exists()) {
          await stampedTempFile.delete();
        }
      } catch (_) {}
    }
  }

  Future<void> _gantiKamera() async {
    if (_cameras.length < 2 || _isSaving) return;
    _selectedCameraIdx = (_selectedCameraIdx + 1) % _cameras.length;
    await _initCamera(_selectedCameraIdx);
  }

  Future<void> _toggleFlash() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    final nextMode =
        _flashMode == FlashMode.off ? FlashMode.torch : FlashMode.off;
    try {
      await controller.setFlashMode(nextMode);
      if (mounted) setState(() => _flashMode = nextMode);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Flash tidak tersedia pada kamera ini.'),
          ),
        );
      }
    }
  }

  Widget _buildCameraPreview() {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }

    final previewSize = controller.value.previewSize;
    if (previewSize == null) {
      return CameraPreview(controller);
    }

    final isPortrait =
        MediaQuery.orientationOf(context) == Orientation.portrait;

    return ClipRect(
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: isPortrait ? previewSize.height : previewSize.width,
          height: isPortrait ? previewSize.width : previewSize.height,
          child: CameraPreview(controller),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: Icon(
                      _flashMode == FlashMode.torch
                          ? Icons.flash_on
                          : Icons.flash_off,
                      color: Colors.white,
                    ),
                    onPressed: _toggleFlash,
                  ),
                  const Text(
                    'GPS TIMESTAMP CAMERA',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      letterSpacing: 1.1,
                      fontSize: 14,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.my_location, color: Colors.amber),
                    tooltip: 'Perbarui GPS',
                    onPressed: _initLocationAndSensors,
                  ),
                ],
              ),
            ),
            Expanded(
              child: Center(
                child: AspectRatio(
                  aspectRatio: 3 / 4,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _buildCameraPreview(),
                      Positioned(
                        left: 12,
                        right: 12,
                        bottom: 12,
                        child: RepaintBoundary(
                          key: _watermarkKey,
                          child: Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.62),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.15),
                                width: 0.8,
                              ),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: SizedBox(
                                    width: 82,
                                    height: 82,
                                    child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        if (_mapTileUrl != null)
                                          Image.network(
                                            _mapTileUrl!,
                                            fit: BoxFit.cover,
                                            headers: const {
                                              'User-Agent':
                                                  'id.go.beltim.gpscamera/1.0',
                                            },
                                            errorBuilder: (_, __, ___) =>
                                                Container(
                                              color: Colors.teal.shade900,
                                              child: const Icon(
                                                Icons.map,
                                                color: Colors.white54,
                                              ),
                                            ),
                                          )
                                        else
                                          Container(
                                            color: Colors.grey.shade800,
                                            child: const Icon(
                                              Icons.location_searching,
                                              size: 22,
                                            ),
                                          ),
                                        const Center(
                                          child: Icon(
                                            Icons.location_pin,
                                            color: Colors.redAccent,
                                            size: 30,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Expanded(
                                            child: Text(
                                              _alamatUtama,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontWeight: FontWeight.bold,
                                                fontSize: 12.5,
                                                height: 1.25,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 4),
                                          Container(
                                            padding: const EdgeInsets.all(2),
                                            decoration: const BoxDecoration(
                                              color: Color(0xFFFFC107),
                                              shape: BoxShape.circle,
                                            ),
                                            child: const Icon(
                                              Icons.check,
                                              size: 11,
                                              color: Colors.black,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        _alamatSub,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 11,
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        _koordinatText,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      Row(
                                        children: [
                                          const Icon(
                                            Icons.calendar_today,
                                            size: 11,
                                            color: Colors.tealAccent,
                                          ),
                                          const SizedBox(width: 4),
                                          Flexible(
                                            child: Text(
                                              _waktuText,
                                              style: const TextStyle(
                                                color: Colors.white70,
                                                fontSize: 10.5,
                                              ),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          const Icon(
                                            Icons.wb_sunny_outlined,
                                            size: 12,
                                            color: Colors.amber,
                                          ),
                                          const SizedBox(width: 3),
                                          Text(
                                            _suhuText,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 10.5,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 2),
                                      Row(
                                        children: [
                                          const Icon(
                                            Icons.explore_outlined,
                                            size: 11,
                                            color: Colors.tealAccent,
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            _kompasText,
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 10.5,
                                            ),
                                          ),
                                          const SizedBox(width: 10),
                                          const Icon(
                                            Icons.terrain,
                                            size: 12,
                                            color: Colors.tealAccent,
                                          ),
                                          const SizedBox(width: 3),
                                          Text(
                                            _ketinggianText,
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 10.5,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 30),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  const SizedBox(width: 48),
                  GestureDetector(
                    onTap: _isSaving ? null : _ambilDanSimpanFoto,
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 4),
                      ),
                      child: Center(
                        child: _isSaving
                            ? const CircularProgressIndicator(
                                color: Colors.amber,
                              )
                            : Container(
                                width: 58,
                                height: 58,
                                decoration: const BoxDecoration(
                                  color: Colors.white,
                                  shape: BoxShape.circle,
                                ),
                              ),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.flip_camera_ios,
                      color: Colors.white,
                      size: 30,
                    ),
                    onPressed: _gantiKamera,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
