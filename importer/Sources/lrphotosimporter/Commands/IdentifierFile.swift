import Foundation

/// Lists of identifiers exchanged with the plugin through files, one per line.
///
/// A large album has more identifiers than macOS allows on a command line.
enum IdentifierFile {

    /// Reads the identifiers the plugin wrote.
    /// - Throws: If the file cannot be read. It must not pass for an empty list, which would
    ///   tell an album sync to take every photo out.
    static func read(_ path: String?) throws -> [String] {
        guard let path else { return [] }
        return try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
    }
}

/// A running list of the assets a batch has imported.
///
/// Results are only printed once the whole batch is done, so without this a helper that dies
/// partway leaves photos in the library that the plugin never hears about.
struct ImportJournal {
    private let path: String
    private let handle: FileHandle

    /// Creates the journal, or returns `nil` if the file cannot be written.
    ///
    /// The import goes ahead without one, so a failure is said on stderr, which reaches the
    /// plugin's log. Otherwise nothing would explain copies left behind by a failed batch.
    init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = FileHandle(forWritingAtPath: path) else {
            Self.warn("Could not create the import journal at \(path)")
            return nil
        }
        self.path = path
        self.handle = handle
    }

    /// Whether the plugin has taken the journal away, which it does when it stops waiting
    /// for the batch. It normally does that after the helper has exited, but it can lose
    /// track of a helper that is still running.
    var isAbandoned: Bool {
        !FileManager.default.fileExists(atPath: path)
    }

    /// Adds an asset that is now in the library.
    func record(_ identifier: String) {
        do {
            try handle.write(contentsOf: Data((identifier + "\n").utf8))
        } catch {
            Self.warn("Could not journal \(identifier): \(error.localizedDescription)")
        }
    }

    private static func warn(_ message: String) {
        FileHandle.standardError.write(Data(("Warning: " + message + "\n").utf8))
    }
}
