import Foundation

/// A highlight, with or without a note, or a bookmarked page of an ebook.
public struct BookAnnotation: Codable, Equatable, Identifiable {
    public enum Kind: String, Codable { case highlight, bookmark }
    public let id: String
    public let kind: Kind
    public let format: String
    /// The supplementary file it belongs to, or empty for the item's own ebook.
    public let file: String
    /// An EPUB CFI, or a page number followed by `:start-end` character offsets for a passage of a PDF.
    public var location: String
    public var fraction: Double
    public var chapter: String
    public var text: String
    public var note: String
    public var color: String
    public let createdAt: Double
    public var updatedAt: Double
    /// When the note was last written, so that a new colour from one device does not undo a note from another.
    public var notedAt: Double = 0

    public init(id: String = UUID().uuidString.lowercased(), kind: Kind, format: String, file: String = "", location: String, fraction: Double, chapter: String = "", text: String = "", note: String = "", color: String = "yellow", createdAt: Double = Date().timeIntervalSince1970 * 1000) {
        self.id = id; self.kind = kind; self.format = format; self.file = file; self.location = location; self.fraction = fraction
        self.chapter = chapter; self.text = text; self.note = note; self.color = color; self.createdAt = createdAt; updatedAt = createdAt
    }

    /// What a device tells the server: the annotation as it is now, or that it is gone.
    public enum Change: Encodable {
        case saved(BookAnnotation)
        case removed(id: String, updatedAt: Double)
        private enum Key: CodingKey { case id, deleted, updatedAt }
        public func encode(to encoder: Encoder) throws {
            switch self {
            case .saved(let annotation): try annotation.encode(to: encoder)
            case .removed(let id, let updatedAt):
                var values = encoder.container(keyedBy: Key.self)
                try values.encode(id, forKey: .id); try values.encode(true, forKey: .deleted); try values.encode(updatedAt, forKey: .updatedAt)
            }
        }
    }
}

public struct BookAnnotations: Decodable {
    public let annotations: [BookAnnotation]
    /// The ones that were removed. One the server names in neither list it never had, or lost to an older backup.
    public let removed: [String]
}

extension APIClient {
    /// Sends this device's changes, if any, and returns what the server now has for the item.
    public func syncAnnotations(account: AccountIdentity, itemID: String, changes: [BookAnnotation.Change]) async throws -> BookAnnotations {
        struct Changes: Encodable { let now: Double; let changes: [BookAnnotation.Change] }
        let signIn = authorizationRevision
        guard try await currentAccount() == account else { throw APIError.signInRequired }
        let body = try JSONEncoder().encode(Changes(now: Date().timeIntervalSince1970 * 1000, changes: changes))
        return try JSONDecoder().decode(BookAnnotations.self, from: await request("api/me/item/\(itemID)/annotations", method: "POST", bodyData: body, pinned: signIn))
    }
}
