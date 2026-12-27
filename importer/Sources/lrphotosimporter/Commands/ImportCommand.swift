import ArgumentParser
import Foundation

/// A single entry from the batch import manifest file.
///
/// Each entry represents a photo to import, optionally referencing a previously
/// published photo whose album memberships and favorite status should be preserved.
struct ManifestPhoto {
    /// Lightroom's identifier for this photo, echoed back on its result and otherwise opaque
    /// here.
    ///
    /// Paths are not guaranteed to be unique, so they cannot say whose result is whose.
    let id: String?

    /// File system path to the rendered photo to import, empty when nothing was rendered
    /// because ``reuseIdentifier`` names an asset to keep.
    let path: String

    /// Local identifier of the previously published version of this photo, if any.
    ///
    /// When present, the import process will copy album memberships and favorite
    /// status from the previous asset to the newly imported one.
    let previousIdentifier: String?

    /// Local identifier of an existing asset to file into the album instead of importing.
    ///
    /// Set when a photo is merely being added to another collection: its asset is already
    /// current, so Lightroom skipped the render and there is no file to read. Reusing it
    /// avoids replacing an asset that other collections still reference.
    let reuseIdentifier: String?

    init(
        id: String? = nil, path: String,
        previousIdentifier: String? = nil, reuseIdentifier: String? = nil
    ) {
        self.id = id
        self.path = path
        self.previousIdentifier = previousIdentifier
        self.reuseIdentifier = reuseIdentifier
    }
}

/// The album a batch should be filed into, mirroring the published collection.
struct ManifestAlbum {
    /// Identifier recorded by a previous publish, which may be absent or stale.
    let identifier: String?

    /// The collection's name, used as the album title.
    let name: String
}

/// A parsed import manifest.
struct Manifest {
    /// The album to file the batch into, absent when publishing without one.
    let album: ManifestAlbum?

    /// The photos to import or reuse.
    let photos: [ManifestPhoto]
}

