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

    /// An asset Photos does not have is not an error, but the plugin has to be told: it may
    /// be in another library, and must then not be taken for deleted.
    @Test func deleteNamesWhatPhotosDidNotHave() async throws {
        let mock = MockPhotoLibrary()
        mock.existingAssets = ["id-1"]
        let output = await DeleteCommand().performDelete(
            photoKit: mock,
            identifiers: ["id-1/L0/001", "id-2/L0/001", "id-3/L0/001"]
        )
        let doc = try XMLDocument(xmlString: output)
        let root = try #require(doc.rootElement())
        #expect(root.elements(forName: "status").first?.stringValue == "success")
        #expect(root.elements(forName: "deletedCount").first?.stringValue == "1")
        let missing = try doc.nodes(forXPath: "/deleteResult/missing/identifier")
            .compactMap(\.stringValue)
        #expect(missing == ["id-2/L0/001", "id-3/L0/001"])
        // Still asked for all of them: which exist is Photos' answer to give.
        #expect(mock.deleteAssetsCalls.first == ["id-1/L0/001", "id-2/L0/001", "id-3/L0/001"])
    }

    /// With nothing missing there is nothing to name.
    @Test func deleteOfPresentAssetsNamesNothingMissing() async throws {
        let output = await DeleteCommand().performDelete(
            photoKit: MockPhotoLibrary(), identifiers: ["id-1"])
        #expect(!output.contains("missing"))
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
