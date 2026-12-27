import Foundation
import Testing
@testable import lrphotosimporter

/// Tests for ``ImportCommand`` including single photo import and manifest parsing.
@Suite("ImportCommand")
struct ImportTests {

    // MARK: - importSinglePhoto

    @Test func fileNotFound() async {
        let mock = MockPhotoLibrary()
        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: "/nonexistent/photo.jpg",
            previousIdentifier: nil
        )
        #expect(result.status == "error")
        #expect(result.errorCode == "FILE_NOT_FOUND")
        #expect(mock.importPhotoCalls.isEmpty)
    }

    @Test func successfulImportNoPrevious() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id-123"

        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: tmp.path,
            previousIdentifier: nil
        )
        #expect(result.status == "success")
        #expect(result.localIdentifier == "new-id-123")
        #expect(result.albumsRestored.isEmpty)
        #expect(result.favoriteRestored == false)
        #expect(mock.importPhotoCalls.count == 1)
        #expect(mock.fetchAlbumsCalls.isEmpty)
    }

    @Test func importWithPreviousRestoresFavoritesAndAlbums() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"
        mock.isFavoriteReturn = true
        mock.albumsToReturn = [AlbumMembership(uuid: "alb-1", title: "Trip")]

        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: tmp.path,
            previousIdentifier: "prev-id"
        )
        #expect(result.status == "success")
        #expect(result.favoriteRestored == true)
        #expect(result.albumsRestored.count == 1)
        #expect(result.albumsRestored.first?.uuid == "alb-1")
        #expect(mock.setFavoriteCalls.count == 1)
        #expect(mock.addAssetCalls.count == 1)
        #expect(mock.addAssetCalls.first?.0 == "new-id")
        #expect(mock.addAssetCalls.first?.1 == "alb-1")
    }

    @Test func previousIdentifierSuffixIsStripped() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id/L0/001"
        mock.isFavoriteReturn = true
        mock.albumsToReturn = [AlbumMembership(uuid: "alb-1", title: "Trip")]

        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: tmp.path,
            previousIdentifier: "prev-id/L0/001"
        )
        #expect(result.status == "success")
        // PhotoKit lookups should receive the stripped UUID
        #expect(mock.fetchAlbumsCalls == ["prev-id"])
        #expect(mock.isFavoriteCalls == ["prev-id"])
        // The full identifier should still be returned to Lightroom
        #expect(result.localIdentifier == "new-id/L0/001")
    }

    @Test func favoriteRestoreFailureStillSucceeds() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"
        mock.isFavoriteReturn = true
        mock.setFavoriteError = NSError(domain: "test", code: 1)

        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: tmp.path,
            previousIdentifier: "prev-id"
        )
        #expect(result.status == "success")
        #expect(result.favoriteRestored == false)
        #expect(result.favoriteFailed)
    }

    @Test func albumRestoreFailureStillSucceeds() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"
        mock.albumsToReturn = [AlbumMembership(uuid: "alb-1", title: "Trip")]
        mock.addAssetError = NSError(domain: "test", code: 1)

        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: tmp.path,
            previousIdentifier: "prev-id"
        )
        #expect(result.status == "success")
        #expect(result.albumsRestored.isEmpty)
        #expect(result.albumsFailed.map(\.uuid) == ["alb-1"])
        #expect(!result.favoriteFailed)
    }

    @Test func journalsEachImportButNotReuse() async throws {
        let directory = FileManager.default.temporaryDirectory
        let tmp = directory.appendingPathComponent("test-\(UUID()).jpg")
        let log = directory.appendingPathComponent("journal-\(UUID())")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: log)
        }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id/L0/001"
        let manifest = Manifest(album: nil, photos: [
            ManifestPhoto(id: "1", path: tmp.path),
            ManifestPhoto(id: "2", path: "", reuseIdentifier: "kept-id")
        ])
        _ = await ImportCommand().executeBatchImport(
            photoKit: mock, manifest: manifest, journal: ImportJournal(path: log.path))
        #expect(try IdentifierFile.read(log.path) == ["new-id/L0/001"])
    }

    /// The album comes first, before anything that could stop the batch. Without it the plugin
    /// never learns which album a failed batch made, and the next publish makes another.
    @Test(arguments: [nil, "recorded/L0/040"])
    func journalsTheAlbumBeforeTheImports(recorded: String?) async throws {
        let directory = FileManager.default.temporaryDirectory
        let tmp = directory.appendingPathComponent("test-\(UUID()).jpg")
        let log = directory.appendingPathComponent("journal-\(UUID())")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: log)
        }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id/L0/001"
        if let recorded { mock.collectionTitles[recorded] = "Trip" }
        let manifest = Manifest(
            album: ManifestAlbum(identifier: recorded, name: "Trip"),
            photos: [ManifestPhoto(id: "1", path: tmp.path)])
        let xml = await ImportCommand().executeBatchImport(
            photoKit: mock, manifest: manifest, journal: ImportJournal(path: log.path))
        let album = try #require(try XMLDocument(xmlString: xml)
            .nodes(forXPath: "/batchImportResult/album/identifier").first?.stringValue)
        #expect(recorded == nil || album == recorded)
        #expect(try IdentifierFile.read(log.path) == ["album \(album)", "new-id/L0/001"])
    }

    /// An asset is journaled the moment it exists. Left until the import returned, it would
    /// go unlisted if the helper died while waiting for Photos to make it queryable.
    @Test func journalsAnAssetBeforeTheImportReturns() async throws {
        let directory = FileManager.default.temporaryDirectory
        let tmp = directory.appendingPathComponent("test-\(UUID()).jpg")
        let log = directory.appendingPathComponent("journal-\(UUID())")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: log)
        }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id/L0/001"
        var journaled: [String] = []
        mock.afterCreated = { journaled = (try? IdentifierFile.read(log.path)) ?? [] }
        _ = await ImportCommand().importSinglePhoto(
            photoKit: mock, path: tmp.path, previousIdentifier: nil,
            journal: ImportJournal(path: log.path))
        #expect(journaled == ["new-id/L0/001"])
    }

    /// The plugin takes the journal away when it stops waiting for a batch, which it can do
    /// while the helper is still running. Whatever the helper imported after that would be a
    /// copy nobody hears about.
    @Test func stopsImportingOnceThePluginHasTakenTheJournal() async throws {
        let directory = FileManager.default.temporaryDirectory
        let tmp = directory.appendingPathComponent("test-\(UUID()).jpg")
        let log = directory.appendingPathComponent("journal-\(UUID())")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: log)
        }

        let mock = MockPhotoLibrary()
        mock.afterCreated = { try? FileManager.default.removeItem(at: log) }
        let manifest = Manifest(album: nil, photos: [
            ManifestPhoto(id: "1", path: tmp.path),
            ManifestPhoto(id: "2", path: tmp.path),
            ManifestPhoto(id: "3", path: tmp.path)
        ])
        let xml = await ImportCommand().executeBatchImport(
            photoKit: mock, manifest: manifest, journal: ImportJournal(path: log.path))
        #expect(mock.importPhotoCalls.count == 1)
        #expect(xml.contains("BATCH_ABANDONED"))
    }

    /// A journal that cannot be made does not stop the import.
    @Test func importsWithoutAJournalThatCannotBeMade() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let journal = ImportJournal(path: "/nonexistent-\(UUID())/journal")
        #expect(journal == nil)
        let result = await ImportCommand().importSinglePhoto(
            photoKit: MockPhotoLibrary(), path: tmp.path, previousIdentifier: nil, journal: journal)
        #expect(result.status == "success")
    }

    @Test func batchReportsEachAlbumThatRefusedThePhotoOnce() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"
        mock.collectionTitles = ["target": "Target"]
        mock.albumsToReturn = [
            AlbumMembership(uuid: "target", title: "Target"),
            AlbumMembership(uuid: "alb-1", title: "Trip")
        ]
        mock.addAssetError = NSError(domain: "test", code: 1)

        let manifest = Manifest(
            album: ManifestAlbum(identifier: "target", name: "Target"),
            photos: [ManifestPhoto(id: "1", path: tmp.path, previousIdentifier: "prev-id")])
        let xml = await ImportCommand().executeBatchImport(photoKit: mock, manifest: manifest)

        let doc = try XMLDocument(data: Data(xml.utf8))
        let failed = try doc.nodes(forXPath: "//albumsFailed/album/identifier").compactMap(\.stringValue)
        #expect(failed == ["alb-1", "target"])
        #expect(!xml.contains("favoriteFailed"))
    }

    @Test func importFailure() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoError = PhotoKitError.importFailed(
            path: tmp,
            reason: "disk full"
        )

        let cmd = ImportCommand()
        let result = await cmd.importSinglePhoto(
            photoKit: mock,
            path: tmp.path,
            previousIdentifier: nil
        )
        #expect(result.status == "error")
        #expect(result.errorCode == "IMPORT_FAILED")
    }
    // MARK: - parseManifestXML

    @Test func parseValidManifest() throws {
        let xml = """
        <manifest>
          <photos>
            <photo>
              <path>/tmp/a.jpg</path>
              <previousIdentifier>prev-1</previousIdentifier>
            </photo>
            <photo>
              <path>/tmp/b.jpg</path>
            </photo>
          </photos>
        </manifest>
        """
        let doc = try XMLDocument(xmlString: xml)
        let cmd = ImportCommand()
        let manifest = try cmd.parseManifestXML(doc)
        #expect(manifest.photos.count == 2)
        #expect(manifest.photos[0].path == "/tmp/a.jpg")
        #expect(manifest.photos[0].previousIdentifier == "prev-1")
        #expect(manifest.photos[1].path == "/tmp/b.jpg")
        #expect(manifest.photos[1].previousIdentifier == nil)
        #expect(manifest.album == nil)
    }

    @Test func parseEmptyManifest() throws {
        let xml = "<manifest><photos></photos></manifest>"
        let doc = try XMLDocument(xmlString: xml)
        let cmd = ImportCommand()
        #expect(try cmd.parseManifestXML(doc).photos.isEmpty)
    }

    @Test func parseManifestNoPhotosElement() throws {
        let xml = "<manifest></manifest>"
        let doc = try XMLDocument(xmlString: xml)
        let cmd = ImportCommand()
        #expect(try cmd.parseManifestXML(doc).photos.isEmpty)
    }

    @Test func parseInvalidManifestRoot() throws {
        let xml = "<notmanifest></notmanifest>"
        let doc = try XMLDocument(xmlString: xml)
        let cmd = ImportCommand()
        #expect(throws: Error.self) {
            try cmd.parseManifestXML(doc)
        }
    }
}
