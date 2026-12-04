import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/branding.dart';
import 'package:moonlight_studio/features/studio/branded_loading_overlay.dart';

void main() {
  testWidgets('shows startup message and an indeterminate progress bar',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              BrandedLoadingOverlay(message: 'Loading face-tracking model...'),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Loading face-tracking model...'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('uses the Moonlight mark when no logo path is supplied',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              BrandedLoadingOverlay(message: 'Stopping studio...'),
            ],
          ),
        ),
      ),
    );

    final images = tester.widgetList<Image>(find.byType(Image));
    expect(
      images.any(
        (image) =>
            image.image is AssetImage &&
            (image.image as AssetImage).assetName == BrandingAssets.mark,
      ),
      isTrue,
    );
    expect(find.byIcon(Icons.nightlight_round), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
