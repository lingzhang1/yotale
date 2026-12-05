import Foundation

// LocalSourceHashCache — full-file sha256 of a local clip, computed once per file version.
//
// Used by the AU-evidence lookup for clips that are not backed up yet: the device proves it still holds the
// exact file the AU frames came from, so the frames can be reused instead of re-extracted. Hashing streams the
// file in chunks (never loads it into memory) on a background task. The key is path + size + modification date,
// so a replaced or edited clip is hashed again. In-memory only; a fresh launch re-hashes on first use.
actor LocalSourceHashCache {
    static let shared = LocalSourceHashCache()

    private struct Key: Hashable {
        let path: String
        let size: Int
        let modified: Date
    }

    private var cache: [Key: String] = [:]

    /// Lower-case hex sha256 of the file, or nil when it is missing or unreadable.
    func sha256(of url: URL) async -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        let key = Key(path: url.path, size: size, modified: modified)
        if let hit = cache[key] { return hit }
        let sha = await Task.detached(priority: .utility) {
            try? MediaUploadService.sha256Hex(fileURL: url)
        }.value
        if let sha { cache[key] = sha.lowercased() }
        return sha?.lowercased()
    }
}
