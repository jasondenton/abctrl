import Contacts
import Foundation

/// Errors thrown while loading contact records from an input path.
enum InputReaderError: LocalizedError {
    case pathNotFound(String)
    case unsupportedInputFormat(String)
    case vCardParseFailed(String, Error)

    var errorDescription: String? {
        switch self {
        case .pathNotFound(let path):
            return "Input path does not exist: '\(path)'."
        case .unsupportedInputFormat(let path):
            return "Unsupported input format at '\(path)'. Expected a .abbu directory, a directory of .vcf files, or a .zip archive."
        case .vCardParseFailed(let source, let underlying):
            return "Failed to parse vCard data from '\(source)': \(underlying.localizedDescription)"
        }
    }
}

/// Loads contacts from `.abbu` archives, directories of `.vcf` files, or in-memory `.zip` archives.
enum InputReader {
    static func readContacts(from inputURL: URL) throws -> [ContactRecord] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: inputURL.path, isDirectory: &isDirectory) else {
            throw InputReaderError.pathNotFound(inputURL.path)
        }

        if isDirectory.boolValue {
            if inputURL.lastPathComponent.lowercased().hasSuffix(".abbu") {
                return try ABBUReader.readContacts(from: inputURL)
                    .map(ContactsStoreService.copyRecordWithoutNote)
            }
            return try readContactsFromVCFDirectory(inputURL)
        }

        let lowerName = inputURL.lastPathComponent.lowercased()
        if lowerName.hasSuffix(".zip") {
            return try readContactsFromZipFile(inputURL)
        }
        if lowerName.hasSuffix(".vcf") {
            let data = try Data(contentsOf: inputURL)
            return try parseVCardData(
                data,
                sourceName: inputURL.lastPathComponent,
                baseDirectory: inputURL.deletingLastPathComponent()
            )
        }

        throw InputReaderError.unsupportedInputFormat(inputURL.path)
    }

    private static func readContactsFromVCFDirectory(_ directoryURL: URL) throws -> [ContactRecord] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw InputReaderError.pathNotFound(directoryURL.path)
        }

        var vcfURLs: [URL] = []
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            if fileURL.lastPathComponent.lowercased().hasSuffix(".vcf") {
                vcfURLs.append(fileURL)
            }
        }

        vcfURLs.sort { $0.path < $1.path }

        var contacts: [ContactRecord] = []
        for vcfURL in vcfURLs {
            let data = try Data(contentsOf: vcfURL)
            let parsed = try parseVCardData(
                data,
                sourceName: vcfURL.path,
                baseDirectory: vcfURL.deletingLastPathComponent()
            )
            contacts.append(contentsOf: parsed)
        }
        return contacts
    }

    private static func readContactsFromZipFile(_ zipURL: URL) throws -> [ContactRecord] {
        let archiveData = try Data(contentsOf: zipURL)
        let entries = try ZipArchive.readEntries(from: archiveData)
        let entriesByLowerPath = Dictionary(
            entries.map { ($0.path.lowercased(), $0.data) },
            uniquingKeysWith: { first, _ in first }
        )

        let vcfEntries = entries
            .filter { $0.path.lowercased().hasSuffix(".vcf") }
            .sorted { $0.path < $1.path }

        var contacts: [ContactRecord] = []
        for entry in vcfEntries {
            let parsed = try parseVCardData(
                entry.data,
                sourceName: entry.path,
                zipEntriesByLowerPath: entriesByLowerPath
            )
            contacts.append(contentsOf: parsed)
        }
        return contacts
    }

    private static func isMyCardSource(_ sourceName: String) -> Bool {
        let lastComponent = (sourceName as NSString).lastPathComponent
        return lastComponent.caseInsensitiveCompare("MyCard.vcf") == .orderedSame
    }

    private static func parseVCardData(
        _ data: Data,
        sourceName: String,
        baseDirectory: URL? = nil,
        zipEntriesByLowerPath: [String: Data]? = nil
    ) throws -> [ContactRecord] {
        do {
            let blocks = ContactsStoreService.splitVCards(from: data)
            let chunks = blocks.count > 1 ? blocks : [data]
            let isMeFile = isMyCardSource(sourceName)

            var results: [ContactRecord] = []
            for chunk in chunks {
                let parsed = try CNContactVCardSerialization.contacts(with: chunk)
                let fallbackPhotoData: Data?
                if parsed.count == 1 {
                    let extracted = ContactsStoreService.extractVCardPhoto(from: chunk)
                    if let inline = extracted.inlineData {
                        fallbackPhotoData = inline
                    } else if let uri = extracted.externalURLString {
                        fallbackPhotoData = resolveLocalPhotoData(
                            uri,
                            sourcePath: sourceName,
                            baseDirectory: baseDirectory,
                            zipEntriesByLowerPath: zipEntriesByLowerPath
                        )
                    } else {
                        fallbackPhotoData = nil
                    }
                } else {
                    fallbackPhotoData = nil
                }

                for contact in parsed {
                    var clean = ContactsStoreService.copyContactWithoutNote(contact)
                    let hasImage = clean.isKeyAvailable(CNContactImageDataKey) && !(clean.imageData?.isEmpty ?? true)
                    if !hasImage, let fallbackPhotoData {
                        clean = ContactsStoreService.attachImageData(fallbackPhotoData, to: clean)
                    }
                    let isMe = isMeFile && results.isEmpty
                    results.append(ContactRecord(contact: clean, isMe: isMe))
                }
            }
            return results
        } catch {
            throw InputReaderError.vCardParseFailed(sourceName, error)
        }
    }

    private static func resolveLocalPhotoData(
        _ uriString: String,
        sourcePath: String,
        baseDirectory: URL?,
        zipEntriesByLowerPath: [String: Data]?
    ) -> Data? {
        let lower = uriString.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return nil
        }

        if let zipEntriesByLowerPath {
            let cleaned = uriString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let direct = zipEntriesByLowerPath[cleaned.lowercased()], !direct.isEmpty {
                return direct
            }
            let parent = (sourcePath as NSString).deletingLastPathComponent
            if !parent.isEmpty {
                let joined = (parent as NSString).appendingPathComponent(cleaned)
                if let sibling = zipEntriesByLowerPath[joined.lowercased()], !sibling.isEmpty {
                    return sibling
                }
            }
        }

        if lower.hasPrefix("file://"),
           let fileURL = URL(string: uriString),
           fileURL.isFileURL,
           let data = try? Data(contentsOf: fileURL),
           !data.isEmpty {
            return data
        }

        if uriString.hasPrefix("/") {
            let absoluteURL = URL(fileURLWithPath: uriString)
            if let data = try? Data(contentsOf: absoluteURL), !data.isEmpty {
                return data
            }
        }

        if let baseDirectory {
            let relativeURL = baseDirectory.appendingPathComponent(uriString)
            if let data = try? Data(contentsOf: relativeURL), !data.isEmpty {
                return data
            }
        }

        return nil
    }
}
