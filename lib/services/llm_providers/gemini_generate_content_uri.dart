/// Gemini catalogs return `models/{model}`. A manual or migrated model may
/// hold just `{model}`. Only the HTTP resource path shares these spellings.
Uri buildGeminiGenerateContentUri({
  required String baseUrl,
  required String model,
  required String apiKey,
}) {
  const prefix = 'models/';
  final id = model.startsWith(prefix) ? model.substring(prefix.length) : model;
  final base = Uri.parse(baseUrl);
  final path = base.path.replaceFirst(RegExp(r'/+$'), '');
  return base.replace(
    path: '$path/models/${Uri.encodeComponent(id)}:generateContent',
    queryParameters: {...base.queryParameters, 'key': apiKey},
  );
}
