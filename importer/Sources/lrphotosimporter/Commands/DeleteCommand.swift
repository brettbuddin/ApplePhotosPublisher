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
        // Asked before the delete, after which none of them would be found.
        var missing: [String] = []
        for identifier in identifiers {
            if !(await photoKit.assetExists(identifier: identifier.uuidPrefix)) {
                missing.append(identifier)
            }
        }

        do {
            let deleted = try await photoKit.deleteAssets(identifiers: identifiers)
            return XMLOutput.deleteSuccess(deletedCount: deleted, missing: missing)
        } catch let error as PhotoKitError {
            return XMLOutput.deleteError(code: error.code, message: error.errorDescription ?? "Delete failed")
        } catch {
            return XMLOutput.deleteError(code: "DELETE_FAILED", message: error.localizedDescription)
        }
    }
}
