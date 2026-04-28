import 'dart:io';
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

void main() {
  runApp(const PhotoEditorApp());
}

/// App-wide accent colors (warm studio palette: charcoal + amber + cool accents).
class _AppColors {
  static const Color amber = Color(0xFFE8B86A);
  static const Color slateDeep = Color(0xFF0C0F14);
  static const Color slateCard = Color(0xFF161B24);
  static const Color slateElevated = Color(0xFF1E2530);
  static const Color mist = Color(0xFF8B95A8);
}

/// Photo Editor App (single-screen, Lightroom-style editor)
/// - Pick from gallery or capture from camera
/// - Real-time adjustable edits (brightness, contrast, saturation, exposure)
/// - Local processing only (no internet required for editing)
/// - Azure upload stub included (disabled until you add a SAS URL)
class PhotoEditorApp extends StatelessWidget {
  const PhotoEditorApp({super.key});

  static ThemeData _buildTheme() {
    final base = ColorScheme.dark(
      primary: _AppColors.amber,
      onPrimary: const Color(0xFF1A1209),
      secondary: const Color(0xFF7AB8D4),
      onSecondary: const Color(0xFF061015),
      tertiary: const Color(0xFFC48B9E),
      surface: _AppColors.slateCard,
      onSurface: const Color(0xFFF0F2F6),
      surfaceContainerHighest: _AppColors.slateElevated,
      outline: const Color(0xFF2E3643),
      outlineVariant: const Color(0xFF3D4758),
      error: const Color(0xFFFFB4AB),
      onError: const Color(0xFF690005),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: base,
      scaffoldBackgroundColor: _AppColors.slateDeep,
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: Colors.transparent,
        foregroundColor: base.onSurface,
        titleTextStyle: const TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.5,
          color: Color(0xFFF0F2F6),
        ),
      ),
      cardTheme: CardThemeData(
        color: _AppColors.slateElevated,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: base.outline.withValues(alpha: 0.45)),
        ),
        margin: EdgeInsets.zero,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
      ),
      sliderTheme: SliderThemeData(
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
        trackHeight: 4,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 9),
        valueIndicatorShape: const PaddleSliderValueIndicatorShape(),
        showValueIndicator: ShowValueIndicator.never,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Photo Editor App',
      theme: _buildTheme(),
      home: const PhotoEditorHomePage(),
    );
  }
}

class PhotoEditorHomePage extends StatefulWidget {
  const PhotoEditorHomePage({super.key});

  @override
  State<PhotoEditorHomePage> createState() => _PhotoEditorHomePageState();
}

class _PhotoEditorHomePageState extends State<PhotoEditorHomePage> {
  final ImagePicker _picker = ImagePicker();

  /// The currently displayed (and most recently saved) *edited* image file.
  File? imageFile;

  /// The original picked image file (never overwritten).
  File? _originalFile;

  /// Cached original bytes from the picked/captured file.
  /// Keeping this avoids re-reading from disk for every slider change.
  Uint8List? _originalBytes;

  /// UI helpers
  bool _isBusy = false;
  String? _statusMessage;

  /// Slider values (beginner-friendly ranges).
  /// These values are applied on top of the original image each time.
  //
  // IMPORTANT:
  // The `image` package's `adjustColor` expects brightness/contrast/saturation
  // with 1.0 meaning "no change", 0.0 meaning "black/gray/grayscale" and > 1.0
  // increasing the effect. Using negative values will clamp to 0 and can turn
  // the image gray/black — which is what you observed.
  double _brightness = 1.0; // [0..2] where 1 = original
  double _contrast = 1.0; // [0..2] where 1 = original
  double _saturation = 1.0; // [0..2] where 1 = original

  /// Exposure in "stops" (Lightroom-like). 0 = original; + brightens; - darkens.
  double _exposureStops = 0.0; // [-2..2]

  /// Debounce edits so we don't re-process on every tiny slider tick.
  Timer? _debounce;
  int _editGeneration = 0;

