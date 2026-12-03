#if os(iOS)
import Testing
@testable import CodaCore

@Suite("Bilibili favorite response")
@MainActor
struct BilibiliFavoriteParsingTests {
    @Test func emptyFolderMapMeansNotFavorited() throws {
        #expect(try BilibiliIOSAPI.favoriteState(from: [String: Int](), folderID: 42) == false)
        #expect(try BilibiliIOSAPI.favoriteState(from: ["7": 1], folderID: 42) == false)
    }

    @Test func parsesFolderStateMapAndRecordList() throws {
        #expect(try BilibiliIOSAPI.favoriteState(from: ["42": 1], folderID: 42))
        #expect(try BilibiliIOSAPI.favoriteState(from: ["42": 0], folderID: 42) == false)

        let response: [String: Any] = [
            "list": [["fid": 42, "fav_state": 1]],
        ]
        #expect(try BilibiliIOSAPI.favoriteState(from: response, folderID: 42))
    }
}
#endif
