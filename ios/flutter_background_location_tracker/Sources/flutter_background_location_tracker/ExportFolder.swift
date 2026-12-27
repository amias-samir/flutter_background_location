import Foundation

/// The folder the app's exports lie in, inside Documents: the only place of an
/// app that the Files app can show. Dart writes the files.
enum ExportFolder {
  /// Creates the folder at `path`. Backups of the phone skip it, as they skip
  /// the routes, unless `includeInBackup`.
  static func prepare(path: String, includeInBackup: Bool) throws {
    var folder = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = !includeInBackup
    try folder.setResourceValues(values)
  }
}
