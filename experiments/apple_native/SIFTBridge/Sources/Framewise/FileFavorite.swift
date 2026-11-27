import CryptoKit
import Darwin
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import ImageIO
import UniformTypeIdentifiers

enum FileFavorite {
    struct Snapshot: Sendable {
        let isFavorite: Bool
        let sessionOnly: Bool
        var note: String? = nil
    }

    static let keyword = "Framewise:Favorite"
}

/// Use the same XMLParser implementation on macOS, iOS and iPadOS.
/// Record element byte ranges and edit only keyword items.
/// Unknown XMP, namespaces, comments and processing instructions stay byte-for-byte,
/// except for the known malformed xmpMM namespace spelling normalized during parsing.
final class FavoriteXMP: NSObject, XMLParserDelegate {
    static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    static let dc = "http://purl.org/dc/elements/1.1/"

    private final class Element {
        let name: String
        let attributes: [String: String]
        let namespaces: [String: String]
        let opening: Range<Int>
        var closing: Range<Int>
        var children: [Element] = []
        var text = ""

        init(name: String, attributes: [String: String], namespaces: [String: String], opening: Range<Int>) {
            self.name = name
            self.attributes = attributes
            self.namespaces = namespaces
            self.opening = opening
            closing = opening
        }
        var range: Range<Int> { opening.lowerBound..<closing.upperBound }
        var localName: String { String(name.split(separator: ":").last ?? "") }
        var uri: String { namespaces[name.contains(":") ? String(name.split(separator: ":")[0]) : ""] ?? "" }
        func attribute(_ localName: String, uri: String) -> String? {
            attributes.first { key, _ in
                let parts = key.split(separator: ":")
                return parts.count == 2 && parts[1] == localName && namespaces[String(parts[0])] == uri
            }?.value
        }
        var plainText: Bool {
            children.isEmpty && attributes.keys.allSatisfy { $0 == "xmlns" || $0.hasPrefix("xmlns:") }
        }
        func elements(_ name: String, uri: String) -> [Element] {
            children.filter { $0.localName == name && $0.uri == uri }
        }
    }

    private var packet: Data
    private let trailingZeros: Int
    private var tags: [Range<Int>] = []
    private var tagIndex = 0
    private var stack: [Element] = []
    private var root: Element?
    private var graph: Element!
    private var edits: [(Range<Int>, Data)] = []
    private var valid = true

