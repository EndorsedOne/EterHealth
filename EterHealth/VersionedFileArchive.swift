import Foundation

/// Immutable local versions. No rotation deletes the last good copy; failure
/// to preserve a version aborts the caller's replacement of the primary file.
enum VersionedFileArchive {
    static func versionsDirectory(beside url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-versions", isDirectory: true)
    }

    static func hasVersions(beside url: URL) throws -> Bool {
        do { return try !FileManager.default.contentsOfDirectory(at: versionsDirectory(beside: url), includingPropertiesForKeys: nil).isEmpty }
        catch CocoaError.fileReadNoSuchFile { return false }
    }
    static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    @discardableResult
    static func preserve(_ data: Data, beside url: URL) throws -> URL {
        let directory = versionsDirectory(beside: url)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString).json"
        let version = directory.appendingPathComponent(name)
        try data.write(to: version, options: .atomic)
        guard try Data(contentsOf: version) == data else { throw ArchiveError.verificationFailed }
        return version
    }

    enum ArchiveError: LocalizedError {
        case changedExternally, verificationFailed
        var errorDescription: String? {
            switch self {
            case .changedExternally: return "El archivo cambió desde su lectura. Vuelve a cargarlo antes de guardar."
            case .verificationFailed: return "No se pudo verificar el archivo guardado. Se conserva la versión anterior."
            }
        }
    }
}
