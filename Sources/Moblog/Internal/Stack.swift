import Foundation
import MachO

/// A stack as Apple's crash reports have it: a line for each frame, with the image it is in, its address, where the image
/// is loaded and how far in the frame is; then those images' UUIDs, by which a dSYM is found. In at most ``max`` bytes,
/// which is what ingest keeps.
enum Stack {
    static let max = 8_000

    struct Image: Hashable {
        var name: String
        var load: UInt
        var uuid: String
        var arch: String
    }

    /// Of the addresses of this process's code.
    static func text(_ addresses: [UInt]) -> String {
        var known: [UInt: Image] = [:]
        return text(frames: addresses.map { address in
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let base = info.dli_fbase else { return (address, nil) }
            let load = UInt(bitPattern: base)
            let image = known[load] ?? Self.image(base, info.dli_fname.map { String(cString: $0) } ?? "")
            known[load] = image
            return (address, image)
        })
    }

    static func text(frames: [(address: UInt, image: Image?)]) -> String {
        var lines = ""
        var used: Set<Image> = []
        var images = "\n\nBinary Images:"
        for (i, frame) in frames.enumerated() {
            let load = frame.image?.load ?? 0
            let line = "\(i == 0 ? "" : "\n")\(i)  \(frame.image?.name ?? "???")  0x\(String(frame.address, radix: 16)) 0x\(String(load, radix: 16)) + \(frame.address - load)"
            // An image's line goes with its first frame: a frame without it can't be made readable.
            let new = frame.image.map { used.contains($0) ? "" : "\n0x\(String($0.load, radix: 16)) \($0.name) \($0.arch) <\($0.uuid)>" } ?? ""
            let more = "\n... \(frames.count - i) more"
            if lines.utf8.count + line.utf8.count + images.utf8.count + new.utf8.count + more.utf8.count > max {
                lines += more
                break
            }
            lines += line
            images += new
            if let image = frame.image { used.insert(image) }
        }
        return used.isEmpty ? lines : lines + images
    }

    private static func image(_ base: UnsafeMutableRawPointer, _ path: String) -> Image {
        let header = base.assumingMemoryBound(to: mach_header_64.self).pointee
        var uuid = ""
        var command = UnsafeRawPointer(base).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.ncmds {
            let at = command.loadUnaligned(as: load_command.self)
            if at.cmd == LC_UUID { uuid = hex(withUnsafeBytes(of: command.loadUnaligned(as: uuid_command.self).uuid, Array.init)) }
            command = command.advanced(by: Int(at.cmdsize))
        }
        let arch = switch (header.cputype, header.cpusubtype & 0xff) {
        case (CPU_TYPE_ARM64, 2): "arm64e"
        case (CPU_TYPE_ARM64, _): "arm64"
        default: "x86_64"
        }
        return Image(name: path.split(separator: "/").last.map(String.init) ?? "???", load: UInt(bitPattern: base), uuid: uuid, arch: arch)
    }
}

/// What an error says of itself.
struct ErrorInfo {
    var type: String
    var message: String

    /// Cocoa's, which tells errors of one type apart.
    var code: Int?

    init(_ error: any Error) {
        if Swift.type(of: error) is NSError.Type {
            let error = error as NSError
            (type, message, code) = (error.domain, error.localizedDescription, error.code)
        } else {
            type = Self.stable(String(reflecting: Swift.type(of: error)))
            // Not localizedDescription: when an error has none, that says "The operation couldn’t be completed".
            message = (error as? any LocalizedError)?.errorDescription ?? Self.stable(String(describing: error))
        }
    }

    /// The name of a private type has where it is in memory, another place at each launch: "Shop.(unknown context at
    /// $1045e8c1c).CartError". So does the text of what holds one.
    private static func stable(_ text: String) -> String {
        let parts = text.components(separatedBy: "(unknown context at $")
        return parts[0] + parts.dropFirst().map { $0.drop { $0 != "." }.dropFirst() }.joined()
    }
}
