import Foundation
import Photos

/// Keeping an album's title the same as its collection's name.
///
/// Apart from the PhotoKit plumbing so it can be tested directly.
enum AlbumTitle {

    /// Renames an album whose title is no longer its collection's name.
    ///
    /// Renames only ever travel from Lightroom to Photos, so without this an album renamed in
    /// Photos would keep that name forever. Lightroom is the authority on titles the same way
    /// it is on membership.
    ///
    /// Never throws. The album is the right one whatever it is called, and the photos going
    /// into it matter more than its name, so a rename that does not happen is only a warning.
    /// It is tried again on the next publish.
    static func enforce(
        _ title: String, current: String?, renamable: Bool, rename: () async throws -> Void
    ) async {
        guard current != title else { return }
        let was = current ?? "untitled"
        guard renamable else {
            warn("Photos does not allow renaming the album \(was) to \(title)")
            return
        }
        do {
            try await rename()
        } catch {
            warn("Could not rename the album \(was) to \(title): \(error.localizedDescription)")
        }
    }

    private static func warn(_ message: String) {
        FileHandle.standardError.write(Data(("Warning: " + message + "\n").utf8))
    }
}

/// Album management, mirroring Lightroom's published collections into Photos.
///
/// Lives apart from the asset operations in ``PhotoKitAccessor`` because the two have little
/// to do with each other: these only ever touch containers, never the photos inside them.
extension PhotoKitAccessor {

    /// Creates a container and returns its identifier, mapping failures to one error.
    private func create(
        _ name: String, _ placeholder: @escaping () -> PHObjectPlaceholder?
    ) async throws -> String {
        var identifier: String?
        do {
            try await perform("creating \(name)") {
                identifier = placeholder()?.localIdentifier
            }
        } catch let error as PhotoKitError {
            throw error
        } catch {
            throw PhotoKitError.createCollectionFailed(name: name, reason: error.localizedDescription)
        }
        guard let identifier else {
            throw PhotoKitError.createCollectionFailed(name: name, reason: "Placeholder not created")
        }
        return identifier
    }

    private func applyRename(
        _ identifier: String, _ name: String, _ changes: @escaping () -> Void
    ) async throws {
        do {
            try await perform("renaming to \(name)", changes)
        } catch let error as PhotoKitError {
            throw error
        } catch {
            throw PhotoKitError.renameCollectionFailed(
                identifier: identifier, name: name, reason: error.localizedDescription
            )
        }
    }

    private func applyDelete(
        _ identifier: String, _ what: String, _ changes: @escaping () -> Void
    ) async throws {
        do {
            try await perform("deleting the \(what)", changes)
        } catch let error as PhotoKitError {
            throw error
        } catch {
            throw PhotoKitError.deleteCollectionFailed(
                identifier: identifier, reason: error.localizedDescription
            )
        }
    }

    func ensureAlbum(identifier: String?, name: String) async throws -> CollectionRef {
        if let identifier, let found = await fetchAlbum(withIdentifier: identifier) {
            await AlbumTitle.enforce(
                name, current: found.localizedTitle, renamable: found.canPerform(.rename)
            ) {
                try await self.renameAlbum(identifier: found.localIdentifier, to: name)
            }
            return CollectionRef(identifier: found.localIdentifier, created: false)
        }
        // No matching by name. Albums all sit at the top level, where an album the user
        // happens to have given this name would be absorbed by mistake.
        let created = try await create(name) {
            PHAssetCollectionChangeRequest
                .creationRequestForAssetCollection(withTitle: name)
                .placeholderForCreatedAssetCollection
        }
        return CollectionRef(identifier: created, created: true)
    }

    func renameAlbum(identifier: String, to name: String) async throws {
        guard let album = await fetchAlbum(withIdentifier: identifier) else {
            throw PhotoKitError.albumNotFound(identifier: identifier)
        }
        try require(album, .rename, "renaming")
        try await applyRename(identifier, name) {
            PHAssetCollectionChangeRequest(for: album)?.title = name
        }
    }

    func deleteAlbum(identifier: String) async throws {
        guard let album = await fetchAlbum(withIdentifier: identifier) else {
            // Already gone is the state the caller wanted.
            return
        }
        try require(album, .delete, "deleting")
        try await applyDelete(identifier, "album") {
            PHAssetCollectionChangeRequest.deleteAssetCollections([album] as NSArray)
        }
    }

    func albumExists(identifier: String) async -> Bool {
        await fetchAlbum(withIdentifier: identifier) != nil
    }

    func assetIdentifiers(inAlbum identifier: String) async -> [String] {
        guard let album = await fetchAlbum(withIdentifier: identifier) else { return [] }
        var identifiers: [String] = []
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
            identifiers.append(asset.localIdentifier)
        }
        return identifiers
    }

    func removeAssets(identifiers: [String], fromAlbum identifier: String) async throws {
        if identifiers.isEmpty { return }
        guard let album = await fetchAlbum(withIdentifier: identifier) else {
            throw PhotoKitError.albumNotFound(identifier: identifier)
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        guard assets.count > 0 else { return } // swiftlint:disable:this empty_count
        try require(album, .removeContent, "removing photos")
        do {
            try await perform("removing photos from the album") {
                PHAssetCollectionChangeRequest(for: album)?.removeAssets(assets)
            }
        } catch let error as PhotoKitError {
            throw error
        } catch {
            throw PhotoKitError.removeFromAlbumFailed(
                albumID: identifier, reason: error.localizedDescription
            )
        }
    }
}
