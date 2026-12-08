import XCTest
@testable import EterHealth

extension XCTestCase {
    /// Travel tests MUST NEVER read or clean the app's Documents archive.
    @MainActor
    func isolatedTravelStore() -> TravelEpisodeStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TravelTest-" + UUID().uuidString)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { fatalError("Cannot create isolated test directory: \(error)") }
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return TravelEpisodeStore(storageURL: directory.appendingPathComponent("travel-episodes.json"))
    }
}

@MainActor
final class TravelPersistenceTests: XCTestCase {
    private func archiveURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TravelPersistence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("travel-episodes.json")
    }

    private func trip(_ title: String = "Test") -> TravelEpisode {
        TravelEpisode(title: title, homeTimeZoneID: "Europe/Madrid", destinationTimeZoneID: "Asia/Tokyo")
    }

    func testFreshArchiveIsWritableAndEverySaveHasReadableVersions() throws {
        let url = try archiveURL()
        let store = TravelEpisodeStore(storageURL: url)
        XCTAssertTrue(store.canWriteArchive)
        XCTAssertTrue(store.save(trip()))
        let first = try Data(contentsOf: url)
        XCTAssertTrue(store.save(trip("Second")))
        let versions = try FileManager.default.contentsOfDirectory(at: VersionedFileArchive.versionsDirectory(beside: url), includingPropertiesForKeys: nil)
        XCTAssertTrue(try versions.contains { try Data(contentsOf: $0) == first })
        XCTAssertEqual(TravelEpisodeStore(storageURL: url).episodes.count, 2)
    }

    func testOneBadRecordCannotEraseTenTripsOrReplaceTheBackup() throws {
        let url = try archiveURL()
        let originals = (0..<10).map { trip("Trip \($0)") }
        var records = try JSONSerialization.jsonObject(with: JSONEncoder().encode(originals)) as! [[String: Any]]
        records[3]["declaredStayPolicy"] = "UNSUPPORTED_VALUE"
        let original = try JSONSerialization.data(withJSONObject: records)
        try original.write(to: url)
        let store = TravelEpisodeStore(storageURL: url)
        XCTAssertEqual(store.episodes.count, 9)
        XCTAssertFalse(store.canWriteArchive)
        XCTAssertNotNil(store.persistenceIssue)
        XCTAssertFalse(store.save(trip("New")))
        XCTAssertFalse(store.delete(id: originals[0].id))
        XCTAssertFalse(store.restore([trip("Restored")]))
        XCTAssertThrowsError(try EterBackupManager.requireReadableTravelArchive(store))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(try VersionedFileArchive.hasVersions(beside: url))
    }

    func testMalformedFileIsNotAnEmptyHistoryAndOriginalBytesSurvive() throws {
        let url = try archiveURL()
        let original = Data("not JSON".utf8)
        try original.write(to: url)
        let store = TravelEpisodeStore(storageURL: url)
        XCTAssertFalse(store.canWriteArchive)
        XCTAssertFalse(store.save(trip()))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testReadFailureBlocksWritesAndRetryCanRecover() throws {
        let url = try archiveURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let store = TravelEpisodeStore(storageURL: url)
        XCTAssertFalse(store.canWriteArchive)
        XCTAssertFalse(store.save(trip()))
        try FileManager.default.removeItem(at: url)
        let original = [trip()]
        try JSONEncoder().encode(original).write(to: url)
        store.reloadFromDisk()
        XCTAssertTrue(store.canWriteArchive)
        XCTAssertNil(store.persistenceIssue)
        XCTAssertEqual(store.episodes, original)
    }

    func testExternalChangesAndWriteFailureDoNotPublishUnsavedTrips() throws {
        let url = try archiveURL()
        let store = TravelEpisodeStore(storageURL: url)
        let external = try JSONEncoder().encode([trip("External")])
        try external.write(to: url)
        XCTAssertFalse(store.save(trip()))
        XCTAssertTrue(store.episodes.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), external)
        store.reloadFromDisk()
        let previous = store.episodes
        // A regular file where a versions directory is required simulates
        // an unwritable destination without relying on process permissions.
        try Data().write(to: VersionedFileArchive.versionsDirectory(beside: url))
        XCTAssertFalse(store.save(trip("Unsaved")))
        XCTAssertEqual(store.episodes, previous)
        XCTAssertEqual(try Data(contentsOf: url), external)
    }

    func testMissingPrimaryWithExistingVersionsIsNotTreatedAsFirstUse() throws {
        let url = try archiveURL()
        let store = TravelEpisodeStore(storageURL: url)
        XCTAssertTrue(store.save(trip()))
        try FileManager.default.removeItem(at: url)
        let reopened = TravelEpisodeStore(storageURL: url)
        XCTAssertFalse(reopened.canWriteArchive)
        XCTAssertFalse(reopened.save(trip()))
    }
}
