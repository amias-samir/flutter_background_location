import 'dart:io';

/// The top-level names [library] exports, read from its source as
/// `dart format` lays it out: a declaration begins in the first column.
Set<String> publicNamesOf(File library) {
  final names = <String>{};
  final source = library.readAsStringSync();
  final folder = library.parent.path;
  for (final match in _export.allMatches(source)) {
    final uri = match.group(1)!;
    if (uri.contains(':')) continue;
    final exported = publicNamesOf(File('$folder/$uri'));
    final combinators = match.group(2)!;
    for (final combinator in _combinator.allMatches(combinators)) {
      final listed = combinator
          .group(2)!
          .split(',')
          .map((name) => name.trim())
          .where((name) => name.isNotEmpty)
          .toSet();
      final unknown = listed.difference(exported);
      if (unknown.isNotEmpty) {
        throw StateError('${library.path} names $unknown, not in $uri');
      }
      combinator.group(1) == 'show'
          ? exported.retainAll(listed)
          : exported.removeAll(listed);
    }
    names.addAll(exported);
  }
  for (final pattern in <RegExp>[_type, _function, _value]) {
    names.addAll(
      pattern.allMatches(source).map((match) => match.group(1)!),
    );
  }
  return names..removeWhere((name) => name.startsWith('_'));
}

final _export = RegExp(r"^export\s+'([^']+)'([^;]*);", multiLine: true);
final _combinator = RegExp(r'(show|hide)\s+((?:\w+\s*,?\s*)+?)(?=show|hide|$)');
final _type = RegExp(
  r'^(?:(?:abstract|base|final|interface|mixin|sealed)\s+)*'
  r'(?:class|enum|extension\s+type|extension|mixin|typedef)\s+(\w+)',
  multiLine: true,
);
final _function = RegExp(
  r'^(?!import|export|typedef|return|//)[A-Za-z][\w<>?,. ()]*\s(\w+)(?:<[^>]*>)?\(',
  multiLine: true,
);
final _value = RegExp(
  r'^(?:const|final|var|late final)\s+(?!class\b)(?:[\w<>?, ]+\s)?(\w+)\s*=',
  multiLine: true,
);