/// Command that imports photos into Apple Photos from an XML manifest file.
///
/// Reads a manifest listing photo file paths and optional previous identifiers,
/// then imports each photo into the Photos library. When a previous identifier is
/// provided, album memberships and favorite status are preserved on the new asset.
/// The manifest also carries its target album, so creating the album, importing the batch
/// and setting membership all happen in one helper launch. Results are output as XML to
/// stdout.
struct ImportCommand: AsyncParsableCommand {
    static var configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Import photos into Apple Photos"
    )

    @Option(name: .customLong("manifest"), help: "Path to XML manifest file for batch import")
    var manifestPath: String

    @Option(name: .customLong("journal"), help: "File to list the album and each imported photo in as they are made")
    var journalPath: String?

    /// Entry point that reads the manifest and runs the batch import.
    mutating func run() async {
        await runBatchImport(manifestPath: manifestPath)
    }

    // MARK: - Batch Import

    /// Parses an XML manifest document.
    /// - Parameter doc: The parsed XML document with a `<manifest>` root element.
    /// - Returns: The album target and photos extracted from the manifest.
    /// - Throws: An error if the root element is missing or not named `manifest`.
    func parseManifestXML(_ doc: XMLDocument) throws -> Manifest {
        guard let root = doc.rootElement(), root.name == "manifest" else {
            throw NSError(
                domain: "ImportCommand",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid manifest: missing root element"]
            )
        }

        return Manifest(album: parseAlbum(root), photos: parsePhotos(root))
    }

    /// Reads the optional `<album>` block.
    private func parseAlbum(_ root: XMLElement) -> ManifestAlbum? {
        guard let element = root.elements(forName: "album").first,
              let name = element.elements(forName: "name").first?.stringValue, !name.isEmpty else {
            return nil
        }

        return ManifestAlbum(identifier: nonEmpty(element, "identifier"), name: name)
    }

    private func parsePhotos(_ root: XMLElement) -> [ManifestPhoto] {
        guard let photosElement = root.elements(forName: "photos").first else {
            return []
        }

        var photos: [ManifestPhoto] = []
        for photoElement in photosElement.elements(forName: "photo") {
            let path = nonEmpty(photoElement, "path")
            let reuseIdentifier = nonEmpty(photoElement, "reuseIdentifier")
            // Only a photo keeping its asset can do without a file.
            guard path != nil || reuseIdentifier != nil else { continue }
            photos.append(ManifestPhoto(
                id: nonEmpty(photoElement, "id"),
                path: path ?? "",
                previousIdentifier: nonEmpty(photoElement, "previousIdentifier"),
                reuseIdentifier: reuseIdentifier
            ))
        }
        return photos
    }

    /// The text of a child element, treating empty as absent.
    private func nonEmpty(_ element: XMLElement, _ name: String) -> String? {
        guard let value = element.elements(forName: name).first?.stringValue, !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Reads and parses the manifest file, then performs the batch import.
    /// - Parameter manifestPath: File system path to the XML manifest.
    private func runBatchImport(manifestPath: String) async {
        // Read and parse manifest
        let manifestURL = URL(fileURLWithPath: manifestPath)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            let msg = "Manifest file does not exist: \(manifestPath)"
            print(XMLOutput.batchImportError(code: "MANIFEST_NOT_FOUND", message: msg))
            return
        }

        let manifest: Manifest
        do {
            let data = try Data(contentsOf: manifestURL)
            let doc = try XMLDocument(data: data)
            manifest = try parseManifestXML(doc)
        } catch {
            let msg = "Failed to parse manifest: \(error.localizedDescription)"
            print(XMLOutput.batchImportError(code: "MANIFEST_PARSE_ERROR", message: msg))
            return
        }

        print(await executeBatchImport(
            photoKit: PhotoKitAccessor(), manifest: manifest,
            journal: journalPath.flatMap(ImportJournal.init(path:))))
    }

    /// Execute a batch import with the given manifest and photo library.
    /// Returns the XML result string.
    func executeBatchImport(
        photoKit: any PhotoLibrary,
        manifest: Manifest,
        journal: ImportJournal? = nil
    ) async -> String {
        if manifest.photos.isEmpty && manifest.album == nil {
            return XMLOutput.batchImportResult(results: [], albumUuid: nil)
        }

        // Ensure authorization once for the batch
        do {
            try await photoKit.ensureWriteAccess()
        } catch let error as PhotoKitError {
            let msg = error.errorDescription ?? "Authorization failed"
            return XMLOutput.batchImportError(code: error.code, message: msg)
        } catch {
            return XMLOutput.batchImportError(code: "AUTH_ERROR", message: error.localizedDescription)
        }

        // Resolve the album before importing anything. Creating containers never prompts, so
        // a failure here is genuine, and failing now leaves no half-filed batch behind.
        var album: CollectionRef?
        if let target = manifest.album {
            do {
                let resolved = try await photoKit.ensureAlbum(
                    identifier: target.identifier, name: target.name)
                journal?.recordAlbum(resolved.identifier)
                album = resolved
            } catch let error as PhotoKitError {
                return XMLOutput.batchImportError(
                    code: error.code, message: error.errorDescription ?? "Could not resolve the album")
            } catch {
                return XMLOutput.batchImportError(
                    code: "ALBUM_FAILED", message: error.localizedDescription)
            }
        }

        // Process each photo
        var results: [SingleImportResult] = []
        for photo in manifest.photos {
            // A photo imported after the plugin has stopped waiting is a copy nobody will
            // hear about, so the rest of the batch is left alone.
            if journal?.isAbandoned == true {
                return XMLOutput.batchImportError(
                    code: "BATCH_ABANDONED",
                    message: "The plugin stopped waiting for this batch, so the rest of it was not imported")
            }
            var result = await importSinglePhoto(
                photoKit: photoKit,
                path: photo.path,
                previousIdentifier: photo.previousIdentifier,
                reuseIdentifier: photo.reuseIdentifier,
                journal: journal
            )
            result.id = photo.id
            results.append(result)
        }

        if let album {
            let target = AlbumMembership(uuid: album.identifier, title: manifest.album?.name)
            results = await fileIntoAlbum(photoKit: photoKit, album: target, results: results)
        }

        // Prefer the mirrored album for deep links so "Go to Published Photo" lands in the
        // collection's album rather than the whole library.
        let albumUuid: String?
        if let album {
            albumUuid = album.identifier.uuidPrefix
        } else {
            albumUuid = (await photoKit.userLibraryAlbumIdentifier())?.uuidPrefix
        }
        return XMLOutput.batchImportResult(results: results, albumUuid: albumUuid, album: album)
    }

    /// Adds the batch's assets to the album, skipping any already in it.
    ///
    /// Photos ignores a duplicate add rather than creating a second entry, so this check is
    /// not load-bearing; it keeps the warning noise down and the reconcile path honest.
    ///
    /// - Returns: The results, with this album among a photo's failed ones only if the photo
    ///   is not in it now. Restoring the previous version's albums may have tried it already.
    private func fileIntoAlbum(
        photoKit: any PhotoLibrary, album: AlbumMembership, results: [SingleImportResult]
    ) async -> [SingleImportResult] {
        let present = Set(await photoKit.assetIdentifiers(inAlbum: album.uuid).map(\.uuidPrefix))
        var results = results
        for index in results.indices {
            guard results[index].status == "success",
                  let identifier = results[index].localIdentifier else {
                continue
            }
            results[index].albumsFailed.removeAll { $0.uuid.uuidPrefix == album.uuid.uuidPrefix }
            if present.contains(identifier.uuidPrefix) { continue }
            do {
                try await photoKit.addAsset(identifier: identifier, toAlbum: album.uuid)
            } catch {
                results[index].albumsFailed.append(album)
                let msg = "Warning: Failed to add \(identifier) to the album: "
                    + "\(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(msg.utf8))
            }
        }
        return results
    }

    /// Imports a single photo, optionally preserving metadata from a previous version.
    ///
    /// When `reuseIdentifier` names an asset that still exists, that asset is used as-is and
    /// nothing is imported: the photo is only being added to another collection, so replacing
    /// its asset would orphan the collections already pointing at it.
    ///
    /// Otherwise, if `previousIdentifier` is provided, album memberships and favorite status
    /// are fetched from the previous asset and restored on the newly imported one. Failures
    /// during metadata restoration are reported on the result but do not cause the overall
    /// import to fail.
    ///
    /// - Parameters:
    ///   - photoKit: The photo library to import into.
    ///   - path: File system path to the photo file.
    ///   - previousIdentifier: Optional local identifier of a previously published version.
    ///   - reuseIdentifier: Optional local identifier of an asset to reuse instead of importing.
    ///   - journal: Where to note a new asset as soon as it exists.
    /// - Returns: A ``SingleImportResult`` describing the outcome.
    func importSinglePhoto(
        photoKit: any PhotoLibrary,
        path: String,
        previousIdentifier: String?,
        reuseIdentifier: String? = nil,
        journal: ImportJournal? = nil
    ) async -> SingleImportResult {
        // Check reuse before the file: a skipped render leaves no file to find.
        if let reuseIdentifier, !reuseIdentifier.isEmpty {
            if await photoKit.assetExists(identifier: reuseIdentifier.uuidPrefix) {
                return .success(
                    path: path, localIdentifier: reuseIdentifier,
                    albumsRestored: [], favoriteRestored: false, reused: true
                )
            }
            // The asset was there when the render was skipped on the strength of it. Say so
            // plainly rather than reporting the missing file, which is a consequence.
            if path.isEmpty || !FileManager.default.fileExists(atPath: path) {
                return .error(
                    path: path, code: "REUSE_MISSING",
                    message: "The copy of this photo in Photos has been deleted. "
                        + "Publish again to import a new one."
                )
            }
        }

        let fileURL = URL(fileURLWithPath: path)

        // Validate file exists
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .error(path: path, code: "FILE_NOT_FOUND", message: "File does not exist: \(path)")
        }

        // Fetch album memberships and favorite status from previous photo if provided
        var albumsToRestore: [AlbumMembership] = []
        var wasFavorite = false
        if let previousID = previousIdentifier?.uuidPrefix, !previousID.isEmpty {
            albumsToRestore = await photoKit.fetchAlbumsContaining(assetIdentifier: previousID)
            wasFavorite = await photoKit.isFavorite(assetIdentifier: previousID)
        }

        // Import the photo
        let newIdentifier: String
        do {
            newIdentifier = try await photoKit.importPhoto(from: fileURL, created: journal?.record)
        } catch let error as PhotoKitError {
            return .error(path: path, code: error.code, message: error.errorDescription ?? "Import failed")
        } catch {
            return .error(path: path, code: "IMPORT_FAILED", message: error.localizedDescription)
        }

        let restored = await restore(
            photoKit: photoKit, onto: newIdentifier, albums: albumsToRestore, favorite: wasFavorite)

        var result = SingleImportResult.success(
            path: path,
            localIdentifier: newIdentifier,
            albumsRestored: restored.albums,
            favoriteRestored: restored.favorite
        )
        result.albumsFailed = restored.failedAlbums
        result.favoriteFailed = wasFavorite && !restored.favorite
        return result
    }

    /// Copies favorite status and album memberships onto a freshly imported asset.
    ///
    /// Best effort by design: a photo that imported successfully should not be reported as a
    /// failure because one album could not be restored, so the return value says what stuck
    /// and what did not. The plugin keeps the previous version when anything is missing.
    private func restore(
        photoKit: any PhotoLibrary,
        onto identifier: String,
        albums: [AlbumMembership],
        favorite: Bool
    ) async -> (albums: [AlbumMembership], failedAlbums: [AlbumMembership], favorite: Bool) {
        var favoriteRestored = false
        if favorite {
            do {
                try await photoKit.setFavorite(true, forAsset: identifier)
                favoriteRestored = true
            } catch {
                let msg = "Warning: Failed to restore favorite status: \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(msg.utf8))
            }
        }

        var restoredAlbums: [AlbumMembership] = []
        var failedAlbums: [AlbumMembership] = []
        for album in albums {
            do {
                try await photoKit.addAsset(identifier: identifier, toAlbum: album.uuid)
                restoredAlbums.append(album)
            } catch {
                failedAlbums.append(album)
                let name = album.title ?? album.uuid
                let msg = "Warning: Failed to restore album \(name): \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(msg.utf8))
            }
        }

        return (restoredAlbums, failedAlbums, favoriteRestored)
    }
}
