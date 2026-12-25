import Foundation
import Photos

/// Real implementation using Photos.framework for the importer tool
///
/// Note: This class is marked `@unchecked Sendable` because it has no mutable state
/// and all PHPhotoLibrary methods are thread-safe.
final class PhotoKitAccessor: PhotoLibrary, @unchecked Sendable {

    // MARK: - Authorization

    /// Check current authorization status
    func authorizationStatus() async -> PHAuthorizationStatus {
        return PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    /// Request authorization if needed
    func requestAuthorization() async -> PHAuthorizationStatus {
        return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Ensure we have read access, throwing if not
    func ensureReadAccess() async throws {
        let status = await authorizationStatus()

        switch status {
        case .authorized, .limited:
            return
        case .notDetermined:
            let newStatus = await requestAuthorization()
            if newStatus != .authorized && newStatus != .limited {
                throw PhotoKitError.readAuthorizationDenied
            }
        default:
            throw PhotoKitError.readAuthorizationDenied
        }
    }

    /// Ensure we have full read/write access, throwing if not.
    ///
    /// macOS only shows the Photos permission prompt while the status is
    /// `.notDetermined`. Once the user has answered, whether with Full Access,
    /// Limited Access or Don't Allow, another request does not show the prompt
    /// unless the decision is reset. Direct users to System Settings. Each outcome short of full
    /// access maps to its own error so the user can be told what to change.
    func ensureWriteAccess() async throws {
        var status = await authorizationStatus()
        if status == .notDetermined {
            status = await requestAuthorization()
        }

        switch status {
        case .authorized:
            return
        case .limited:
            throw PhotoKitError.writeAuthorizationLimited
        case .restricted:
            throw PhotoKitError.writeAuthorizationRestricted
        case .denied, .notDetermined:
            throw PhotoKitError.writeAuthorizationDenied
        @unknown default:
            throw PhotoKitError.writeAuthorizationDenied
        }
    }

    // MARK: - Change Transactions

    /// Runs a change transaction, translating a dismissed confirmation dialog into
    /// ``PhotoKitError/userCancelled(operation:)``.
    ///
    /// Deleting an album or a folder always raises that dialog, so a refusal has to stay
    /// distinguishable from a genuine failure. PhotoKit reports it as
    /// `PHPhotosErrorUserCancelled`, whose own message is only "The operation couldn't be
    /// completed", so the description has to come from us.
    func perform(_ operation: String, _ changes: @escaping () -> Void) async throws {
        do {
            try await PHPhotoLibrary.shared().performChanges(changes)
        } catch let error as NSError
            where error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.userCancelled.rawValue {
            throw PhotoKitError.userCancelled(operation: operation)
        }
    }

    /// Throws unless Photos permits `operation` on `collection`.
    func require(
        _ collection: PHCollection, _ operation: PHCollectionEditOperation, _ name: String
    ) throws {
        guard collection.canPerform(operation) else {
            throw PhotoKitError.operationNotPermitted(
                identifier: collection.localIdentifier, operation: name
            )
        }
    }

    // MARK: - Asset Operations

    /// Fetch an asset by its local identifier
    func fetchAsset(withIdentifier identifier: String) async -> PHAsset? {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        return result.firstObject
    }

    /// Reports whether an asset is still present in the library
    func assetExists(identifier: String) async -> Bool {
        await isAssetAccessible(identifier: identifier)
    }

    /// Check if an asset is accessible
    func isAssetAccessible(identifier: String) async -> Bool {
        guard let asset = await fetchAsset(withIdentifier: identifier) else {
            return false
        }
        return asset.mediaType != .unknown
    }

    /// Fetch all albums containing a specific asset
    func fetchAlbumsContaining(assetIdentifier: String) async -> [AlbumMembership] {
        guard let asset = await fetchAsset(withIdentifier: assetIdentifier) else {
            return []
        }

        let collections = PHAssetCollection.fetchAssetCollectionsContaining(
            asset,
            with: .album,
            options: nil
        )

        var memberships: [AlbumMembership] = []
        collections.enumerateObjects { collection, _, _ in
            memberships.append(AlbumMembership(
                uuid: collection.localIdentifier,
                title: collection.localizedTitle
            ))
        }
        return memberships
    }

    /// Fetch an album by its local identifier
    func fetchAlbum(withIdentifier identifier: String) async -> PHAssetCollection? {
        let result = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [identifier],
            options: nil
        )
        return result.firstObject
    }

    /// Check if an asset is marked as favorite
    func isFavorite(assetIdentifier: String) async -> Bool {
        guard let asset = await fetchAsset(withIdentifier: assetIdentifier) else {
            return false
        }
        return asset.isFavorite
    }

    /// Set the favorite status on an asset
    func setFavorite(_ favorite: Bool, forAsset identifier: String) async throws {
        guard let asset = await fetchAsset(withIdentifier: identifier) else {
            throw PhotoKitError.assetNotFound(identifier: identifier)
        }

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest(for: asset)
            request.isFavorite = favorite
        }
    }

