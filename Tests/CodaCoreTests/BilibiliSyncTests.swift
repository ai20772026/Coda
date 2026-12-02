import Foundation
import Testing
@testable import CodaCore

@Suite("Bilibili session sync")
struct BilibiliSyncTests {
    private let cookie = "SESSDATA=test-session; bili_jct=test-csrf; DedeUserID=42"

    @Test func validatesCookieAndAccountShape() throws {
        try SyncedBilibiliLogin(accountID: 42, nickname: "Fixture", cookie: cookie).validate()
        #expect(throws: (any Error).self) {
            try SyncedBilibiliLogin(accountID: 0, nickname: "Fixture", cookie: cookie).validate()
        }
        #expect(throws: (any Error).self) {
            try SyncedBilibiliLogin(accountID: 42, nickname: "Fixture", cookie: "SESSDATA=only").validate()
        }
    }

    @Test func resolvesLatestDeviceRecordBeforeOfferingAccounts() {
        let currentDevice = UUID()
        let firstDevice = UUID()
        let secondDevice = UUID()
        let login = SyncedBilibiliLogin(accountID: 42, nickname: "Fixture", cookie: cookie)
        let records = [
            SyncRecord(revision: .init(counter: 1, deviceID: firstDevice), deviceName: "First", payload: login),
            SyncRecord(revision: .init(counter: 2, deviceID: secondDevice), deviceName: "Second", payload: login),
            SyncRecord<SyncedBilibiliLogin>(revision: .init(counter: 3, deviceID: firstDevice),
                                            deviceName: "First", payload: nil),
        ]

        let offers = SyncedBilibiliLogin.availableAccounts(in: records, excluding: currentDevice)
        #expect(offers.count == 1)
        #expect(offers.first?.id == secondDevice)
        #expect(offers.first?.payload?.accountID == 42)
    }

    @Test func repositoryRoundTripsTheBilibiliLoginDomain() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-bilibili-sync-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = SyncRepository()
        let connectionID = UUID()
        let deviceID = UUID()
        _ = try await repository.connect(to: root, connectionID: connectionID)
        let record = SyncRecord(
            revision: .init(counter: 1, deviceID: deviceID),
            deviceName: "Fixture",
            payload: SyncedBilibiliLogin(accountID: 42, nickname: "Fixture", cookie: cookie)
        )

        try await repository.write(record, domain: .bilibiliLogin, connectionID: connectionID)
        let read = try await repository.read(.bilibiliLogin, as: SyncedBilibiliLogin.self,
                                             connectionID: connectionID)
        #expect(read.count == 1)
        #expect(read.first?.payload == record.payload)
        await repository.disconnect(connectionID: connectionID)
    }
}
