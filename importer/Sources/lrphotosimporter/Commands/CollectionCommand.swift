import ArgumentParser
import Foundation

/// Shared plumbing for the album and folder subcommands.
///
/// Each of these comes from a single action in Lightroom's Publish Services panel, so one
/// helper launch per operation is acceptable. Batch work belongs in the import manifest,
/// which carries its album with it to stay inside one launch.
enum CollectionRunner {

    /// Ensures write access, runs `body`, and prints its result as XML.
    ///
    /// Authorization failures and PhotoKit errors both reach the plugin as a `<collectionResult>`
    /// carrying the error code, which is how the plugin tells a cancelled dialog from a fault.
    static func run(
        _ body: (any PhotoLibrary) async throws -> CollectionRef?
    ) async -> String {
        await respond { XMLOutput.collectionSuccess(collection: try await body($0)) }
    }

    /// As ``run(_:)``, for a command that has more to say than which container it resolved.
    static func respond(_ body: (any PhotoLibrary) async throws -> String) async -> String {
        let photoKit = PhotoKitAccessor()
        do {
            try await photoKit.ensureWriteAccess()
        } catch let error as PhotoKitError {
            return XMLOutput.collectionError(
                code: error.code, message: error.errorDescription ?? "Authorization failed")
        } catch {
            return XMLOutput.collectionError(code: "AUTH_ERROR", message: error.localizedDescription)
        }

        do {
            return try await body(photoKit)
        } catch let error as PhotoKitError {
            return XMLOutput.collectionError(
                code: error.code, message: error.errorDescription ?? "Operation failed")
        } catch {
            return XMLOutput.collectionError(
                code: "COLLECTION_FAILED", message: error.localizedDescription)
        }
    }
}

/// Setting an album's contents to exactly what Lightroom says it should hold.
///
/// Apart from the command plumbing so it can be tested directly: this is the one operation
/// here that is partway through something after its first write, and what it does with a
/// photo Photos no longer has is the whole question.
enum AlbumSync {

    /// Removes what the album should not hold, then adds what it is missing.
    ///
    /// A photo Lightroom still claims but Photos no longer has is skipped and handed back.
    /// Failing instead would abandon the rest of the album having already taken the surplus
    /// out, which leaves it further from what was asked for than when it started.
    ///
    /// - Returns: The assets Photos does not have, as they were given.
    @discardableResult
    static func apply(
        photoKit: any PhotoLibrary, identifier: String, assets: [String]
    ) async throws -> [String] {
        // An absent album reads as an empty one, which would pass for success when there is
        // nothing to add to it.
        guard await photoKit.albumExists(identifier: identifier) else {
            throw PhotoKitError.albumNotFound(identifier: identifier)
        }

        let wanted = Set(assets.map(\.uuidPrefix))
        let present = await photoKit.assetIdentifiers(inAlbum: identifier)
        let presentPrefixes = Set(present.map(\.uuidPrefix))

        let surplus = present.filter { !wanted.contains($0.uuidPrefix) }
        if !surplus.isEmpty {
            try await photoKit.removeAssets(identifiers: surplus, fromAlbum: identifier)
        }

        var missing: [String] = []
        for asset in assets where !presentPrefixes.contains(asset.uuidPrefix) {
            do {
                try await photoKit.addAsset(identifier: asset, toAlbum: identifier)
            } catch PhotoKitError.assetNotFound {
                missing.append(asset)
            }
        }
        return missing
    }
}

/// Telling the library Lightroom has been publishing to from some other one.
///
/// Apart from the command plumbing so it can be tested directly.
enum LibraryRecognition {

    /// Throws unless Photos holds at least half of these photos.
    ///
    /// Identifiers only mean something in the library that issued them, so a library holding
    /// few of them is probably not the one they came from. Half, not any: a single publish
    /// made while Photos was on another library leaves a photo there, and that must not pass
    /// for the whole catalog. Albums are no evidence either way, since they are what gets
    /// deleted in the right library and made again in the wrong one.
    ///
    /// With nothing to look for there is nothing to conclude, which passes.
    static func check(photoKit: any PhotoLibrary, assets: [String]) async throws {
        var found = 0
        for (checked, asset) in assets.enumerated() {
            if await photoKit.assetExists(identifier: asset.uuidPrefix) {
                found += 1
            }
            // Stop as soon as the rest cannot change the answer.
            if found * 2 >= assets.count { return }
            if (checked + 1 - found) * 2 > assets.count { break }
        }
        if !assets.isEmpty {
            throw PhotoKitError.libraryNotRecognized
        }
    }
}

