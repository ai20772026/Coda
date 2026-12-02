import Foundation
import os

struct SyncedBilibiliLogin: Codable, Equatable {
    let accountID: Int64
    let nickname: String
    /// Kept in the user's selected private sync repository; import verifies it with Bilibili.
    let cookie: String

    func validate() throws {
        let names = Set(cookie.split(separator: ";").compactMap { pair -> String? in
            guard let separator = pair.firstIndex(of: "=") else { return nil }
            return String(pair[..<separator]).trimmingCharacters(in: .whitespaces)
        })
        guard accountID > 0, !nickname.isEmpty,
              ["SESSDATA", "bili_jct", "DedeUserID"].allSatisfy(names.contains) else {
            throw SyncError.invalidRecord
        }
    }

    private static let log = Logger(subsystem: "wow.caicai.coda", category: "bilibili-login-sync")

    static func availableAccounts(
        in records: [SyncRecord<Self>], excluding deviceID: UUID
    ) -> [SyncRecord<Self>] {
        let latestPerDevice = Dictionary(grouping: records, by: \.id).values.compactMap {
            $0.max { $0.revision < $1.revision }
        }.filter { record in
            guard record.id != deviceID, let login = record.payload else { return false }
            do {
                try login.validate()
                return true
            } catch {
                log.error("Rejected Bilibili login record for device \(record.id.uuidString, privacy: .public)")
                return false
            }
        }
        return Dictionary(grouping: latestPerDevice, by: { $0.payload?.accountID }).values.compactMap {
            $0.max { $0.revision < $1.revision }
        }.sorted { $0.revision > $1.revision }
    }
}

@MainActor
final class BilibiliLoginSync {
    private var cachedRecords: [SyncRecord<SyncedBilibiliLogin>] = []
    private var hasPublishedLogin = false

    func resetConnection() {
        cachedRecords = []
        hasPublishedLogin = false
    }

    func read(repository: SyncRepository, connectionID: UUID, clock: SyncRevisionClock) async throws {
        #if os(iOS)
        try Task.checkCancellation()
        let records = try await repository.read(.bilibiliLogin, as: SyncedBilibiliLogin.self,
                                                connectionID: connectionID)
        try Task.checkCancellation()
        cachedRecords = records
        for record in records { clock.observe(record.revision.counter) }
        hasPublishedLogin = records.lazy
            .filter { $0.id == clock.deviceID }
            .max { $0.revision < $1.revision }?.payload != nil
        #else
        resetConnection()
        #endif
    }

    func publish(
        repository: SyncRepository, connectionID: UUID, clock: SyncRevisionClock
    ) async throws -> [SyncRecord<SyncedBilibiliLogin>] {
        try Task.checkCancellation()
        #if os(iOS)
        let currentLogin: SyncedBilibiliLogin?
        if let verified = try await BilibiliIOSAPI.shared.verifiedLogin() {
            currentLogin = SyncedBilibiliLogin(accountID: verified.accountID,
                                               nickname: verified.nickname, cookie: verified.cookie)
            try currentLogin?.validate()
        } else {
            currentLogin = nil
        }
        let previous = cachedRecords.lazy
            .filter { $0.id == clock.deviceID }
            .max { $0.revision < $1.revision }
        if previous?.payload != currentLogin || (currentLogin == nil && hasPublishedLogin) {
            let record = try clock.makeRecord(currentLogin)
            try await repository.write(record, domain: .bilibiliLogin, connectionID: connectionID)
            try Task.checkCancellation()
            cachedRecords.removeAll { $0.id == clock.deviceID }
            cachedRecords.append(record)
            hasPublishedLogin = currentLogin != nil
        }
        clock.persistCounter()
        return SyncedBilibiliLogin.availableAccounts(in: cachedRecords, excluding: clock.deviceID)
        #else
        return SyncedBilibiliLogin.availableAccounts(in: cachedRecords, excluding: clock.deviceID)
        #endif
    }

    func importLogin(_ record: SyncRecord<SyncedBilibiliLogin>) async throws {
        guard let login = record.payload else { throw SyncError.invalidRecord }
        try login.validate()
        #if os(iOS)
        try await BilibiliIOSAPI.shared.importLogin(cookie: login.cookie, expectedAccountID: login.accountID)
        #else
        throw SyncError.unavailable
        #endif
    }
}