  /// Azure SAS upload endpoint (leave empty until you create your account).
  ///
  /// Expected format:
  /// https://YOUR_ACCOUNT.blob.core.windows.net/images/{filename}.jpg?YOUR_SAS_TOKEN
  ///
  /// - Container name here is `images`
  /// - You can paste your SAS token after creating the blob container in Azure
  static const String _azureSasBaseUrl =
      ''; // e.g. https://YOUR_ACCOUNT.blob.core.windows.net/images
  static const String _azureSasToken = ''; // e.g. sv=...&sig=...

  Future<void> _runBusy(Future<void> Function() action) async {
    if (_isBusy) return;
    setState(() {
      _isBusy = true;
      _statusMessage = null;
    });
    try {
      await action();
    } catch (e) {
      setState(() => _statusMessage = 'Error: $e');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  /// Lets the user choose: camera or gallery.
  Future<void> pickImage() async {
    if (_isBusy) return;
    final ImageSource? source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (context) {
        final cs = Theme.of(context).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'New photo',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Capture or choose from your gallery',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: _AppColors.mist,
                      ),
                ),
                const SizedBox(height: 20),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  tileColor: cs.surface.withValues(alpha: 0.65),
                  leading: CircleAvatar(
                    backgroundColor: cs.primary.withValues(alpha: 0.2),
                    child: Icon(Icons.photo_camera_rounded, color: cs.primary),
                  ),
                  title: const Text('Camera'),
                  subtitle: const Text('Take a new shot'),
                  trailing: Icon(Icons.chevron_right_rounded, color: cs.outline),
                  onTap: () => Navigator.pop(context, ImageSource.camera),
                ),
                const SizedBox(height: 10),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  tileColor: cs.surface.withValues(alpha: 0.65),
                  leading: CircleAvatar(
                    backgroundColor: cs.secondary.withValues(alpha: 0.22),
                    child: Icon(Icons.photo_library_rounded, color: cs.secondary),
                  ),
                  title: const Text('Gallery'),
                  subtitle: const Text('Pick an existing photo'),
                  trailing: Icon(Icons.chevron_right_rounded, color: cs.outline),
                  onTap: () => Navigator.pop(context, ImageSource.gallery),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (source == null) return;

    await _runBusy(() async {
      final XFile? picked = await _picker.pickImage(
        source: source,
        imageQuality: 92, // keeps processing fast and upload size reasonable
      );
      if (picked == null) {
        setState(() => _statusMessage = 'Image selection cancelled.');
        return;
      }

      final File file = File(picked.path);
      final Uint8List bytes = await file.readAsBytes();
      final img.Image? decoded = img.decodeImage(bytes);
      if (decoded == null) {
        throw StateError('Unable to decode the selected image.');
      }

      // Reset sliders for a fresh edit session.
      _brightness = 1.0;
      _contrast = 1.0;
      _saturation = 1.0;
      _exposureStops = 0.0;

      _originalFile = file;
      _originalBytes = bytes;

      // Save a clean baseline copy for preview (and to satisfy the pipeline).
      final File baseline = await saveImage(decoded);
      setState(() {
        imageFile = baseline;
        _statusMessage = 'Image loaded. Adjust sliders to edit.';
      });
    });
  }

  /// Loads the original (unmodified) image from memory and decodes it.
  ///
  /// Pipeline still starts from File → bytes, but we cache bytes for performance.
  Future<Uint8List> _loadOriginalBytes() async {
    final Uint8List? cached = _originalBytes;
    final File? file = _originalFile;
    if (cached != null) return cached;
    if (file == null) {
      throw StateError('No image selected. Tap "Select Image" first.');
    }
    final Uint8List bytes = await file.readAsBytes();
    _originalBytes = bytes;
    return bytes;
  }

