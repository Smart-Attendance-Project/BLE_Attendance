import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

/// Wraps the MobileFaceNet TFLite model for on-device face embedding
/// generation and comparison.
///
/// Usage:
/// ```dart
/// final recognizer = FaceRecognizer();
/// await recognizer.init();
/// final embedding = recognizer.getEmbedding(croppedFaceImage);
/// final match = recognizer.isMatch(embedding, savedEmbedding);
/// recognizer.dispose();
/// ```
class FaceRecognizer {
  static const int inputSize = 112;
  static const int embeddingSize = 192;
  static const double defaultThreshold = 0.85;

  Interpreter? _interpreter;

  /// Initialise the TFLite interpreter from the bundled asset.
  Future<void> init() async {
    _interpreter = await Interpreter.fromAsset('assets/mobilefacenet.tflite');
  }

  /// Dispose of the interpreter to free native memory.
  void dispose() {
    _interpreter?.close();
    _interpreter = null;
  }

  /// Crop the face region from [fullImage] using the given bounding box,
  /// with additional [padding] (fraction of bbox dimensions) to include
  /// forehead, chin, and ears — produces more robust embeddings.
  static img.Image cropFace(
    img.Image fullImage, {
    required int bboxX,
    required int bboxY,
    required int bboxW,
    required int bboxH,
    double padding = 0.2,
  }) {
    final padW = (bboxW * padding).round();
    final padH = (bboxH * padding).round();

    final x = (bboxX - padW).clamp(0, fullImage.width - 1);
    final y = (bboxY - padH).clamp(0, fullImage.height - 1);
    final w = (bboxW + 2 * padW).clamp(1, fullImage.width - x);
    final h = (bboxH + 2 * padH).clamp(1, fullImage.height - y);

    return img.copyCrop(fullImage, x: x, y: y, width: w, height: h);
  }

  /// Apply per-channel histogram equalisation to normalise brightness and
  /// contrast, making the embedding more robust to lighting changes.
  static img.Image equalizeLighting(img.Image src) {
    final w = src.width;
    final h = src.height;
    final totalPixels = w * h;
    if (totalPixels == 0) return src;

    final result = src.clone();

    for (int c = 0; c < 3; c++) {
      final hist = List<int>.filled(256, 0);
      for (int py = 0; py < h; py++) {
        for (int px = 0; px < w; px++) {
          final pixel = src.getPixel(px, py);
          final val =
              (c == 0 ? pixel.r : c == 1 ? pixel.g : pixel.b)
                  .toInt()
                  .clamp(0, 255);
          hist[val]++;
        }
      }

      final cdf = List<int>.filled(256, 0);
      cdf[0] = hist[0];
      for (int i = 1; i < 256; i++) {
        cdf[i] = cdf[i - 1] + hist[i];
      }

      int cdfMin = totalPixels;
      for (int i = 0; i < 256; i++) {
        if (cdf[i] > 0) {
          cdfMin = cdf[i];
          break;
        }
      }

      final denom = totalPixels - cdfMin;
      final lut = List<int>.filled(256, 0);
      if (denom > 0) {
        for (int i = 0; i < 256; i++) {
          lut[i] = ((cdf[i] - cdfMin) * 255 ~/ denom).clamp(0, 255);
        }
      }

      for (int py = 0; py < h; py++) {
        for (int px = 0; px < w; px++) {
          final pixel = result.getPixel(px, py);
          final origVal =
              (c == 0 ? pixel.r : c == 1 ? pixel.g : pixel.b)
                  .toInt()
                  .clamp(0, 255);
          final nv = lut[origVal];
          if (c == 0) {
            pixel.r = nv as num;
          } else if (c == 1) {
            pixel.g = nv as num;
          } else {
            pixel.b = nv as num;
          }
        }
      }
    }

    return result;
  }

