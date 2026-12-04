import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:moonlight_studio/app/app.dart';
import 'package:moonlight_studio/features/studio/studio_providers.dart';

void main() {
  testWidgets('shell renders Studio and navigates to the other sections',
      (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          cameraDevicesProvider.overrideWith((ref) async => []),
          audioDevicesProvider.overrideWith((ref) async => []),
        ],
        child: const MoonlightStudioApp(showSplash: false, showOnboarding: false),
      ),
    );
    await tester.pump();

    // Sidebar and page header both say "Studio".
    expect(find.text('Studio'), findsWidgets);
    expect(find.text('Voice Library'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Voice Library'));
    await tester.pumpAndSettle();
    expect(find.text('CURRENT PATH'), findsOneWidget);
    expect(find.text('SAVED PROFILES'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();
    expect(find.text('General'), findsWidgets);
    expect(find.text('Changes are saved immediately to a local JSON file.'),
        findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Account').first);
    await tester.pumpAndSettle();
    expect(find.text('Enter activation code'), findsOneWidget);
    expect(find.text('SETUP REQUIREMENTS'), findsOneWidget);
    expect(find.text('ADVANCED'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('studio shows the idle state before a session starts',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          cameraDevicesProvider.overrideWith((ref) async => []),
          audioDevicesProvider.overrideWith((ref) async => []),
        ],
        child: const MoonlightStudioApp(showSplash: false, showOnboarding: false),
      ),
    );
    await tester.pump();

    expect(find.text('IDLE'), findsOneWidget);
    expect(find.text('No active session'), findsOneWidget);
    expect(find.text('Start Studio'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
