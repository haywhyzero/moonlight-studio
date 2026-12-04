import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MeanVC2 WavLM config is packaged in the Flutter asset bundle',
      () async {
    // pubspec lists both `assets/models/` and `assets/models/meanvc2/`; the
    // nested folder is the copy the installer reads through rootBundle.
    final data = await rootBundle.load(
      'assets/models/meanvc2/wavlm_large_cfg.pt',
    );
    expect(data.lengthInBytes, greaterThan(0));
  });
}
