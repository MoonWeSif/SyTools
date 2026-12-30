import CloudKit
import Foundation
import Testing
@testable import SyTools

@Suite("CloudKit 记录映射")
struct CloudKitMappingTests {
    @Test func recordNamesCarryTheKind() {
        for ref in [RecordRef.bookmark("bookmark_1.with.dots"), .folder("folder_x"), .device("dabc")] {
            let id = CloudRecordMapping.recordID(for: ref)
            #expect(id.zoneID == CloudRecordMapping.zoneID)
            #expect(CloudRecordMapping.ref(for: id) == ref)
        }
        #expect(CloudRecordMapping.ref(for: CKRecord.ID(recordName: "Unknown.x", zoneID: CloudRecordMapping.zoneID)) == nil)
        #expect(CloudRecordMapping.ref(for: CKRecord.ID(recordName: "Bookmark.x")) == nil)
    }

    @Test func bookmarkRoundTripsWithEncryptedFields() throws {
        let stamp = SyncStamp(millis: 1_700_000_000_000, counter: 2, node: "dA")
        var bookmark = Bookmark(id: "bookmark_1", title: "Swift 文档", url: "https://swift.org/documentation",
                                notes: "备注", folderID: "folder_1", tags: ["lang"])
        bookmark.stamps = Dictionary(uniqueKeysWithValues: BookmarkField.allCases.map { ($0.rawValue, stamp) })
        let record = CloudRecordMapping.makeRecord(RemoteRecord(payload: .bookmark(bookmark), token: nil))

        #expect(record.recordType == "Bookmark")
        // 内容在加密字段里，不在普通字段里。
        #expect(record["title"] == nil)
        #expect(record.encryptedValues["title"] as? String == "Swift 文档")

        let parsed = try #require(CloudRecordMapping.remoteRecord(from: record))
        guard case .bookmark(let back) = parsed.payload else {
            Issue.record("类型不对")
            return
        }
        #expect(back.title == bookmark.title)
        #expect(back.url == bookmark.url)
        #expect(back.notes == bookmark.notes)
        #expect(back.folderID == bookmark.folderID)
        #expect(back.tags == bookmark.tags)
        #expect(back.stamps == bookmark.stamps)
        #expect(parsed.token != nil)
    }

    @Test func systemFieldsAreReusedForUpdates() throws {
        let folder = BookmarkFolder(id: "folder_1", name: "开发", stamps: ["name": SyncStamp(millis: 1, node: "a"), "parentID": SyncStamp(millis: 1, node: "a")])
        let first = CloudRecordMapping.makeRecord(RemoteRecord(payload: .folder(folder), token: nil))
        let token = CloudRecordMapping.archiveSystemFields(first)
        let restored = try #require(CloudRecordMapping.unarchiveSystemFields(token))
        #expect(restored.recordID == first.recordID)

        var renamed = folder
        renamed.name = "前端"
        let update = CloudRecordMapping.makeRecord(RemoteRecord(payload: .folder(renamed), token: token))
        #expect(update.recordID == first.recordID)
        #expect(update.encryptedValues["name"] as? String == "前端")
        // 清空父文件夹时字段被移除。
        #expect(update["parentID"] == nil)
    }

    @Test func missingStampsFallBackToRecordTime() throws {
        let record = CKRecord(recordType: "Bookmark", recordID: CloudRecordMapping.recordID(for: .bookmark("b")))
        let updated = Date(timeIntervalSince1970: 1_600_000_000)
        record["updatedAt"] = updated
        record.encryptedValues["title"] = "旧格式"
        let parsed = try #require(CloudRecordMapping.remoteRecord(from: record))
        guard case .bookmark(let bookmark) = parsed.payload else { return }
        #expect(bookmark.stamp(for: .title) == .legacy(updated))
        #expect(bookmark.stamps.count == BookmarkField.original.count)
    }

    @Test func deviceUsageRoundTrips() throws {
        let device = DeviceRecord(id: "dA", name: "MacBook", lastSeen: Date(timeIntervalSince1970: 1_700_000_000),
                                  usage: ["bookmark_1": UsageEntry(count: 3, lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_100))])
        let record = CloudRecordMapping.makeRecord(RemoteRecord(payload: .device(device), token: nil))
        let parsed = try #require(CloudRecordMapping.remoteRecord(from: record))
        guard case .device(let back) = parsed.payload else { return }
        #expect(back == device)
    }
}
