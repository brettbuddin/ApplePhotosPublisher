import Foundation
import Testing
@testable import lrphotosimporter

/// Tests for the batch import workflow in ``ImportCommand/executeBatchImport(photoKit:manifest:)``.
@Suite("BatchImport")
struct BatchImportTests {

    /// Parses an XML result string and returns the root element.
    private func parseResult(_ xml: String) throws -> XMLElement {
        let doc = try XMLDocument(xmlString: xml)
        return try #require(doc.rootElement())
    }

    @Test func emptyPhotos() async throws {
        let mock = MockPhotoLibrary()
        let cmd = ImportCommand()
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: []))
        let root = try parseResult(xml)
        #expect(root.name == "batchImportResult")
        #expect(root.elements(forName: "status").first?.stringValue == "success")
        let results = try #require(root.elements(forName: "results").first)
        #expect(results.elements(forName: "result").isEmpty)
        #expect(!mock.ensureWriteAccessCalled)
    }

    @Test func authFailurePhotoKitError() async throws {
        let mock = MockPhotoLibrary()
        mock.ensureWriteAccessError = PhotoKitError.writeAuthorizationDenied

        let cmd = ImportCommand()
        let photos = [ManifestPhoto(path: "/tmp/a.jpg", previousIdentifier: nil)]
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let root = try parseResult(xml)
        #expect(root.elements(forName: "status").first?.stringValue == "error")
        #expect(root.elements(forName: "errorCode").first?.stringValue == "WRITE_AUTH_DENIED")
        #expect(mock.importPhotoCalls.isEmpty)
    }

    @Test func authFailureLimitedAccess() async throws {
        let mock = MockPhotoLibrary()
        mock.ensureWriteAccessError = PhotoKitError.writeAuthorizationLimited

        let cmd = ImportCommand()
        let photos = [ManifestPhoto(path: "/tmp/a.jpg", previousIdentifier: nil)]
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let root = try parseResult(xml)
        #expect(root.elements(forName: "status").first?.stringValue == "error")
        #expect(root.elements(forName: "errorCode").first?.stringValue == "WRITE_AUTH_LIMITED")
        let message = try #require(root.elements(forName: "errorMessage").first?.stringValue)
        #expect(message.contains("Full Access"))
        #expect(mock.importPhotoCalls.isEmpty)
    }

    @Test func authFailureGenericError() async throws {
        let mock = MockPhotoLibrary()
        mock.ensureWriteAccessError = NSError(domain: "test", code: 42, userInfo: [
            NSLocalizedDescriptionKey: "something went wrong"
        ])

        let cmd = ImportCommand()
        let photos = [ManifestPhoto(path: "/tmp/a.jpg", previousIdentifier: nil)]
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let root = try parseResult(xml)
        #expect(root.elements(forName: "status").first?.stringValue == "error")
        #expect(root.elements(forName: "errorCode").first?.stringValue == "AUTH_ERROR")
        #expect(mock.importPhotoCalls.isEmpty)
    }

    @Test func multiplePhotos() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let file1 = tmpDir.appendingPathComponent("batch-\(UUID()).jpg")
        let file2 = tmpDir.appendingPathComponent("batch-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: file1)
        try Data([0xFF, 0xD8]).write(to: file2)
        defer {
            try? FileManager.default.removeItem(at: file1)
            try? FileManager.default.removeItem(at: file2)
        }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"

        let cmd = ImportCommand()
        let photos = [
            ManifestPhoto(path: file1.path, previousIdentifier: nil),
            ManifestPhoto(path: file2.path, previousIdentifier: nil)
        ]
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let root = try parseResult(xml)
        #expect(root.elements(forName: "status").first?.stringValue == "success")
        let results = try #require(root.elements(forName: "results").first)
        let resultElements = results.elements(forName: "result")
        #expect(resultElements.count == 2)
        #expect(resultElements[0].attribute(forName: "path")?.stringValue == file1.path)
        #expect(resultElements[1].attribute(forName: "path")?.stringValue == file2.path)
        #expect(mock.ensureWriteAccessCalled)
        #expect(mock.importPhotoCalls.count == 2)
    }

    @Test func mixOfSuccessAndFailure() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"

        let cmd = ImportCommand()
        let photos = [
            ManifestPhoto(path: tmp.path, previousIdentifier: nil),
            ManifestPhoto(path: "/nonexistent/missing.jpg", previousIdentifier: nil)
        ]
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let root = try parseResult(xml)
        #expect(root.elements(forName: "status").first?.stringValue == "success")
        let results = try #require(root.elements(forName: "results").first)
        let resultElements = results.elements(forName: "result")
        #expect(resultElements.count == 2)
        #expect(resultElements[0].elements(forName: "status").first?.stringValue == "success")
        #expect(resultElements[1].elements(forName: "status").first?.stringValue == "error")
        #expect(resultElements[1].elements(forName: "errorCode").first?.stringValue == "FILE_NOT_FOUND")
    }

    @Test func withPreviousIdentifiers() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID()).jpg")
        try Data([0xFF, 0xD8]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mock = MockPhotoLibrary()
        mock.importPhotoReturn = "new-id"
        mock.isFavoriteReturn = true
        mock.albumsToReturn = [AlbumMembership(uuid: "alb-1", title: "Vacation")]

        let cmd = ImportCommand()
        let photos = [ManifestPhoto(path: tmp.path, previousIdentifier: "prev-id")]
        let xml = await cmd.executeBatchImport(photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let root = try parseResult(xml)
        let results = try #require(root.elements(forName: "results").first)
        let resultElements = results.elements(forName: "result")
        #expect(resultElements.count == 1)
        #expect(resultElements[0].elements(forName: "status").first?.stringValue == "success")
        #expect(resultElements[0].elements(forName: "localIdentifier").first?.stringValue == "new-id")
        #expect(resultElements[0].elements(forName: "favoriteRestored").first?.stringValue == "true")
        let albumsRestored = try #require(resultElements[0].elements(forName: "albumsRestored").first)
        let albums = albumsRestored.elements(forName: "album")
        #expect(albums.count == 1)
        #expect(albums[0].elements(forName: "identifier").first?.stringValue == "alb-1")
    }

    /// Two photos can arrive with one path, so each result has to carry its photo's own id.
    @Test func resultsCarryTheManifestId() async throws {
        let mock = MockPhotoLibrary()
        mock.existingAssets = ["live-1", "live-2"]

        let photos = [
            ManifestPhoto(id: "1", path: "/tmp/same.jpg", reuseIdentifier: "live-1"),
            ManifestPhoto(id: "2", path: "/tmp/same.jpg", reuseIdentifier: "live-2")
        ]
        let xml = await ImportCommand().executeBatchImport(
            photoKit: mock, manifest: Manifest(album: nil, photos: photos))
        let results = try #require(try parseResult(xml).elements(forName: "results").first)
        let resultElements = results.elements(forName: "result")
        #expect(resultElements.map { $0.attribute(forName: "id")?.stringValue } == ["1", "2"])
        #expect(resultElements.map { $0.elements(forName: "localIdentifier").first?.stringValue }
            == ["live-1", "live-2"])
    }

    /// A reused photo has no file, so it comes without a path. Anything else without one is
    /// not a photo we can do anything with.
    @Test func parsesIdsAndReusedPhotosWithoutAPath() async throws {
        let xml = """
        <manifest><photos>
          <photo><id>1</id><reuseIdentifier>gone</reuseIdentifier></photo>
          <photo><id>2</id><path>/tmp/a.jpg</path></photo>
          <photo><id>3</id></photo>
        </photos></manifest>
        """
        let manifest = try ImportCommand().parseManifestXML(try XMLDocument(xmlString: xml))
        #expect(manifest.photos.map(\.id) == ["1", "2"])
        #expect(manifest.photos.map(\.path) == ["", "/tmp/a.jpg"])

        let mock = MockPhotoLibrary()
        mock.existingAssets = []
        let result = await ImportCommand().importSinglePhoto(
            photoKit: mock, path: "", previousIdentifier: nil, reuseIdentifier: "gone")
        #expect(result.errorCode == "REUSE_MISSING")
        #expect(mock.importPhotoCalls.isEmpty)
    }
}
