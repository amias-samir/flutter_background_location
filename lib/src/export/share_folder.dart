import 'dart:io';

import 'package:path/path.dart' as path_util;

import '../domain/export_models.dart';
import '../domain/tracking_error.dart';

/// The folder in the app's cache that holds copies for a share sheet.
/// Internal.
///
/// A copy is deleted by the host once shared; one it forgot is removed when
/// the next is made and it is older than [staleAfter].
final class ShareFolder {
  const ShareFolder(
    this._cache, {
    this.staleAfter = const Duration(hours: 24),
  });

  final Future<Directory> Function() _cache;
  final Duration staleAfter;

  Future<Directory> _folder() async => Directory(
        path_util.join(
          (await _cache()).path,
          'flutter_background_location_share',
        ),
      );

  /// Deletes every copy.
  Future<void> clear() async {
    final folder = await _folder();
    if (await folder.exists()) await folder.delete(recursive: true);
  }

  /// The folder, without old copies.
  Future<Directory> open() async {
    final folder = await _folder();
    await folder.create(recursive: true);
    final threshold = DateTime.now().toUtc().subtract(staleAfter);
    await for (final entity in folder.list(followLinks: false)) {
      if (entity is! File) continue;
      try {
        final modified = (await entity.stat()).modified.toUtc();
        if (modified.isBefore(threshold)) await entity.delete();
      } on FileSystemException {
        // An old copy that stays must not prevent a new one.
      }
    }
    return folder;
  }
}

/// A copy in a [ShareFolder].
final class ShareFile implements PreparedTrackShareFile {
  const ShareFile({
    required this.file,
    required this.allowedRoot,
    required this.mimeType,
    required this.displayName,
  });

  final File file;
  final String allowedRoot;

  @override
  String get path => file.path;

  @override
  final String mimeType;

  @override
  final String displayName;

  @override
  Future<void> delete() async {
    final root = path_util.normalize(path_util.absolute(allowedRoot));
    final candidate = path_util.normalize(path_util.absolute(file.path));
    if (!path_util.isWithin(root, candidate)) {
      throw const TrackingExportException(
        code: 'unsafe_share_cache_path',
        message: 'The prepared share file is outside the managed cache.',
      );
    }
    if (await file.exists()) await file.delete();
  }
}
