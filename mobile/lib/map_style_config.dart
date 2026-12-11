const String _openFreeMapStyle = 'https://tiles.openfreemap.org/styles/positron';

String trke1MapStyleUrl({String? publicKey}) {
  final key = (publicKey ?? const String.fromEnvironment('TAREKY_PUBLIC_KEY')).trim();
  if (key.isEmpty) return _openFreeMapStyle;
  return 'https://api.tareky.com/v1/styles/light?lang=ar&access_token=${Uri.encodeQueryComponent(key)}';
}
