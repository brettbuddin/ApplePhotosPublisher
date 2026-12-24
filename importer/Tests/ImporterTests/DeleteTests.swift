import Foundation
import Testing
@testable import lrphotosimporter

/// Tests for ``DeleteCommand/performDelete(photoKit:identifiers:)``.
@Suite("DeleteCommand")
struct DeleteTests {

    @Test func deleteSuccess() async throws {
        let mock = MockPhotoLibrary()
        let cmd = DeleteCommand()
        let output = await cmd.performDelete(
            photoKit: mock,
            identifiers: ["id-1", "id-2"]
        )
        let doc = try XMLDocument(xmlString: output)
        let root = try #require(doc.rootElement())
        #expect(root.elements(forName: "status").first?.stringValue == "success")
        #expect(root.elements(forName: "deletedCount").first?.stringValue == "2")
        #expect(mock.deleteAssetsCalls.count == 1)
        #expect(mock.deleteAssetsCalls.first == ["id-1", "id-2"])
    }

    @Test func countsOnlyPhotosThatWereStillThere() async throws {
        let mock = MockPhotoLibrary()
        mock.existingAssets = ["id-1"]
        let output = await DeleteCommand().performDelete(photoKit: mock, identifiers: ["id-1", "gone"])
        #expect(output.contains("<deletedCount>1</deletedCount>"))
    }

    @Test func readsIdentifiersFromAFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ids-\(UUID())")
        try "a/L0/001\nb/L0/001\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(try IdentifierFile.read(file.path) == ["a/L0/001", "b/L0/001"])
        #expect(try IdentifierFile.read(nil).isEmpty)
        // Read as an empty list, this would empty the album being synced.
        #expect(throws: (any Error).self) { try IdentifierFile.read(file.path + "-missing") }
    }

    @Test func deleteFailure() async throws {
        let mock = MockPhotoLibrary()
        mock.deleteAssetsError = PhotoKitError.deleteFailed(
            identifiers: ["id-1"],
            reason: "not found"
        )
        let cmd = DeleteCommand()
        let output = await cmd.performDelete(
            photoKit: mock,
            identifiers: ["id-1"]
        )
        let doc = try XMLDocument(xmlString: output)
        let root = try #require(doc.rootElement())
        #expect(root.elements(forName: "status").first?.stringValue == "error")
        #expect(root.elements(forName: "errorCode").first?.stringValue == "DELETE_FAILED")
    }
}