  /// Applies the current slider adjustments and updates the UI.
  ///
  /// This is intentionally debounced so the UI feels smooth.
  void applyAdjustments() {
    if (_originalFile == null) return;

    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 140), () async {
      final int generation = ++_editGeneration;
      setState(() {
        _isBusy = true;
        _statusMessage = 'Applying edits…';
      });

      try {
        final Uint8List bytes = await _loadOriginalBytes();

        // Run CPU-heavy work off the UI thread.
        final Uint8List editedJpeg = await compute<_EditRequest, Uint8List>(
          _editImageInIsolate,
          _EditRequest(
            originalBytes: bytes,
            brightness: _brightness,
            contrast: _contrast,
            saturation: _saturation,
            exposureStops: _exposureStops,
          ),
        );

        // If user changed sliders again while we were working, ignore this result.
        if (!mounted || generation != _editGeneration) return;

        final File saved = await saveImageBytes(editedJpeg);
        if (!mounted || generation != _editGeneration) return;

        setState(() {
          imageFile = saved;
          _statusMessage = 'Edits applied.';
        });
      } catch (e) {
        if (!mounted) return;
        setState(() => _statusMessage = 'Error: $e');
      } finally {
        if (mounted && generation == _editGeneration) {
          setState(() => _isBusy = false);
        }
      }
    });
  }

  /// Encodes [image] as JPEG bytes and writes to a temporary file.
  ///
  /// Pipeline: File → bytes → img.Image → apply filter → encode → File
  Future<File> saveImage(img.Image image) async {
    final Directory dir = await getTemporaryDirectory();
    final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
    final String outPath =
        '${dir.path}${Platform.pathSeparator}photo_edit_$timestamp.jpg';

    final List<int> jpegBytes = img.encodeJpg(
      image,
      quality: 90, // good quality while keeping upload size reasonable
    );

    final File outFile = File(outPath);
    await outFile.writeAsBytes(jpegBytes, flush: true);
    return outFile;
  }

  /// Writes JPEG bytes to a temp file.
  /// This is used for isolate-based processing where we already produced JPEG.
  Future<File> saveImageBytes(Uint8List jpegBytes) async {
    final Directory dir = await getTemporaryDirectory();
    final String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
    final String outPath =
        '${dir.path}${Platform.pathSeparator}photo_edit_$timestamp.jpg';
    final File outFile = File(outPath);
    await outFile.writeAsBytes(jpegBytes, flush: true);
    return outFile;
  }

  /// Uploads the currently processed [imageFile] to Azure Blob Storage via SAS URL.
  ///
  /// - Uses HTTP PUT (no backend, no Azure SDK)
  /// - Sends headers:
  ///   - x-ms-blob-type: BlockBlob
  ///   - Content-Type: image/jpeg
  Future<void> uploadToAzure() async {
    await _runBusy(() async {
      final File? file = imageFile;
      if (file == null) {
        throw StateError('No image to upload. Select an image and edit it first.');
      }

      if (_azureSasBaseUrl.trim().isEmpty || _azureSasToken.trim().isEmpty) {
        throw StateError(
          'Azure SAS is not configured yet.\n\n'
          'You said you are doing frontend-only for now.\n'
          'When you are ready, set _azureSasBaseUrl and _azureSasToken in main.dart.',
        );
      }

      final String filename =
          'photo_edit_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final Uri uri = Uri.parse('$_azureSasBaseUrl/$filename?$_azureSasToken');

      final Uint8List bytes = await file.readAsBytes();

      final http.Response response = await http.put(
        uri,
        headers: <String, String>{
          'x-ms-blob-type': 'BlockBlob',
          'Content-Type': 'image/jpeg',
        },
        body: bytes,
      );

      if (response.statusCode == 201) {
        setState(() => _statusMessage = 'Uploaded to Azure as $filename');
      } else {
        throw StateError(
          'Azure upload failed: ${response.statusCode}\n'
          'Response: ${response.body.isEmpty ? '(empty)' : response.body}',
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool hasImage = imageFile != null;
    final bool hasOriginal = _originalFile != null;
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
              ),
              child: Icon(Icons.auto_awesome_rounded, color: cs.primary, size: 22),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Photo Editor',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                    ),
                  ),
                  Text(
                    'Studio adjustments',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: _AppColors.mist,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF10141C),
              _AppColors.slateDeep,
              Color(0xFF0A0D12),
            ],
            stops: [0.0, 0.55, 1.0],
          ),
        ),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight - 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: min(constraints.maxHeight * 0.42, 360),
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(22),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.55),
                                blurRadius: 28,
                                offset: const Offset(0, 14),
                              ),
                              BoxShadow(
                                color: cs.primary.withValues(alpha: 0.08),
                                blurRadius: 40,
                                offset: const Offset(0, 20),
                              ),
                            ],
                          ),
                          child: Material(
                            color: cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(22),
                            clipBehavior: Clip.antiAlias,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    border: Border.all(
                                      color: cs.outline.withValues(alpha: 0.5),
                                      width: 1.2,
                                    ),
                                    borderRadius: BorderRadius.circular(22),
                                  ),
                                ),
                                if (hasImage)
                                  Image.file(
                                    imageFile!,
                                    fit: BoxFit.contain,
                                  )
                                else
                                  Padding(
                                    padding: const EdgeInsets.all(28),
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Icon(
                                          Icons.landscape_rounded,
                                          size: 56,
                                          color: _AppColors.mist.withValues(alpha: 0.45),
                                        ),
                                        const SizedBox(height: 16),
                                        Text(
                                          'Your canvas is empty',
                                          textAlign: TextAlign.center,
                                          style: theme.textTheme.titleMedium?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        const SizedBox(height: 8),
                                        Text(
                                          'Add a photo to brighten, deepen contrast,\nand tune color like in a darkroom.',
                                          textAlign: TextAlign.center,
                                          style: theme.textTheme.bodySmall?.copyWith(
                                            color: _AppColors.mist,
                                            height: 1.4,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                if (_isBusy)
                                  ColoredBox(
                                    color: Colors.black38,
                                    child: Center(
                                      child: SizedBox(
                                        width: 40,
                                        height: 40,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 3,
                                          color: cs.primary,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 22),
                      FilledButton.icon(
                        onPressed: _isBusy ? null : pickImage,
                        icon: const Icon(Icons.add_photo_alternate_rounded, size: 22),
                        label: Text(hasOriginal ? 'Change photo' : 'Add photo'),
                      ),
                      const SizedBox(height: 22),
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    Icons.tune_rounded,
                                    color: cs.primary,
                                    size: 22,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    'Adjustments',
                                    style: theme.textTheme.titleMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const Spacer(),
                                  if (hasOriginal)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: cs.primary.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(999),
                                      ),
                                      child: Text(
                                        'Live',
                                        style: theme.textTheme.labelSmall?.copyWith(
                                          color: cs.primary,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Drag sliders — edits apply to your original in real time.',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: _AppColors.mist,
                                ),
                              ),
                              const SizedBox(height: 14),
                              _SliderControl(
                                label: 'Brightness',
                                icon: Icons.wb_sunny_rounded,
                                accent: cs.primary,
                                value: _brightness,
                                min: 0,
                                max: 2,
                                enabled: hasOriginal && !_isBusy,
                                onChanged: (v) {
                                  setState(() => _brightness = v);
                                  applyAdjustments();
                                },
                              ),
                              _SliderControl(
                                label: 'Contrast',
                                icon: Icons.contrast_rounded,
                                accent: cs.secondary,
                                value: _contrast,
                                min: 0,
                                max: 2,
                                enabled: hasOriginal && !_isBusy,
                                onChanged: (v) {
                                  setState(() => _contrast = v);
                                  applyAdjustments();
                                },
                              ),
                              _SliderControl(
                                label: 'Saturation',
                                icon: Icons.palette_rounded,
                                accent: cs.tertiary,
                                value: _saturation,
                                min: 0,
                                max: 2,
                                enabled: hasOriginal && !_isBusy,
                                onChanged: (v) {
                                  setState(() => _saturation = v);
                                  applyAdjustments();
                                },
                              ),
                              _SliderControl(
                                label: 'Exposure (stops)',
                                icon: Icons.brightness_6_rounded,
                                accent: const Color(0xFF7EC8E3),
                                value: _exposureStops,
                                min: -2,
                                max: 2,
                                enabled: hasOriginal && !_isBusy,
                                onChanged: (v) {
                                  setState(() => _exposureStops = v);
                                  applyAdjustments();
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton.icon(
                        onPressed: null,
                        icon: const Icon(Icons.cloud_upload_rounded),
                        label: const Text('Upload to Azure'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: _AppColors.mist,
                          side: BorderSide(color: cs.outline.withValues(alpha: 0.8)),
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                      if (_isBusy && !hasImage)
                        const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: LinearProgressIndicator(
                            minHeight: 3,
                            borderRadius: BorderRadius.all(Radius.circular(2)),
                          ),
                        ),
                      if (_statusMessage != null) ...[
                        const SizedBox(height: 14),
                        Material(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(14),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.info_outline_rounded,
                                  size: 20,
                                  color: cs.primary,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    _statusMessage!,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      height: 1.35,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Slider row with icon, themed track, and value chip.
class _SliderControl extends StatelessWidget {
  const _SliderControl({
    required this.label,
    required this.icon,
    required this.accent,
    required this.value,
    required this.min,
    required this.max,
    required this.enabled,
    required this.onChanged,
  });

  final String label;
  final IconData icon;
  final Color accent;
  final double value;
  final double min;
  final double max;
  final bool enabled;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final double v = value.clamp(min, max);

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: enabled ? accent : _AppColors.mist),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: enabled ? null : _AppColors.mist,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: enabled ? 0.16 : 0.06),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: accent.withValues(alpha: enabled ? 0.35 : 0.1),
                  ),
                ),
                child: Text(
                  v.toStringAsFixed(2),
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: enabled ? accent : _AppColors.mist,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: accent.withValues(alpha: enabled ? 1 : 0.35),
              inactiveTrackColor: theme.colorScheme.outline.withValues(alpha: 0.35),
              thumbColor: enabled ? accent : _AppColors.mist,
            ),
            child: Slider(
              value: v,
              min: min,
              max: max,
              divisions: 40,
              onChanged: enabled ? onChanged : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// Parameters passed to the isolate.
class _EditRequest {
  const _EditRequest({
    required this.originalBytes,
    required this.brightness,
    required this.contrast,
    required this.saturation,
    required this.exposureStops,
  });

  final Uint8List originalBytes;
  final double brightness;
  final double contrast;
  final double saturation;
  final double exposureStops;
}

/// Runs off the UI thread (via `compute`) to keep slider interaction smooth.
///
/// Steps:
/// bytes → img.Image → adjustColor(...) → encodeJpg(...) → bytes
Uint8List _editImageInIsolate(_EditRequest req) {
  final img.Image? decoded = img.decodeImage(req.originalBytes);
  if (decoded == null) {
    throw StateError('Unable to decode image bytes.');
  }

  // Lightroom-like, safe defaults:
  // - brightness/contrast/saturation: 1.0 means "no change"
  // - exposure in stops: 0.0 means "no change"
  //
  // We use `adjustColor` for the first three and apply exposure ourselves so
  // negative exposure (darkening) works too.
  img.Image processed = img.adjustColor(
    decoded,
    brightness: req.brightness, // expected range [0..2], 1.0 = original
    contrast: req.contrast, // expected range [0..2], 1.0 = original
    saturation: req.saturation, // expected range [0..2], 1.0 = original
  );

  // Exposure (stops): multiply RGB by 2^stops.
  // This supports both brightening and darkening.
  if (req.exposureStops != 0.0) {
    final double exposureScale = pow(2.0, req.exposureStops).toDouble();
    for (final frame in processed.frames) {
      for (final p in frame) {
        p
          ..r = (p.r * exposureScale).clamp(0, 255).toInt()
          ..g = (p.g * exposureScale).clamp(0, 255).toInt()
          ..b = (p.b * exposureScale).clamp(0, 255).toInt();
      }
    }
  }

  final List<int> jpeg = img.encodeJpg(processed, quality: 90);
  return Uint8List.fromList(jpeg);
}