    // MARK: - Import

    /// Import a photo from a file URL
    /// - Parameters:
    ///   - url: The file URL of the photo to import
    ///   - created: Called with the identifier once the asset exists
    /// - Returns: The local identifier of the imported asset
    func importPhoto(from url: URL, created: ((String) -> Void)?) async throws -> String {
        var localIdentifier: String?

        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false

            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: url, options: options)

            localIdentifier = request.placeholderForCreatedAsset?.localIdentifier
        }

        guard let identifier = localIdentifier else {
            throw PhotoKitError.importFailed(
                path: url,
                reason: "Asset placeholder not created"
            )
        }

        // The asset is in the library from here on, so the caller hears of it now and not
        // after the wait below, during which a helper that dies would leave it unreported.
        created?(identifier)

        // Verify the UUID is queryable with retries
        let maxRetries = 3
        let retryDelay: UInt64 = 100_000_000 // 100ms

        for attempt in 1...maxRetries {
            if await isAssetAccessible(identifier: identifier) {
                return identifier
            }
            if attempt < maxRetries {
                try? await Task.sleep(nanoseconds: retryDelay)
            }
        }

        // Return identifier even if not immediately accessible
        return identifier
    }

    // MARK: - Delete

    /// Delete assets by their local identifiers
    func deleteAssets(identifiers: [String]) async throws -> [String] {
        if identifiers.isEmpty { return [] }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var found: [String] = []
        assets.enumerateObjects { asset, _, _ in
            found.append(asset.localIdentifier)
        }
        // An asset that is already absent is the state the caller asked for. Orphan checks
        // and shared assets make a second delete of the same identifier ordinary.
        guard !found.isEmpty else {
            return []
        }

        do {
            try await perform("deleting photos") {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            return found
        } catch let error as PhotoKitError {
            throw error
        } catch {
            throw PhotoKitError.deleteFailed(
                identifiers: identifiers,
                reason: error.localizedDescription
            )
        }
    }

    // MARK: - Album Operations

    /// Fetch the User Library smart album identifier
    func userLibraryAlbumIdentifier() async -> String? {
        let albums = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum,
            subtype: .smartAlbumUserLibrary,
            options: nil
        )
        return albums.firstObject?.localIdentifier
    }

    /// Add an asset to an album
    func addAsset(identifier: String, toAlbum albumIdentifier: String) async throws {
        guard let asset = await fetchAsset(withIdentifier: identifier) else {
            throw PhotoKitError.assetNotFound(identifier: identifier)
        }

        guard let album = await fetchAlbum(withIdentifier: albumIdentifier) else {
            throw PhotoKitError.albumNotFound(identifier: albumIdentifier)
        }
        // Without this an album that takes no photos looks like a successful add.
        try require(album, .addContent, "adding photos")

        do {
            try await PHPhotoLibrary.shared().performChanges {
                guard let albumChangeRequest = PHAssetCollectionChangeRequest(for: album) else {
                    return
                }
                albumChangeRequest.addAssets(NSArray(object: asset))
            }
        } catch {
            throw PhotoKitError.addToAlbumFailed(
                assetID: identifier,
                albumID: albumIdentifier,
                reason: error.localizedDescription
            )
        }
    }
}
