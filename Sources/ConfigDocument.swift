import Foundation

private let backupSuffix = ".bak.apple-intelligence-bridge"

/// Path as shown to the user, with the home directory abbreviated to `~`.
func displayPath(_ url: URL) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let path = url.path
    return path.hasPrefix(home + "/") ? "~" + String(path.dropFirst(home.count)) : path
}

/// Another tool's JSON config file: parsed into an order-preserving tree for
/// editing, and written back with a backup and an atomic replace.
struct ConfigDocument {
    let url: URL
    let exists: Bool
    let originalText: String
    var root: JSONObject
    private let indent: String
    private let trailingNewline: Bool

    static func load(_ url: URL) throws -> ConfigDocument {
        let file = displayPath(url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ConfigDocument(url: url, exists: false, originalText: "", root: JSONObject(), indent: "  ", trailingNewline: true)
        }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw RegistrationError("cannot read \(file)")
        }
        let text = String(decoding: data, as: UTF8.self)
        if text.allSatisfy(\.isWhitespace) {
            return ConfigDocument(url: url, exists: true, originalText: text, root: JSONObject(), indent: "  ", trailingNewline: true)
        }
        let parsed: JSONValue
        do {
            parsed = try JSONParser.parse(data)
        } catch {
            throw RegistrationError("cannot parse \(file): \(error)", needsManualEdit: true)
        }
        guard let root = parsed.objectValue else {
            throw RegistrationError("\(file) is not a JSON object", needsManualEdit: true)
        }
        return ConfigDocument(
            url: url, exists: true, originalText: text, root: root,
            indent: JSONWriter.detectIndent(in: text), trailingNewline: text.hasSuffix("\n"))
    }

    func rendered() -> String {
        JSONWriter(indent: indent).serialize(.object(root), trailingNewline: trailingNewline)
    }

    /// False when the file is not in the standard pretty-printed layout, in
    /// which case saving normalizes its whitespace (content is unaffected).
    var isCanonicalLayout: Bool {
        guard exists, let reparsed = try? JSONParser.parse(Data(originalText.utf8)) else { return true }
        return JSONWriter(indent: indent).serialize(reparsed, trailingNewline: trailingNewline) == originalText
    }

    /// Backs up the current file, then replaces it atomically, keeping its
    /// permissions. Returns the backup location when one was made.
    func save(_ text: String) throws -> URL? {
        let target = url.resolvingSymlinksInPath()
        var mode: mode_t = 0o600
        var backup: URL?
        if exists {
            var info = stat()
            guard stat(target.path, &info) == 0 else { throw RegistrationError("cannot stat \(displayPath(target))") }
            mode = info.st_mode & 0o7777
            // The tool that owns this file may have rewritten it since we read it.
            guard let current = FileManager.default.contents(atPath: target.path),
                  String(decoding: current, as: UTF8.self) == originalText
            else { throw RegistrationError("\(displayPath(target)) changed while editing; re-run the command") }
            let backupURL = URL(fileURLWithPath: target.path + backupSuffix)
            try? FileManager.default.removeItem(at: backupURL)
            do {
                try FileManager.default.copyItem(at: target, to: backupURL)
            } catch {
                throw RegistrationError("cannot back up \(displayPath(target)): \(error.localizedDescription)")
            }
            chmod(backupURL.path, mode)
            backup = backupURL
        }

        let tempPath = target.path + ".tmp.\(getpid())"
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw RegistrationError("cannot create \(tempPath): \(String(cString: strerror(errno)))") }
        let bytes = Array(text.utf8)
        var offset = 0
        var failure: String?
        while offset < bytes.count, failure == nil {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                failure = String(cString: strerror(errno))
            } else {
                offset += written
            }
        }
        if failure == nil, fchmod(fd, mode) != 0 || fsync(fd) != 0 { failure = String(cString: strerror(errno)) }
        close(fd)
        if failure == nil, rename(tempPath, target.path) != 0 { failure = String(cString: strerror(errno)) }
        if let failure {
            unlink(tempPath)
            throw RegistrationError("cannot write \(displayPath(target)): \(failure)")
        }
        return backup
    }
}