/// Checks that Photos is on the library Lightroom has been publishing to.
///
/// Run with a sample of the photos the catalog has recorded, before anything that would take a
/// photo or an album Photos does not have for one that was deleted. Changes nothing itself.
struct RecognizeCommand: AsyncParsableCommand {
    static var configuration = CommandConfiguration(
        commandName: "recognize",
        abstract: "Check that Photos holds most of a sample of published photos")

    @Argument(help: "Local identifiers of photos recorded by a publish")
    var assets: [String] = []

    mutating func run() async {
        let assets = self.assets
        print(await CollectionRunner.run { photoKit in
            try await LibraryRecognition.check(photoKit: photoKit, assets: assets)
            return nil
        })
    }
}

/// Manages the Photos album that mirrors a Lightroom published collection.
struct AlbumCommand: AsyncParsableCommand {
    static var configuration = CommandConfiguration(
        commandName: "album",
        abstract: "Manage the Photos album for a published collection",
        subcommands: [Ensure.self, Rename.self, Delete.self, Remove.self, Sync.self]
    )

    /// Resolves the album for a collection, creating it when the recorded identifier is
    /// missing or no longer points at anything.
    struct Ensure: AsyncParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "ensure", abstract: "Find or create the album for a collection")

        @Option(name: .customLong("name"), help: "The collection's name, used as the album title")
        var name: String

        @Option(name: .customLong("identifier"), help: "Album identifier recorded by a previous publish")
        var identifier: String?

        mutating func run() async {
            let (name, identifier) = (self.name, self.identifier)
            print(await CollectionRunner.run { photoKit in
                try await photoKit.ensureAlbum(identifier: identifier, name: name)
            })
        }
    }

    struct Rename: AsyncParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "rename", abstract: "Rename an album")

        @Option(name: .customLong("identifier"), help: "Album identifier")
        var identifier: String

        @Option(name: .customLong("name"), help: "New album title")
        var name: String

        mutating func run() async {
            let (name, identifier) = (self.name, self.identifier)
            print(await CollectionRunner.run { photoKit in
                try await photoKit.renameAlbum(identifier: identifier, to: name)
                return nil
            })
        }
    }

    /// Deletes the album and leaves its photos in the library.
    ///
    /// This raises the macOS confirmation dialog. A refusal comes back as `USER_CANCELLED`.
    struct Delete: AsyncParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "delete", abstract: "Delete an album, keeping its photos")

        @Option(name: .customLong("identifier"), help: "Album identifier")
        var identifier: String

        mutating func run() async {
            let identifier = self.identifier
            print(await CollectionRunner.run { photoKit in
                try await photoKit.deleteAlbum(identifier: identifier)
                return nil
            })
        }
    }

    /// Takes photos out of an album without deleting them, which is silent.
    struct Remove: AsyncParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "remove", abstract: "Remove photos from an album, keeping them in the library")

        @Option(name: .customLong("identifier"), help: "Album identifier")
        var identifier: String

        @Argument(help: "Local identifiers of the photos to remove")
        var assets: [String] = []

        @Option(name: .customLong("assets-from"), help: "File listing more local identifiers, one per line")
        var assetsFile: String?

        mutating func run() async {
            let (identifier, assets, assetsFile) = (self.identifier, self.assets, self.assetsFile)
            print(await CollectionRunner.run { photoKit in
                try await photoKit.removeAssets(
                    identifiers: assets + IdentifierFile.read(assetsFile), fromAlbum: identifier)
                return nil
            })
        }
    }

    /// Sets an album's membership to exactly the listed assets.
    ///
    /// This is the reconcile path. Lightroom only reports what changed, so an album created
    /// for a collection that already had published photos starts out missing all of them, and
    /// membership drifts whenever the album is edited in Photos.
    struct Sync: AsyncParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "sync", abstract: "Set an album's photos to exactly the given set")

        @Option(name: .customLong("identifier"), help: "Album identifier")
        var identifier: String

        @Argument(help: "Local identifiers the album should contain")
        var assets: [String] = []

        @Option(name: .customLong("assets-from"), help: "File listing more local identifiers, one per line")
        var assetsFile: String?

        mutating func run() async {
            let (identifier, assets, assetsFile) = (self.identifier, self.assets, self.assetsFile)
            print(await CollectionRunner.respond { photoKit in
                XMLOutput.collectionSuccess(missing: try await AlbumSync.apply(
                    photoKit: photoKit, identifier: identifier,
                    assets: assets + IdentifierFile.read(assetsFile)))
            })
        }
    }
}
