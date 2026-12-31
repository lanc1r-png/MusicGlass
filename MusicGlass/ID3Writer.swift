import Foundation

/// Lossless ID3 editing for the supported subset. Never strip or reinterpret unknown frames.
enum ID3Writer {
    struct Fields {
        var title: String?
        var artist: String?
        var album: String?
        var year: String?
        var genre: String?
        var cover: Data?
    }

    enum WriteError: LocalizedError {
        case unsupported, invalid, tooLarge, verificationFailed, backupFailed
        var errorDescription: String? {
            switch self {
            case .unsupported: return "Этот формат тегов не поддерживается безопасным редактором."
            case .invalid: return "Файл или заголовок MP3 повреждён; оригинал не изменён."
            case .tooLarge: return "Файл слишком большой для безопасного изменения."
            case .verificationFailed: return "Проверка записи не прошла; сохранена резервная копия."
            case .backupFailed: return "Не удалось создать резервную копию; оригинал не изменён."
            }
        }
    }

    private struct Frame {
        let id: String
        let body: Data
        let bytes: Data
    }
    private struct Parsed {
        let version: Int
        let frames: [Frame]
        let audio: Data
    }

    /// The caller allows writes only inside the local Documents root.
    /// Create a checked copy before any original-file mutation.
    static func write(_ fields: Fields, to url: URL) throws {
        guard url.pathExtension.lowercased() == "mp3" else { throw WriteError.unsupported }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .standardizedFileURL.resolvingSymlinksInPath()
        guard url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(docs.path + "/") else {
            throw WriteError.unsupported
        }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var workError: Error?
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinated in
            do {
                guard coordinated.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(docs.path + "/") else {
                    throw WriteError.unsupported
                }
                let values = try coordinated.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw WriteError.unsupported }
                guard let size = values.fileSize, size > 0 else { throw WriteError.invalid }
                guard size <= 128 * 1024 * 1024 else { throw WriteError.tooLarge }
                let original = try Data(contentsOf: coordinated)
                let updated = try rewrittenData(fields, original: original)
                guard updated != original else { return }
                let backups = docs.appendingPathComponent("Резервные копии тегов", isDirectory: true)
                guard backups.standardizedFileURL.resolvingSymlinksInPath().path == backups.path,
                      !coordinated.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(backups.path + "/") else {
                    throw WriteError.unsupported
                }
                let backupDir = backups.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let backup = backupDir.appendingPathComponent(coordinated.lastPathComponent)
                do {
                    try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                    try original.write(to: backup, options: [.withoutOverwriting])
                    guard try Data(contentsOf: backup) == original else { throw WriteError.backupFailed }
                } catch { throw WriteError.backupFailed }

                // Under the coordinator, refuse to overwrite if bytes have changed since inspection.
                guard try Data(contentsOf: coordinated) == original else { throw WriteError.verificationFailed }
                try updated.write(to: coordinated, options: .atomic)
                if (try? Data(contentsOf: coordinated)) != updated {
                    // The coordinator owns this mutation; try to restore the checked original.
                    try? original.write(to: coordinated, options: .atomic)
                    throw WriteError.verificationFailed
                }
            } catch { workError = error }
        }
        if let workError { throw workError }
        if let coordinationError { throw coordinationError }
    }

    /// Pure transformation, tested independently of file coordination.
    static func rewrittenData(_ fields: Fields, original: Data) throws -> Data {
        let parsed = try parse(original)
        let version = parsed.version
        var edits: [(String, Data)] = []
        func addText(_ id: String, _ text: String?) {
            if let value = clean(text) { edits.append((id, textBody(value))) }
        }
        addText("TIT2", fields.title)
        addText("TPE1", fields.artist)
        addText("TALB", fields.album)
        addText("TCON", fields.genre)
        if let value = clean(fields.year) {
            let year = String(value.prefix(4))
            guard year.count == 4, year.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw WriteError.invalid
            }
            edits.append((version == 4 ? "TDRC" : "TYER", textBody(year)))
        }
        if let cover = fields.cover {
            guard cover.count <= 16 * 1024 * 1024 else { throw WriteError.tooLarge }
            let png = cover.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            guard png || cover.starts(with: [0xFF, 0xD8, 0xFF]) else { throw WriteError.invalid }
            let mime = png ? "image/png" : "image/jpeg"
            var body = Data([0])
            body.append(Data(mime.utf8))
            body.append(contentsOf: [0, 3, 0]) // front cover, empty description
            body.append(cover)
            edits.append(("APIC", body))
        }
        guard !edits.isEmpty else { return original }

        let editedIDs = Set(edits.map { $0.0 })
        var frames = Data()
        for old in parsed.frames {
            if old.id == "APIC", editedIDs.contains("APIC") {
                // Preserve artist photos/back covers, replace only front cover.
                guard let zero = old.body.dropFirst().firstIndex(of: 0), zero + 1 < old.body.count else {
                    throw WriteError.invalid
                }
                if old.body[zero + 1] == 3 { continue }
            } else if editedIDs.contains(old.id) { continue }
            frames.append(old.bytes)
        }
        for (id, body) in edits {
            guard body.count <= 0x0FFFFFFF else { throw WriteError.tooLarge }
            frames.append(Data(id.utf8))
            frames.append(contentsOf: version == 4 ? syncsafeBytes(body.count) : beBytes(body.count))
            frames.append(contentsOf: [0, 0])
            frames.append(body)
        }
        let padding = 512
        guard frames.count + padding <= 32 * 1024 * 1024 else { throw WriteError.tooLarge }
        var result = Data([0x49, 0x44, 0x33, UInt8(version), 0, 0])
        result.append(contentsOf: syncsafeBytes(frames.count + padding))
        result.append(frames)
        result.append(Data(count: padding))
        result.append(parsed.audio)
        let check = try parse(result)
        guard check.audio == parsed.audio else { throw WriteError.verificationFailed }
        return result
    }

    private static func parse(_ data: Data) throws -> Parsed {
        guard data.count >= 4 else { throw WriteError.invalid }
        var version = 3
        var pos = 0
        var frames: [Frame] = []
        if data.starts(with: [0x49, 0x44, 0x33]) {
            guard data.count >= 10 else { throw WriteError.invalid }
            version = Int(data[3])
            // Unsupported flags (unsynchronization, extended header, experimental, footer)
            // require transformations we deliberately refuse rather than destroy metadata.
            guard (version == 3 || version == 4), data[4] == 0, data[5] == 0 else {
                throw WriteError.unsupported
            }
            let size = try syncsafe(data, 6)
            guard size <= 32 * 1024 * 1024, size <= data.count - 10 else { throw WriteError.invalid }
            let end = 10 + size
            pos = 10
            while pos < end {
                if data[pos] == 0 {
                    guard data[pos..<end].allSatisfy({ $0 == 0 }) else { throw WriteError.invalid }
                    pos = end
                    break
                }
                guard end - pos >= 10 else { throw WriteError.invalid }
                let idBytes = data[pos..<(pos + 4)]
                guard idBytes.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
                      let id = String(data: idBytes, encoding: .ascii) else { throw WriteError.invalid }
                let length = version == 4 ? try syncsafe(data, pos + 4) : be32(data, pos + 4)
                guard length > 0, length <= end - pos - 10 else { throw WriteError.invalid }
                // Refuse compressed/encrypted/grouped/unsynchronized or otherwise flagged frames.
                guard data[pos + 8] == 0, data[pos + 9] == 0 else { throw WriteError.unsupported }
                let next = pos + 10 + length
                frames.append(Frame(id: id,
                                    body: data.subdata(in: (pos + 10)..<next),
                                    bytes: data.subdata(in: pos..<next)))
                pos = next
            }
        }
        // Refuse truncated/non-MPEG input. Original trailing data is preserved byte for byte.
        guard data.count - pos >= 4, data[pos] == 0xFF, data[pos + 1] & 0xE0 == 0xE0,
              data[pos + 1] & 0x18 != 0x08, data[pos + 1] & 0x06 != 0 else { throw WriteError.invalid }
        return Parsed(version: version, frames: frames, audio: data.subdata(in: pos..<data.count))
    }

    private static func clean(_ s: String?) -> String? {
        guard let s else { return nil }
        let value = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func textBody(_ value: String) -> Data {
        var body = Data([1, 0xFF, 0xFE])
        body.append(value.data(using: .utf16LittleEndian) ?? Data())
        return body
    }

    private static func syncsafe(_ data: Data, _ i: Int) throws -> Int {
        let bytes = data[i..<(i + 4)]
        guard bytes.allSatisfy({ $0 < 128 }) else { throw WriteError.invalid }
        return bytes.reduce(0) { ($0 << 7) | Int($1) }
    }
    private static func be32(_ data: Data, _ i: Int) -> Int {
        data[i..<(i + 4)].reduce(0) { ($0 << 8) | Int($1) }
    }
    private static func syncsafeBytes(_ n: Int) -> [UInt8] {
        [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)]
    }
    private static func beBytes(_ n: Int) -> [UInt8] {
        [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
    }
}