    init(_ data: Data?) throws {
        let bytes = data ?? Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="\(Self.rdf)"><rdf:Description rdf:about=""/></rdf:RDF></x:xmpmeta>
            """.utf8)
        trailingZeros = bytes.reversed().prefix { $0 == 0 }.count
        packet = Data(bytes.dropLast(trailingZeros))
        super.init()
        let bad = Data("xmlns:xmpMM=\"(ttp://ns.adobe.com/xap/1.0/mm/\"".utf8)
        if let range = packet.range(of: bad) {
            packet.replaceSubrange(range, with: Data("xmlns:xmpMM=\"http://ns.adobe.com/xap/1.0/mm/\"".utf8))
        }
        // Limit parsing to UTF-8 packets. Other encodings and DTDs fail closed.
        guard String(data: packet, encoding: .utf8) != nil, !packet.contains(0), packet.count <= 8 * 1024 * 1024
        else { throw FileFavorite.StorageError.unsafe }
        var offset = 0
        while offset < packet.count {
            guard let start = packet[offset...].firstIndex(of: 60) else { break }
            if packet[start...].starts(with: Data("<!--".utf8)) {
                guard let end = packet.range(of: Data("-->".utf8), in: start..<packet.count) else { throw FileFavorite.StorageError.unsafe }
                offset = end.upperBound
                continue
            }
            if packet[start...].starts(with: Data("<![CDATA[".utf8)) {
                guard let end = packet.range(of: Data("]]>".utf8), in: start..<packet.count) else { throw FileFavorite.StorageError.unsafe }
                offset = end.upperBound
                continue
            }
            if packet[start...].starts(with: Data("<?".utf8)) {
                guard let end = packet.range(of: Data("?>".utf8), in: start..<packet.count) else { throw FileFavorite.StorageError.unsafe }
                offset = end.upperBound
                continue
            }
            guard start + 1 < packet.count, packet[start + 1] != 33 else { throw FileFavorite.StorageError.unsafe }
            var end = start + 1
            var quote: UInt8?
            while end < packet.count {
                let byte = packet[end]
                if let delimiter = quote {
                    if byte == delimiter { quote = nil }
                } else if byte == 34 || byte == 39 { quote = byte }
                else if byte == 62 { break }
                end += 1
            }
            guard end < packet.count else { throw FileFavorite.StorageError.unsafe }
            tags.append(start..<(end + 1))
            if packet[end - 1] == 47 { tags.append(start..<(end + 1)) }
            offset = end + 1
        }
        let parser = XMLParser(data: packet)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), valid, stack.isEmpty, tagIndex == tags.count, let root else {
            throw FileFavorite.StorageError.unsafe
        }
        let graphs = root.localName == "RDF" && root.uri == Self.rdf ? [root] : root.elements("RDF", uri: Self.rdf)
        guard graphs.count == 1 else { throw FileFavorite.StorageError.unsafe }
        graph = graphs[0]
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        guard tagIndex < tags.count else {
            valid = false
            parser.abortParsing()
            return
        }
        var namespaces = stack.last?.namespaces ?? ["xml": "http://www.w3.org/XML/1998/namespace"]
        for (key, value) in attributeDict {
            if key == "xmlns" { namespaces[""] = value }
            else if key.hasPrefix("xmlns:") { namespaces[String(key.dropFirst(6))] = value }
        }
        // XMLParser accepts undeclared prefixes and duplicate expanded attributes.
        // Reject those packets so an ambiguous rdf:about cannot select another subject.
        let nameParts = elementName.split(separator: ":", omittingEmptySubsequences: false)
        let elementIsBound = nameParts.count == 1 || (nameParts.count == 2 && namespaces[String(nameParts[0])]?.isEmpty == false)
        var expandedAttributes: Set<String> = []
        let attributesAreBound = attributeDict.keys.filter { $0 != "xmlns" && !$0.hasPrefix("xmlns:") }.allSatisfy { name in
            let parts = name.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 1 || parts.count == 2 else { return false }
            let uri = parts.count == 1 ? "" : namespaces[String(parts[0])] ?? ""
            guard parts.count == 1 || !uri.isEmpty else { return false }
            return expandedAttributes.insert(uri + "\0" + String(parts.last!)).inserted
        }
        guard elementIsBound, attributesAreBound else {
            valid = false
            parser.abortParsing()
            return
        }
        let element = Element(name: elementName, attributes: attributeDict, namespaces: namespaces, opening: tags[tagIndex])
        tagIndex += 1
        if let parent = stack.last { parent.children.append(element) } else { root = element }
        stack.append(element)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard tagIndex < tags.count, let element = stack.popLast(), element.name == elementName else {
            valid = false
            parser.abortParsing()
            return
        }
        element.closing = tags[tagIndex]
        tagIndex += 1
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let text = String(data: CDATABlock, encoding: .utf8) else {
            valid = false
            parser.abortParsing()
            return
        }
        stack.last?.text += text
    }

    private var descriptions: [Element] {
        graph.elements("Description", uri: Self.rdf).filter {
            ($0.attribute("about", uri: Self.rdf) ?? "").isEmpty && $0.attribute("nodeID", uri: Self.rdf) == nil
        }
    }
    private func bags() throws -> [Element] {
        try descriptions.flatMap { description in
            guard description.attribute("subject", uri: Self.dc) == nil else { throw FileFavorite.StorageError.unsafe }
            return try description.elements("subject", uri: Self.dc).map { subject in
                let containers = subject.elements("Bag", uri: Self.rdf) + subject.elements("Seq", uri: Self.rdf)
                guard containers.count == 1, subject.children.count == 1 else { throw FileFavorite.StorageError.unsafe }
                return containers[0]
            }
        }
    }
    private func items() throws -> [Element] {
        try bags().flatMap { $0.elements("li", uri: Self.rdf) }.filter(\.plainText)
    }
    func keywords() throws -> [String] { try items().map(\.text) }
    func hasFavorite() throws -> Bool { try keywords().contains(FileFavorite.keyword) }
    func update(favorite: Bool) throws -> Bool {
        try updateKeywords(adding: favorite ? [FileFavorite.keyword] : [],
                           removing: favorite ? [] : [FileFavorite.keyword])
    }
    func updateKeywords(adding: Set<String>, removing: Set<String>) throws -> Bool {
        let items = try items()
        let removed = items.filter { removing.contains($0.text) }
        let additions = adding.subtracting(items.map(\.text))
        for item in removed { edits.append((item.range, Data())) }
        if !additions.isEmpty {
            let list = additions.sorted().map { "<rdf:li xmlns:rdf=\"\(Self.rdf)\">\(escape($0))</rdf:li>" }.joined()
            if let bag = try bags().first { insert(list, into: bag) }
            else {
                insert("<dc:subject xmlns:dc=\"\(Self.dc)\"><rdf:Bag xmlns:rdf=\"\(Self.rdf)\">\(list)</rdf:Bag></dc:subject>", into: descriptionForInsertion())
            }
        }
        return !removed.isEmpty || !additions.isEmpty
    }
    private func descriptionForInsertion() -> Element { descriptions.first ?? graph }
    private func insert(_ xml: String, into element: Element) {
        // RDF properties require a Description when none exists yet.
        let value = element === graph ? "<rdf:Description xmlns:rdf=\"\(Self.rdf)\" rdf:about=\"\">\(xml)</rdf:Description>" : xml
        if element.opening == element.closing {
            // Combine multiple insertions into a self-closing element.
            let range = (element.opening.upperBound - 2)..<element.opening.upperBound
            let closing = "</\(element.name)>"
            if let index = edits.firstIndex(where: { $0.0 == range }) {
                edits[index].1.insert(contentsOf: value.utf8, at: edits[index].1.count - closing.utf8.count)
            } else { edits.append((range, Data((">" + value + closing).utf8))) }
        } else { edits.append((element.closing.lowerBound..<element.closing.lowerBound, Data(value.utf8))) }
    }
    private func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\r", with: "&#13;")
    }
    var data: Data {
        var output = packet
        for (range, bytes) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            output.replaceSubrange(range, with: bytes)
        }
        return output + Data(repeating: 0, count: trailingZeros)
    }
}

extension FileFavorite {
    private struct Metadata {
        let format: FavoriteContainer.Format?
        let properties: NSDictionary
        let favorite: Bool
        let keywords: Set<String>

        init(_ source: CGImageSource?) {
            guard let source, CGImageSourceGetCount(source) > 0 else {
                format = nil; properties = [:]; favorite = false; keywords = []
                return
            }
            let type = CGImageSourceGetType(source).map { $0 as String }
            format = CGImageSourceGetCount(source) == 1 && CGImageSourceGetStatus(source) == .statusComplete
                ? type.flatMap(FavoriteContainer.Format.init(rawValue:)) : nil
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
            let iptcKey = kCGImagePropertyIPTCDictionary as String
            let keywordKey = kCGImagePropertyIPTCKeywords as String
            var iptc = properties[iptcKey] as? [String: Any] ?? [:]
            let keywords = iptc[keywordKey] as? [String] ?? (iptc[keywordKey] as? String).map { [$0] } ?? []
            let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
            let subject = xmp.flatMap { CGImageMetadataCopyTagWithPath($0, nil, "dc:subject" as CFString) }
            let values = subject.flatMap(CGImageMetadataTagCopyValue) as? [CGImageMetadataTag] ?? []
            self.keywords = Set(keywords + values.compactMap { CGImageMetadataTagCopyValue($0) as? String })
            favorite = self.keywords.contains(keyword)
            var comparable = properties
            // IPTC Keywords may be a synthesized view of XMP or legacy IPTC.
            // Both sets of unrelated keywords are protected by the container edit.
            iptc.removeValue(forKey: keywordKey)
            comparable[iptcKey] = iptc.isEmpty ? nil : iptc
            comparable.removeValue(forKey: kCGImagePropertyFileSize as String)
            self.properties = comparable as NSDictionary
        }
    }

    private static func isRAW(_ image: URL) -> Bool {
        UTType(filenameExtension: image.pathExtension)?.conforms(to: .rawImage) == true
    }

    static func load(_ image: URL) -> Snapshot {
        let embedded = Metadata(CGImageSourceCreateWithURL(image as CFURL, nil))
        return Snapshot(isFavorite: embedded.favorite, sessionOnly: isRAW(image) || embedded.format == nil)
    }

    /// Returns the verified new checksum for subsequent edits to the same source.
    static func write(_ favorite: Bool, to image: URL, expectedDigest: String) throws -> String {
        try edit(image, expectedDigest: expectedDigest) { original, source, format in
            guard let format else { throw StorageError.unsafe }
            if favorite && source.favorite { return (original, { _ in }) }
            let candidate = try FavoriteContainer.process(original, format: format, favorite: favorite).bytes
            return (candidate, { output in
                guard output.favorite == favorite else { throw StorageError.unsafe }
            })
        }
    }

    /// Read persisted keywords even for formats whose metadata cannot safely be edited.
    static func readKeywords(_ image: URL, expectedDigest: String) throws -> Set<String> {
        var coordinationError: NSError?
        var outcome: Result<Set<String>, Error>?
        NSFileCoordinator().coordinate(readingItemAt: image, error: &coordinationError) { coordinated in
            outcome = Result {
                try Task.checkCancellation()
                let data = try Data(contentsOf: coordinated)
                guard digest(data) == expectedDigest else { throw StorageError.changed }
                let metadata = Metadata(CGImageSourceCreateWithData(data as CFData, nil))
                guard !isRAW(coordinated), let format = metadata.format,
                      let container = try? FavoriteContainer.process(data, format: format) else { return metadata.keywords }
                let xmp = (try? FavoriteXMP(container.packet).keywords()) ?? []
                return metadata.keywords.union(xmp).union(container.legacyKeywords ?? [])
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw StorageError.verification }
        return try outcome.get()
    }

    static func writeGenres(adding: Set<String>, removing: Set<String>, to image: URL,
                            expectedDigest: String) throws -> (digest: String, inserted: Set<String>, existing: Set<String>) {
        var originalKeywords: Set<String>?
        let result = try editGenres(adding: adding, removing: removing, to: image,
                                    expectedDigest: expectedDigest, originalKeywords: &originalKeywords)
        return (result.digest, result.inserted, originalKeywords ?? [])
    }

    /// A normal review gets committed keywords, or the known original keywords if the edit failed.
    static func updateGenres(adding: Set<String>, removing: Set<String>, to image: URL, expectedDigest: String)
        throws -> (digest: String, keywords: Set<String>, failure: Error?) {
        if adding.isEmpty && removing.isEmpty {
            return (expectedDigest, try readKeywords(image, expectedDigest: expectedDigest), nil)
        }
        var originalKeywords: Set<String>?
        do {
            let result = try editGenres(adding: adding, removing: removing, to: image,
                                        expectedDigest: expectedDigest, originalKeywords: &originalKeywords)
            return (result.digest, result.keywords, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A provider can deny write coordination while still allowing a read.
            let keywords = try originalKeywords ?? readKeywords(image, expectedDigest: expectedDigest)
            return (expectedDigest, keywords, error)
        }
    }

    private static func editGenres(adding: Set<String>, removing: Set<String>, to image: URL,
                                   expectedDigest: String, originalKeywords: inout Set<String>?)
        throws -> (digest: String, inserted: Set<String>, keywords: Set<String>) {
        var inserted: Set<String> = []
        var verifiedKeywords: Set<String>?
        let digest = try edit(image, expectedDigest: expectedDigest) { original, source, format in
            originalKeywords = source.keywords
            guard let format else {
                guard adding.isSubset(of: source.keywords), source.keywords.isDisjoint(with: removing)
                else { throw StorageError.unsafe }
                return (original, { _ in })
            }
            let originalMetadata = try FavoriteContainer.process(original, format: format)
            originalKeywords = source.keywords.union(originalMetadata.legacyKeywords ?? [])
            let embedded = try Set(FavoriteXMP(originalMetadata.packet).keywords())
            let existing = source.keywords.union(embedded).union(originalMetadata.legacyKeywords ?? [])
            originalKeywords = existing
            inserted = adding.subtracting(existing)
            if inserted.isEmpty && removing.isDisjoint(with: existing) { return (original, { _ in }) }
            let candidate = try FavoriteContainer.process(original, format: format,
                genreAdditions: inserted, genreRemovals: removing).bytes
            let updated = try FavoriteContainer.process(candidate, format: format)
            let expected = embedded.subtracting(removing).union(inserted)
            guard try Set(FavoriteXMP(updated.packet).keywords()) == expected,
                  updated.legacyKeywords == originalMetadata.legacyKeywords?.subtracting(removing).union(inserted)
                    || updated.legacyKeywords == originalMetadata.legacyKeywords?.subtracting(removing)
                else { throw StorageError.verification }
            let independentlyStored = expected.union(updated.legacyKeywords ?? [])
            return (candidate, { output in
                let verified = output.keywords.union(independentlyStored)
                guard output.favorite == source.favorite,
                      existing.subtracting(removing).union(inserted).isSubset(of: verified),
                      verified.isDisjoint(with: removing) else { throw StorageError.verification }
                verifiedKeywords = verified
            })
        }
        return (digest, inserted, verifiedKeywords ?? originalKeywords ?? [])
    }

    private static func edit(_ image: URL, expectedDigest: String,
                             transform: (Data, Metadata, FavoriteContainer.Format?) throws -> (Data, (Metadata) throws -> Void)) throws -> String {
        var coordinationError: NSError?
        var outcome: Result<String, Error>?
        NSFileCoordinator().coordinate(writingItemAt: image, options: .forReplacing, error: &coordinationError) { coordinated in
            outcome = Result {
                try editCoordinated(coordinated, expectedDigest: expectedDigest, transform: transform)
            }
        }
        if let outcome { return try outcome.get() }
        if let coordinationError { throw coordinationError }
        throw StorageError.verification
    }

    private static func editCoordinated(_ image: URL, expectedDigest: String,
                                        transform: (Data, Metadata, FavoriteContainer.Format?) throws -> (Data, (Metadata) throws -> Void)) throws -> String {
        try Task.checkCancellation()
        let before = try fileStat(image)
        let original = try Data(contentsOf: image)
        guard digest(original) == expectedDigest else { throw StorageError.changed }
        let source = Metadata(CGImageSourceCreateWithData(original as CFData, nil))
        let format = isRAW(image) ? nil : source.format
        let (candidate, verify) = try transform(original, source, format)
        guard candidate != original else {
            try verify(source)
            return expectedDigest
        }

        guard before.st_mode & 0o222 != 0, FileManager.default.isWritableFile(atPath: image.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let manager = FileManager.default
        // Ask the system for a same-volume replacement directory. A sandbox
        // grant for the selected file doesn't extend to siblings.
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: image, create: true)
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent(image.lastPathComponent)
        try candidate.write(to: temporary, options: .withoutOverwriting)
        let updatedDigest = digest(candidate)
        guard try digestFile(temporary) == updatedDigest else { throw StorageError.verification }
        let output = Metadata(CGImageSourceCreateWithURL(temporary as CFURL, nil))
        guard output.format == format, output.properties == source.properties else { throw StorageError.unsafe }
        try verify(output)

        // Access metadata can change when the system opens a file. Capture the
        // version after reading and before copying its current attributes.
        guard try digestFile(image) == expectedDigest else { throw StorageError.changed }
        let metadataBaseline = try fileStat(image)
        guard metadataBaseline.st_dev == before.st_dev, metadataBaseline.st_ino == before.st_ino,
              metadataBaseline.st_mode == before.st_mode, metadataBaseline.st_uid == before.st_uid,
              metadataBaseline.st_gid == before.st_gid,
              metadataBaseline.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              metadataBaseline.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              metadataBaseline.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              metadataBaseline.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
        else { throw StorageError.changed }

        try publishReplacement(at: image, candidate: temporary, digest: updatedDigest,
                               baseline: metadataBaseline, matches: { try digestFile(image) == expectedDigest })
        return updatedDigest
    }

    static func publishReplacement(at image: URL, candidate temporary: URL, digest updatedDigest: String,
                                   baseline: stat, matches: () throws -> Bool) throws {
        guard sameContentsVersion(baseline, try fileStat(image)) else { throw StorageError.changed }
        // Copy POSIX metadata, ACL and extended attributes (including resource
        // forks) before publication. Refuse if the volume won't preserve them.
        let copyResult = image.withUnsafeFileSystemRepresentation { src in
            temporary.withUnsafeFileSystemRepresentation { dst -> Int32 in
                guard let src, let dst else { return -1 }
                return copyfile(src, dst, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW))
            }
        }
        guard copyResult == 0 else { throw posixError() }
        let ready = try fileStat(temporary)
        guard ready.st_dev == baseline.st_dev, ready.st_mode == baseline.st_mode,
              ready.st_uid == baseline.st_uid, ready.st_gid == baseline.st_gid,
              preservedFlags(ready) == preservedFlags(baseline) else { throw StorageError.attributes }
        let handle = try FileHandle(forReadingFrom: temporary)
        defer { try? handle.close() }
        try handle.synchronize()
        guard try digestFile(temporary) == updatedDigest else { throw StorageError.attributes }
        try commitIfCurrent(image, baseline: baseline, matches: matches) {
            let result = temporary.withUnsafeFileSystemRepresentation { src in
                image.withUnsafeFileSystemRepresentation { dst -> Int32 in
                    guard let src, let dst else { return -1 }
                    return rename(src, dst)
                }
            }
            guard result == 0 else { throw posixError() }
        }
    }

    // Coordination covers file presenters. The last stat narrows the window for
    // independent writers, since the filesystem operations take a path.
    static func commitIfCurrent(_ url: URL, baseline: stat, matches: () throws -> Bool,
                                commit: () throws -> Void) throws {
        guard sameContentsVersion(baseline, try fileStat(url)), try matches(),
              sameContentsVersion(baseline, try fileStat(url)) else { throw StorageError.changed }
        try Task.checkCancellation()
        try commit()
    }

    static func fileStat(_ url: URL) throws -> stat {
        var value = stat()
        guard url.isFileURL, url.withUnsafeFileSystemRepresentation({
            guard let path = $0 else { return -1 }
            return lstat(path, &value)
        }) == 0 else { throw posixError() }
        guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
              value.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
            throw StorageError.attributes
        }
        return value
    }

    private static func preservedFlags(_ attributes: stat) -> UInt32 {
        // The content update can set macOS’s document-ID tracking flag.
        attributes.st_flags & ~UInt32(UF_TRACKED)
    }

    private static func sameContentsVersion(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
            && a.st_mode == b.st_mode && a.st_uid == b.st_uid && a.st_gid == b.st_gid && preservedFlags(a) == preservedFlags(b)
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }


    private static func digestFile(_ url: URL) throws -> String {
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var hash = SHA256()
        while let bytes = try stream.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    enum StorageError: LocalizedError {
        case unsafe, changed, attributes, verification

        var errorDescription: String? {
            switch self {
            case .unsafe: "Framewise couldn’t verify a lossless metadata update for this image."
            case .changed: "The image changed while saving. Scan again before retrying."
            case .attributes: "Framewise couldn’t safely replace this file and preserve its attributes."
            case .verification: "The temporary file did not match the verified update. The original was left untouched."
            }
        }
    }
}
