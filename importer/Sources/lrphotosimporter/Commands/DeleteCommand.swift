import ArgumentParser
import Foundation

/// Command that deletes one or more photos from the Apple Photos library by their local identifiers.
///
/// Outputs an XML result to stdout indicating success or failure, suitable for parsing
/// by the Lightroom plugin.
struct DeleteCommand: AsyncParsableCommand {
    static var configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete photos from Apple Photos by identifier"
    )

    @Argument(help: "Local identifiers of photos to delete")
    var identifiers: [String] = []

    @Option(name: .customLong("assets-from"), help: "File listing more local identifiers, one per line")
    var assetsFile: String?

    /// Validates identifiers, ensures Photos library write access, and performs the deletion.
    mutating func run() async {
        do {
            identifiers += try IdentifierFile.read(assetsFile)
        } catch {
            print(XMLOutput.deleteError(code: "ASSETS_FILE_UNREADABLE", message: error.localizedDescription))
            return
        }
        guard !identifiers.isEmpty else {
            print(XMLOutput.deleteError(code: "NO_IDENTIFIERS", message: "No identifiers provided"))
            return
        }

        let photoKit = PhotoKitAccessor()

        // Ensure authorization
        do {
            try await photoKit.ensureWriteAccess()
        } catch let error as PhotoKitError {
            print(XMLOutput.deleteError(code: error.code, message: error.errorDescription ?? "Authorization failed"))
            return
        } catch {
            print(XMLOutput.deleteError(code: "AUTH_ERROR", message: error.localizedDescription))
            return
        }

        print(await performDelete(photoKit: photoKit, identifiers: identifiers))
    }

    /// Performs the delete operation against the given photo library.
    ///
    /// An asset the library does not have is the state the caller asked for, so it is not an
    /// error. It is reported, though: an identifier only means something in the library that
    /// issued it, so the caller cannot tell an asset deleted by hand from one that is in
    /// another library unless it knows Photos never had it here.
    ///
    /// - Parameters:
    ///   - photoKit: The photo library to delete assets from.
    ///   - identifiers: Local identifiers of the assets to delete.
    /// - Returns: An XML string describing the result of the deletion.
    func performDelete(photoKit: any PhotoLibrary, identifiers: [String]) async -> String {
        do {
            // What Photos had comes from the delete itself, so the count and the list of
            // what was missing cannot disagree. Matched on the UUID, which is all of an
            // identifier that is sure to be the same on both sides.
            let deleted = Set(
                try await photoKit.deleteAssets(identifiers: identifiers).map(\.uuidPrefix))
            let missing = identifiers.filter { !deleted.contains($0.uuidPrefix) }
            return XMLOutput.deleteSuccess(deletedCount: deleted.count, missing: missing)
        } catch let error as PhotoKitError {
            return XMLOutput.deleteError(code: error.code, message: error.errorDescription ?? "Delete failed")
        } catch {
            return XMLOutput.deleteError(code: "DELETE_FAILED", message: error.localizedDescription)
        }
    }
}
