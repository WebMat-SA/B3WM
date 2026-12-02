abstract class PreferencesBackend {
  Future<void> init();

  Map<String, Object?> readAll();

  Future<bool> setKey(String key, Object? value);

  Future<bool> removeKey(String key);

  Future<bool> mergeJsonKey(
    String key,
    Map<String, dynamic> base,
    Map<String, dynamic> current,
  );

  Future<void> flush();
}
