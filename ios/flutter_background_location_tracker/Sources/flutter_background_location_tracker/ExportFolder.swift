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

  /// Bytes of the files in the export folder, nil when it cannot be read.
  static func size(directoryName: String, documents: URL? = nil) -> Int64? {
    guard
      let documents = documents
        ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    else { return nil }
    let folder = documents.appendingPathComponent(directoryName, isDirectory: true)
    guard FileManager.default.fileExists(atPath: folder.path) else { return 0 }
    let files = try? FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: [.fileSizeKey])
    return files?.reduce(Int64(0)) { sum, file in
      sum + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }
  }
}
