import Foundation

/// The SDK's folder on the phone: the events that wait, the session, the last answer to setEnabled and the install ID.
/// On the writer's queue.
final class Home: @unchecked Sendable {
    /// Readable from the phone's first unlock after it was turned on, also while it is locked: an app can run by then.
    private static var protected: [FileAttributeKey: Any] { [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication] }

    let folder: URL
    let queue: URL
    private let sessionFile: URL
    private let choice: URL
    private let install: URL
    private let runsFile: URL

    /// For this run, when none can be saved.
    private lazy var unsaved = newId()

    init(_ folder: URL) {
        self.folder = folder
        queue = folder.appendingPathComponent("queue", isDirectory: true)
        sessionFile = folder.appendingPathComponent("session")
        choice = folder.appendingPathComponent("enabled")
        install = folder.appendingPathComponent("install")
        runsFile = folder.appendingPathComponent("runs")
    }

    /// Before anything else. It isn't backed up: a phone restored from another one's backup doesn't send its events
    /// again, nor have its install ID.
    func open() {
        Self.make(folder)
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    static func make(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: protected)
    }

    /// An empty file, to write to.
    static func make(file: URL) -> Bool {
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: protected)
    }

    /// The saved answer. One that can't be read is a no.
    func chosen(byDefault: Bool) -> Bool {
        FileManager.default.fileExists(atPath: choice.path) ? (try? Data(contentsOf: choice)) == Data("1".utf8) : byDefault
    }

    /// Saves the answer: false when it couldn't.
    func choose(_ enabled: Bool) -> Bool {
        Self.make(folder)
        let answer = Data((enabled ? "1" : "0").utf8)
        // An app that runs before the first unlock can read this file, or it would take the answer for a no.
        if (try? answer.write(to: choice, options: [.atomic, .noFileProtection])) != nil { return true }
        // On a full disk this empties the file, which is a no too.
        if !enabled { try? answer.write(to: choice) }
        return FileManager.default.fileExists(atPath: choice.path) && chosen(byDefault: true) == enabled
    }

    /// A random ID for this install of the app: made once, and gone with the app or with a no.
    func installId() -> String {
        if FileManager.default.fileExists(atPath: install.path) {
            guard let saved = try? Data(contentsOf: install) else { return unsaved } // it may be readable later
            if saved.count == unsaved.utf8.count { return String(decoding: saved, as: UTF8.self) }
        }
        let new = newId()
        return write(new, to: install) ? new : unsaved
    }

    var session: String? {
        get { (try? Data(contentsOf: sessionFile)).map { String(decoding: $0, as: UTF8.self) } }
        set {
            if let newValue { _ = write(newValue, to: sessionFile) } else { try? FileManager.default.removeItem(at: sessionFile) }
        }
    }

    /// The last runs of the app: ``Runs``.
    var runs: Data? {
        get { try? Data(contentsOf: runsFile) }
        set {
            if let newValue { _ = write(newValue, to: runsFile) } else { try? FileManager.default.removeItem(at: runsFile) }
        }
    }

    /// Before the phone's first unlock the file is there, and can't be read.
    var hasRuns: Bool { FileManager.default.fileExists(atPath: runsFile.path) }

    /// Deletes the install ID, the session and the last runs.
    func forget() {
        session = nil
        runs = nil
        try? FileManager.default.removeItem(at: install)
    }

    private func write(_ text: String, to file: URL) -> Bool { write(Data(text.utf8), to: file) }

    private func write(_ data: Data, to file: URL) -> Bool {
        (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }
}
