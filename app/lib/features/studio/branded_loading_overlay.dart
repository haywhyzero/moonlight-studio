import 'package:flutter/material.dart';

import '../../app/branding.dart';
import '../../app/theme/moonlight_theme.dart';

/// Blocking startup indicator. Supply a GIF asset path to show an animated
/// brand mark; Flutter animates GIF assets automatically.
class BrandedLoadingOverlay extends StatelessWidget {
  final String message;
  final String? logoAssetPath;
  final double? progress;

  const BrandedLoadingOverlay({
    super.key,
    required this.message,
    this.logoAssetPath,
    this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final normalizedProgress = progress?.clamp(0.0, 1.0).toDouble();

    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withOpacity(0.72),
        child: Center(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 28),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (logoAssetPath case final assetPath?)
                      Image.asset(
                        assetPath,
                        width: 96,
                        height: 96,
                        fit: BoxFit.contain,
                        errorBuilder: (context, error, stackTrace) =>
                            Image.asset(
                          BrandingAssets.mark,
                          width: 96,
                          height: 96,
                          fit: BoxFit.contain,
                          errorBuilder: (context, fallbackError, stackTrace) =>
                              const _LoadingFallback(),
                        ),
                      )
                    else
                      const _LoadingFallback(),
                    const SizedBox(height: 20),
                    Text(
                      message,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: MoonlightPalette.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 18),
                    LinearProgressIndicator(value: normalizedProgress),
                    const SizedBox(height: 12),
                    const Text(
                      'First startup may take a few minutes while models load.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: MoonlightPalette.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LoadingFallback extends StatelessWidget {
  const _LoadingFallback();

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 96,
        height: 96,
        child: Image.asset(
          BrandingAssets.mark,
          fit: BoxFit.contain,
          semanticLabel: 'Moonlight Studio',
          errorBuilder: (context, error, stackTrace) =>
              const Icon(Icons.broken_image_outlined, size: 36),
        ),
      );
}
