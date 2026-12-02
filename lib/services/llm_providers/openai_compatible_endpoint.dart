/// A configured path is the compatible API root. A host alone uses v1.
Uri openAiCompatibleEndpoint(Uri base, String resource) {
  final path = base.path.replaceFirst(RegExp(r'/+$'), '');
  final root = path.isEmpty ? '/v1' : path;
  return base.replace(path: '$root/$resource');
}
