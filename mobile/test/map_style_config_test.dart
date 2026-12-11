import 'package:flutter_test/flutter_test.dart';
import 'package:trke1/map_style_config.dart';

void main() {
  test('uses OpenFreeMap when no Tareky key is configured', () {
    expect(
      trke1MapStyleUrl(publicKey: ''),
      'https://tiles.openfreemap.org/styles/positron',
    );
  });

  test('uses the Arabic Tareky style when a public key is provided', () {
    expect(
      trke1MapStyleUrl(publicKey: 'test-key'),
      'https://api.tareky.com/v1/styles/light?lang=ar&access_token=test-key',
    );
  });
}