  /// Preprocesses face image with adaptive brightness, contrast, gamma,
  /// hue-preserving white balance, side-light balancing, and local CLAHE.
  ///
  /// Preserves the standard boost in normal indoor lighting so existing
  /// registered embeddings remain compatible, while actively neutralizing
  /// sunlight color casts, blown highlights, and deep shadow contrast.
  static img.Image preprocessFace(img.Image src) {
    final result = src.clone();
    final w = result.width;
    final h = result.height;
    if (w == 0 || h == 0) return result;

    final lighting = analyzeFaceLighting(result);
    final avg = lighting['avg'] ?? 128.0;
    final diff = lighting['diff'] ?? 0.0;
    final highlightRatio = lighting['highlightRatio'] ?? 0.0;
    final shadowRatio = lighting['shadowRatio'] ?? 0.0;

    final isHarshOrHighLight =
        avg > 150.0 ||
        highlightRatio >= 0.08 ||
        diff > 40.0 ||
        shadowRatio >= 0.22;

    if (!isHarshOrHighLight) {
      // Standard indoor path — keep identical to preserve registered profiles.
      const double brightnessBoost = 15.0;
      const double contrastFactor = 1.15;
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          final pixel = result.getPixel(x, y);
          final r = 128.0 + (pixel.r.toDouble() + brightnessBoost - 128.0) * contrastFactor;
          final g = 128.0 + (pixel.g.toDouble() + brightnessBoost - 128.0) * contrastFactor;
          final b = 128.0 + (pixel.b.toDouble() + brightnessBoost - 128.0) * contrastFactor;
          pixel.r = r.clamp(0.0, 255.0);
          pixel.g = g.clamp(0.0, 255.0);
          pixel.b = b.clamp(0.0, 255.0);
        }
      }
      return equalizeLighting(result);
    }

    // 1. Neutralize warm sunlight / cool shade hue cast before luminance work.
    _normalizeWhiteBalance(result);

    // 2. Smoothly balance side-lit cheeks so neither half clips or crushes.
    if (diff > 40.0) {
      _balanceHorizontalLighting(result, targetAvg: avg.clamp(95.0, 145.0));
    }

    // 3. Hue-preserving adaptive gamma + highlight rolloff on luminance.
    _applyGammaAndHighlightRolloff(result, currentAvg: avg);

    // 4. Local contrast-limited luminance equalization (CLAHE) with hue scaling.
    return _applyClaheLuma(result);
  }

  static void _normalizeWhiteBalance(img.Image image) {
    final w = image.width;
    final h = image.height;
    double sumR = 0, sumG = 0, sumB = 0;
    int count = 0;
    double allR = 0, allG = 0, allB = 0;
    final total = w * h;
    if (total == 0) return;

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = image.getPixel(x, y);
        final r = p.r.toDouble();
        final g = p.g.toDouble();
        final b = p.b.toDouble();
        allR += r;
        allG += g;
        allB += b;
        final lum = 0.299 * r + 0.587 * g + 0.114 * b;
        if (lum >= 25.0 && lum <= 235.0) {
          sumR += r;
          sumG += g;
          sumB += b;
          count++;
        }
      }
    }

    final useAll = count < 16;
    final denom = (useAll ? total : count).toDouble();
    final meanR = (useAll ? allR : sumR) / denom;
    final meanG = (useAll ? allG : sumG) / denom;
    final meanB = (useAll ? allB : sumB) / denom;
    final gray = (meanR + meanG + meanB) / 3.0;
    if (gray < 1.0) return;

    // Damped 60% toward neutral gray-world to remove harsh color casts without
    // washing out natural skin tones.
    final gainR = (1.0 + 0.60 * ((gray / max(meanR, 1.0)) - 1.0)).clamp(0.80, 1.25);
    final gainG = (1.0 + 0.60 * ((gray / max(meanG, 1.0)) - 1.0)).clamp(0.80, 1.25);
    final gainB = (1.0 + 0.60 * ((gray / max(meanB, 1.0)) - 1.0)).clamp(0.80, 1.25);

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = image.getPixel(x, y);
        p.r = (p.r.toDouble() * gainR).clamp(0.0, 255.0);
        p.g = (p.g.toDouble() * gainG).clamp(0.0, 255.0);
        p.b = (p.b.toDouble() * gainB).clamp(0.0, 255.0);
      }
    }
  }

  static void _applyGammaAndHighlightRolloff(
    img.Image image, {
    required double currentAvg,
  }) {
    final avgNorm = (currentAvg / 255.0).clamp(0.15, 0.90);
    // Maps currentAvg smoothly toward ~0.48 (luma ~122).
    final gamma = (log(0.48) / log(avgNorm)).clamp(0.68, 1.85);

    for (int y = 0; y < image.height; y++) {
      for (int x = 0; x < image.width; x++) {
        final p = image.getPixel(x, y);
        final r = p.r.toDouble();
        final g = p.g.toDouble();
        final b = p.b.toDouble();
        final oldY = 0.299 * r + 0.587 * g + 0.114 * b;
        if (oldY < 0.5) continue;

        // Soft-knee highlight compression above 185 prevents specular clipping.
        final compressedY = oldY <= 185.0
            ? oldY
            : 185.0 + (oldY - 185.0) / (1.0 + (oldY - 185.0) / 95.0);
        final gammaY = 255.0 * pow((compressedY / 255.0).clamp(0.0, 1.0), gamma);
        final scale = (gammaY / oldY).clamp(0.35, 2.1);

        p.r = (r * scale).clamp(0.0, 255.0);
        p.g = (g * scale).clamp(0.0, 255.0);
        p.b = (b * scale).clamp(0.0, 255.0);
      }
    }
  }

  static img.Image _applyClaheLuma(img.Image src) {
    final w = src.width;
    final h = src.height;
    final result = src.clone();
    if (w < 4 || h < 4) return result;

    final gridCols = w >= 16 ? 4 : 1;
    final gridRows = h >= 16 ? 4 : 1;
    const bins = 64;

    final luma = List<double>.filled(w * h, 0.0);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = src.getPixel(x, y);
        luma[y * w + x] =
            0.299 * p.r.toDouble() +
            0.587 * p.g.toDouble() +
            0.114 * p.b.toDouble();
      }
    }

    final tileW = w / gridCols;
    final tileH = h / gridRows;
    final luts = List.generate(
      gridRows,
      (_) => List.generate(gridCols, (_) => List<double>.filled(bins, 0.0)),
    );

    for (int ty = 0; ty < gridRows; ty++) {
      final y0 = (ty * tileH).floor().clamp(0, h - 1);
      final y1 = ((ty + 1) * tileH).ceil().clamp(y0 + 1, h);
      for (int tx = 0; tx < gridCols; tx++) {
        final x0 = (tx * tileW).floor().clamp(0, w - 1);
        final x1 = ((tx + 1) * tileW).ceil().clamp(x0 + 1, w);

        final hist = List<int>.filled(bins, 0);
        int tileCount = 0;
        for (int y = y0; y < y1; y++) {
          for (int x = x0; x < x1; x++) {
            final bin = (luma[y * w + x] * (bins - 1) / 255.0)
                .round()
                .clamp(0, bins - 1);
            hist[bin]++;
            tileCount++;
          }
        }
        if (tileCount == 0) continue;

        final clipLimit = max(1, (tileCount * 2.5 / bins).round());
        int excess = 0;
        for (int i = 0; i < bins; i++) {
          if (hist[i] > clipLimit) {
            excess += hist[i] - clipLimit;
            hist[i] = clipLimit;
          }
        }
        final addAll = excess ~/ bins;
        final rem = excess % bins;
        for (int i = 0; i < bins; i++) {
          hist[i] += addAll + (i < rem ? 1 : 0);
        }

        final cdf = List<int>.filled(bins, 0);
        cdf[0] = hist[0];
        for (int i = 1; i < bins; i++) {
          cdf[i] = cdf[i - 1] + hist[i];
        }
        int cdfMin = tileCount;
        for (int i = 0; i < bins; i++) {
          if (cdf[i] > 0) {
            cdfMin = cdf[i];
            break;
          }
        }
        final denom = max(1, tileCount - cdfMin);
        for (int i = 0; i < bins; i++) {
          luts[ty][tx][i] =
              (((cdf[i] - cdfMin) * 255.0) / denom).clamp(0.0, 255.0);
        }
      }
    }

    for (int y = 0; y < h; y++) {
      final fy = ((y + 0.5) / tileH) - 0.5;
      final ty0 = fy.floor().clamp(0, gridRows - 1);
      final ty1 = (ty0 + 1).clamp(0, gridRows - 1);
      final wy = (fy - ty0).clamp(0.0, 1.0);

      for (int x = 0; x < w; x++) {
        final fx = ((x + 0.5) / tileW) - 0.5;
        final tx0 = fx.floor().clamp(0, gridCols - 1);
        final tx1 = (tx0 + 1).clamp(0, gridCols - 1);
        final wx = (fx - tx0).clamp(0.0, 1.0);

        final oldY = luma[y * w + x];
        final bin = (oldY * (bins - 1) / 255.0).round().clamp(0, bins - 1);

        final v00 = luts[ty0][tx0][bin];
        final v10 = luts[ty0][tx1][bin];
        final v01 = luts[ty1][tx0][bin];
        final v11 = luts[ty1][tx1][bin];

        final top = v00 + (v10 - v00) * wx;
        final bot = v01 + (v11 - v01) * wx;
        final eqY = top + (bot - top) * wy;

        // Blend 75% CLAHE + 25% pre-CLAHE for natural local texture, preserving hue.
        final targetY = 0.75 * eqY + 0.25 * oldY;
        final scale = ((targetY + 1.0) / (oldY + 1.0)).clamp(0.45, 2.15);

        final p = result.getPixel(x, y);
        p.r = (p.r.toDouble() * scale).clamp(0.0, 255.0);
        p.g = (p.g.toDouble() * scale).clamp(0.0, 255.0);
        p.b = (p.b.toDouble() * scale).clamp(0.0, 255.0);
      }
    }

    return result;
  }

  static void _balanceHorizontalLighting(
    img.Image image, {
    required double targetAvg,
  }) {
    final w = image.width;
    final h = image.height;
    if (w < 2 || h == 0) return;

    final midX = w ~/ 2;
    double leftSum = 0.0;
    double rightSum = 0.0;
    int leftCount = 0;
    int rightCount = 0;

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = image.getPixel(x, y);
        final lum =
            0.299 * p.r.toDouble() +
            0.587 * p.g.toDouble() +
            0.114 * p.b.toDouble();
        if (x < midX) {
          leftSum += lum;
          leftCount++;
        } else {
          rightSum += lum;
          rightCount++;
        }
      }
    }

    final avgLeft = leftCount > 0 ? leftSum / leftCount : targetAvg;
    final avgRight = rightCount > 0 ? rightSum / rightCount : targetAvg;
    final leftGain = (targetAvg / max(avgLeft, 25.0)).clamp(0.65, 1.45);
    final rightGain = (targetAvg / max(avgRight, 25.0)).clamp(0.65, 1.45);

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final t = x / (w - 1);
        final gain = leftGain + (rightGain - leftGain) * t;
        final p = image.getPixel(x, y);
        p.r = (p.r.toDouble() * gain).clamp(0.0, 255.0);
        p.g = (p.g.toDouble() * gain).clamp(0.0, 255.0);
        p.b = (p.b.toDouble() * gain).clamp(0.0, 255.0);
      }
    }
  }

  /// Generate a 192-dimensional embedding from a cropped face image.
  ///
  /// [faceImage] should already be cropped to the face bounding box.
  /// The method handles lighting normalisation, resizing to 112×112,
  /// and normalising pixel values.
  List<double> getEmbedding(img.Image faceImage) {
    final interpreter = _interpreter;
    if (interpreter == null) {
      throw StateError('FaceRecognizer not initialised. Call init() first.');
    }

    // Preprocess face image (brightness, contrast, and histogram equalization)
    final preprocessed = preprocessFace(faceImage);

    // Resize to model input dimensions
    final resized =
        img.copyResize(preprocessed, width: inputSize, height: inputSize);

    // Build input tensor [1, 112, 112, 3] with normalised float32 values
    final input = Float32List(1 * inputSize * inputSize * 3);
    int idx = 0;
    for (int y = 0; y < inputSize; y++) {
      for (int x = 0; x < inputSize; x++) {
        final pixel = resized.getPixel(x, y);
        // MobileFaceNet was trained with BGR channel order (OpenCV convention).
        // Swap R and B when building the input tensor.
        input[idx++] = (pixel.b.toDouble() - 127.5) / 127.5; // B → channel 0
        input[idx++] = (pixel.g.toDouble() - 127.5) / 127.5; // G → channel 1
        input[idx++] = (pixel.r.toDouble() - 127.5) / 127.5; // R → channel 2
      }
    }

    // Reshape to [1, 112, 112, 3]
    final inputTensor = input.reshape([1, inputSize, inputSize, 3]);

    // Output tensor [1, 192]
    final output =
        List.filled(1 * embeddingSize, 0.0).reshape([1, embeddingSize]);

    interpreter.run(inputTensor, output);

    // Flatten and L2-normalise the output embedding
    final embedding = List<double>.from(output[0] as List);
    return _l2Normalise(embedding);
  }

  /// Compute the Euclidean (L2) distance between two embeddings.
  double distance(List<double> a, List<double> b) {
    if (a.length != b.length) {
      throw ArgumentError(
        'Embedding dimensions do not match: ${a.length} vs ${b.length}',
      );
    }
    double sum = 0;
    for (int i = 0; i < a.length; i++) {
      final diff = a[i] - b[i];
      sum += diff * diff;
    }
    return sqrt(sum);
  }

  /// Returns `true` when the Euclidean distance between the two embeddings
  /// is below [threshold] (lower distance = more similar).
  bool isMatch(
    List<double> a,
    List<double> b, {
    double threshold = defaultThreshold,
  }) {
    return distance(a, b) < threshold;
  }

  List<double> _l2Normalise(List<double> vec) {
    double norm = 0;
    for (final v in vec) {
      norm += v * v;
    }
    norm = sqrt(norm);
    if (norm == 0) return vec;
    return vec.map((v) => v / norm).toList();
  }

  /// Analyze the lighting of a face image, returning average brightness,
  /// left-right asymmetry, highlight clipping ratio, and shadow ratio.
  static Map<String, double> analyzeFaceLighting(img.Image faceImage) {
    if (faceImage.width == 0 || faceImage.height == 0) {
      return {
        'avg': 0.0,
        'diff': 0.0,
        'highlightRatio': 0.0,
        'shadowRatio': 0.0,
      };
    }

    final midX = faceImage.width ~/ 2;
    double leftLuminance = 0.0;
    int leftCount = 0;
    double rightLuminance = 0.0;
    int rightCount = 0;
    int highlightCount = 0;
    int shadowCount = 0;

    for (int y = 0; y < faceImage.height; y++) {
      for (int x = 0; x < faceImage.width; x++) {
        final pixel = faceImage.getPixel(x, y);
        final r = pixel.r.toDouble();
        final g = pixel.g.toDouble();
        final b = pixel.b.toDouble();
        // Standard relative luminance formula
        final luminance = 0.299 * r + 0.587 * g + 0.114 * b;

        if (luminance >= 215.0) highlightCount++;
        if (luminance <= 50.0) shadowCount++;

        if (x < midX) {
          leftLuminance += luminance;
          leftCount++;
        } else {
          rightLuminance += luminance;
          rightCount++;
        }
      }
    }

    final totalCount = leftCount + rightCount;
    final avgLeft = leftCount > 0 ? leftLuminance / leftCount : 0.0;
    final avgRight = rightCount > 0 ? rightLuminance / rightCount : 0.0;
    final avgTotal =
        totalCount > 0 ? (leftLuminance + rightLuminance) / totalCount : 0.0;
    final difference = (avgLeft - avgRight).abs();

    return {
      'avg': avgTotal,
      'diff': difference,
      'highlightRatio': totalCount > 0 ? highlightCount / totalCount : 0.0,
      'shadowRatio': totalCount > 0 ? shadowCount / totalCount : 0.0,
    };
  }
}
