import MusicCore
import XCTest

final class TrackSharePayloadTests: XCTestCase {
    func testBuildsQQSongURLAndPrioritizesPreferredConfirmedBinding() throws {
        let sources = [
            SourceConnection(id: "other", ownerID: "u", name: "Other", kind: "nas", baseURL: "local:", enabled: true, state: "active"),
            SourceConnection(id: "qq", ownerID: "u", name: "QQ", kind: "qq", baseURL: "local:", enabled: true, state: "active"),
        ]
        let track = LibraryTrack(
            id: "t1", title: "晴天", artists: ["周杰伦"], album: "叶惠美", durationMS: 269_000,
            bindings: [
                LibraryBinding(id: "b0", trackID: "t1", sourceConnectionID: "other", sourceTrackID: "bad999", confirmed: true, preferred: true),
                LibraryBinding(id: "b1", trackID: "t1", sourceConnectionID: "qq", sourceTrackID: "000oldMid", confirmed: true, preferred: false),
                LibraryBinding(id: "b2", trackID: "t1", sourceConnectionID: "qq", sourceTrackID: "0039MnYb0qxYhV", confirmed: true, preferred: true),
            ]
        )
        let payload = try XCTUnwrap(TrackSharePayload(track: track, sources: sources))
        XCTAssertEqual(payload.url?.absoluteString, "https://y.qq.com/n/ryqq/songDetail/0039MnYb0qxYhV")
        XCTAssertEqual(payload.summaryText, "《晴天》 - 周杰伦")
        XCTAssertEqual(payload.shareText, "《晴天》 - 周杰伦\nhttps://y.qq.com/n/ryqq/songDetail/0039MnYb0qxYhV")
    }

    func testRejectsUnsafeSongMidsAndHandlesMissingArtists() throws {
        XCTAssertNil(TrackSharePayload.qqSongURL(songMid: ""))
        XCTAssertNil(TrackSharePayload.qqSongURL(songMid: "../evil"))
        XCTAssertNil(TrackSharePayload.qqSongURL(songMid: "abc?x=1"))
        XCTAssertNil(TrackSharePayload.qqSongURL(songMid: String(repeating: "a", count: 65)))

        let track = LibraryTrack(
            id: "t2", title: "  纯音乐  ", artists: ["  ", ""], album: "", durationMS: 120_000,
            bindings: [
                LibraryBinding(id: "b1", trackID: "t2", sourceConnectionID: "qq", sourceTrackID: "../bad", confirmed: true, preferred: true),
            ]
        )
        let sources = [
            SourceConnection(id: "qq", ownerID: "u", name: "QQ", kind: "qq", baseURL: "local:", enabled: true, state: "active"),
        ]
        let payload = try XCTUnwrap(TrackSharePayload(track: track, sources: sources))
        XCTAssertNil(payload.url)
        XCTAssertEqual(payload.summaryText, "《纯音乐》")
        XCTAssertEqual(payload.shareText, "《纯音乐》")
        XCTAssertNil(TrackSharePayload(title: "   "))
    }

    func testBuildsPayloadFromSourceTrack() throws {
        let track = SourceTrack(id: "001ABCxyz", title: "稻香", artists: ["周杰伦", "合声"], album: "魔杰座")
        let payload = try XCTUnwrap(TrackSharePayload(sourceTrack: track))
        XCTAssertEqual(payload.url?.absoluteString, "https://y.qq.com/n/ryqq/songDetail/001ABCxyz")
        XCTAssertEqual(payload.summaryText, "《稻香》 - 周杰伦 / 合声")
    }
}
