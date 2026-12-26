import Contacts
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pairs a sanitized `CNContact` with whether it represents the user's "My Card" ("Me") record.
struct ContactRecord {
    let contact: CNContact
    let isMe: Bool

    init(contact: CNContact, isMe: Bool = false) {
        self.contact = contact
        self.isMe = isMe
    }
}

/// Errors thrown during local Contacts store operations.
enum ContactsServiceError: LocalizedError {
    case iCloudSyncEnabled
    case authorizationDenied(String)
    case localContainerCreationFailed
    case meCardUpdateFailed(String)

    var errorDescription: String? {
        switch self {
        case .iCloudSyncEnabled:
            return "Turn off iCloud contact syncing before running abctrl."
        case .authorizationDenied(let detail):
            return detail
        case .localContainerCreationFailed:
            return "Unable to locate or create the local contacts container."
        case .meCardUpdateFailed(let detail):
            return "Unable to update local My Card: \(detail)"
        }
    }
}

/// Manages interactions with macOS's `CNContactStore`.
final class ContactsStoreService {
    private let store = CNContactStore()

    private static let allFetchKeysExceptNote: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactTypeKey as CNKeyDescriptor,
        CNContactNamePrefixKey as CNKeyDescriptor,
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactMiddleNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactPreviousFamilyNameKey as CNKeyDescriptor,
        CNContactNameSuffixKey as CNKeyDescriptor,
        CNContactNicknameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactDepartmentNameKey as CNKeyDescriptor,
        CNContactJobTitleKey as CNKeyDescriptor,
        CNContactPhoneticGivenNameKey as CNKeyDescriptor,
        CNContactPhoneticMiddleNameKey as CNKeyDescriptor,
        CNContactPhoneticFamilyNameKey as CNKeyDescriptor,
        CNContactPhoneticOrganizationNameKey as CNKeyDescriptor,
        CNContactBirthdayKey as CNKeyDescriptor,
        CNContactNonGregorianBirthdayKey as CNKeyDescriptor,
        CNContactImageDataKey as CNKeyDescriptor,
        CNContactThumbnailImageDataKey as CNKeyDescriptor,
        CNContactImageDataAvailableKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactPostalAddressesKey as CNKeyDescriptor,
        CNContactUrlAddressesKey as CNKeyDescriptor,
        CNContactRelationsKey as CNKeyDescriptor,
        CNContactSocialProfilesKey as CNKeyDescriptor,
        CNContactInstantMessageAddressesKey as CNKeyDescriptor,
        CNContactDatesKey as CNKeyDescriptor
    ]

    // MARK: - iCloud Syncing Checks

    /// Checks system iCloud preferences (`MobileMeAccounts`) without prompting for Contacts TCC.
    static func isICloudContactsEnabledViaPreferences() -> Bool {
        if let suiteAccounts = UserDefaults(suiteName: "MobileMeAccounts")?.array(forKey: "Accounts") as? [[String: Any]],
           hasEnabledContactsService(in: suiteAccounts) {
            return true
        }

        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/MobileMeAccounts.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let accounts = plist["Accounts"] as? [[String: Any]],
           hasEnabledContactsService(in: accounts) {
            return true
        }

        return false
    }

    private static func hasEnabledContactsService(in accounts: [[String: Any]]) -> Bool {
        for account in accounts {
            guard let services = account["Services"] as? [[String: Any]] else { continue }
            for service in services {
                guard let serviceID = service["ServiceID"] as? String,
                      serviceID == "com.apple.Dataclass.Contacts" else {
                    continue
                }
                if let enabledBool = service["Enabled"] as? Bool, enabledBool {
                    return true
                }
                if let enabledNumber = service["Enabled"] as? NSNumber, enabledNumber.boolValue {
                    return true
                }
            }
        }
        return false
    }

    /// Checks `CNContactStore` containers if authorization is already granted.
    func checkICloudContainerIfAlreadyAuthorized() throws {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return
        }
        try verifyNoICloudContainer()
    }

    // MARK: - Authorization

    func ensureAuthorization() async throws {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        switch status {
        case .authorized:
            return
        case .notDetermined:
            let granted = try await store.requestAccess(for: .contacts)
            guard granted else {
                throw ContactsServiceError.authorizationDenied("Access to Contacts was denied.")
            }
        case .denied:
            throw ContactsServiceError.authorizationDenied(
                "Access to Contacts was denied. Grant access in System Settings > Privacy & Security > Contacts."
            )
        case .restricted:
            throw ContactsServiceError.authorizationDenied("Access to Contacts is restricted on this system.")
        @unknown default:
            throw ContactsServiceError.authorizationDenied("Contacts authorization status is unavailable.")
        }
    }

    private func verifyNoICloudContainer() throws {
        let containers = try store.containers(matching: nil)
        for container in containers where container.type == .cardDAV {
            if container.name.localizedCaseInsensitiveContains("icloud") || container.name == "Card" {
                throw ContactsServiceError.iCloudSyncEnabled
            }
        }
    }

    // MARK: - Local Pull & Push

    func pullLocalContacts() async throws -> [ContactRecord] {
        try await ensureAuthorization()
        try verifyNoICloudContainer()

        let containers = try store.containers(matching: nil)
        guard let localContainer = containers.first(where: { $0.type == .local }) else {
            return []
        }

        let unifiedMe = try? store.unifiedMeContactWithKeys(toFetch: [CNContactIdentifierKey as CNKeyDescriptor])

        let request = CNContactFetchRequest(keysToFetch: Self.allFetchKeysExceptNote)
        request.predicate = CNContact.predicateForContactsInContainer(withIdentifier: localContainer.identifier)
        request.unifyResults = false

        var results: [ContactRecord] = []
        try store.enumerateContacts(with: request) { contact, _ in
            let isMe = unifiedMe.map { me in
                me.identifier == contact.identifier || me.isUnifiedWithContact(withIdentifier: contact.identifier)
            } ?? false
            results.append(ContactRecord(contact: Self.copyContactWithoutNote(contact), isMe: isMe))
        }
        return results
    }

    func pushLocalContacts(_ inputRecords: [ContactRecord]) async throws {
        try await ensureAuthorization()
        try verifyNoICloudContainer()

        var containers = try store.containers(matching: nil)
        var localContainer = containers.first(where: { $0.type == .local })
        var dummyIdentifier: String?

        if localContainer == nil {
            let dummy = CNMutableContact()
            dummy.givenName = "Delete"
            dummy.familyName = "Me"
            dummy.phoneNumbers = [
                CNLabeledValue(label: CNLabelPhoneNumberMain, value: CNPhoneNumber(stringValue: "555-555-5555"))
            ]

            let createRequest = CNSaveRequest()
            createRequest.add(dummy, toContainerWithIdentifier: nil)
            try store.execute(createRequest)
            dummyIdentifier = dummy.identifier

            containers = try store.containers(matching: nil)
            localContainer = containers.first(where: { $0.type == .local })
            guard localContainer != nil else {
                throw ContactsServiceError.localContainerCreationFailed
            }
        } else if let existingContainer = localContainer {
            let deleteFetch = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
            deleteFetch.predicate = CNContact.predicateForContactsInContainer(withIdentifier: existingContainer.identifier)
            deleteFetch.unifyResults = false

            var existingContacts: [CNContact] = []
            try store.enumerateContacts(with: deleteFetch) { contact, _ in
                existingContacts.append(contact)
            }

            if !existingContacts.isEmpty {
                let deleteRequest = CNSaveRequest()
                for contact in existingContacts {
                    if let mutable = contact.mutableCopy() as? CNMutableContact {
                        deleteRequest.delete(mutable)
                    }
                }
                try store.execute(deleteRequest)
            }
        }

        guard let targetContainer = localContainer else {
            throw ContactsServiceError.localContainerCreationFailed
        }

        if !inputRecords.isEmpty {
            try insertContacts(inputRecords, intoContainerID: targetContainer.identifier, includeNote: false)
        }

        if let dummyID = dummyIdentifier {
            let fetchDummy = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
            fetchDummy.predicate = CNContact.predicateForContacts(withIdentifiers: [dummyID])
            fetchDummy.unifyResults = false

            var dummyContacts: [CNContact] = []
            try store.enumerateContacts(with: fetchDummy) { contact, _ in
                dummyContacts.append(contact)
            }

            if !dummyContacts.isEmpty {
                let cleanupRequest = CNSaveRequest()
                for dummyContact in dummyContacts {
                    if let mutable = dummyContact.mutableCopy() as? CNMutableContact {
                        cleanupRequest.delete(mutable)
                    }
                }
                try store.execute(cleanupRequest)
            }
        }
    }

    private func insertContacts(
        _ records: [ContactRecord],
        intoContainerID containerID: String,
        includeNote: Bool
    ) throws {
        let saveRequest = CNSaveRequest()
        var meIdentifier: String?
        for record in records {
            let mutable = Self.copyMutableContact(record.contact, includeNote: includeNote)
            if record.isMe && meIdentifier == nil {
                meIdentifier = mutable.identifier
            }
            saveRequest.add(mutable, toContainerWithIdentifier: containerID)
        }
        try store.execute(saveRequest)

        if let meIdentifier {
            try assignLocalMeCard(withIdentifier: meIdentifier)
        }
    }

    private func assignLocalMeCard(withIdentifier identifier: String) throws {
        let fetchRequest = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
        fetchRequest.predicate = CNContact.predicateForContacts(withIdentifiers: [identifier])
        fetchRequest.unifyResults = false

        var savedContact: CNContact?
        try store.enumerateContacts(with: fetchRequest) { contact, stop in
            savedContact = contact
            stop.pointee = true
        }
        guard let savedContact else {
            throw ContactsServiceError.meCardUpdateFailed("Unable to locate saved My Card contact.")
        }

        // 1. Try CNDataMapperContactStore's `setMeContact:error:` so contactsd updates immediately.
        var lastErrorDetail: String?
        let setMeSelector = NSSelectorFromString("setMeContact:error:")
        if store.responds(to: NSSelectorFromString("contactStores")),
           let childStores = store.value(forKey: "contactStores") as? [CNContactStore] {
            for childStore in childStores where childStore.responds(to: setMeSelector) {
                typealias SetMeIMP = @convention(c) (AnyObject, Selector, CNContact, UnsafeMutablePointer<NSError?>?) -> Bool
                if let methodIMP = class_getMethodImplementation(type(of: childStore), setMeSelector) {
                    let imp = unsafeBitCast(methodIMP, to: SetMeIMP.self)
                    var nsError: NSError?
                    if imp(childStore, setMeSelector, savedContact, &nsError) {
                        return
                    }
                    if let nsError {
                        lastErrorDetail = nsError.localizedDescription
                    }
                }
            }
        }

        // 2. Fallback to public AddressBook (`ABAddressBook.sharedAddressBook().setMe(...)`).
        dlopen("/System/Library/Frameworks/AddressBook.framework/AddressBook", RTLD_NOW)
        if let abClass = NSClassFromString("ABAddressBook") as? NSObject.Type,
           let sharedAB = abClass.perform(NSSelectorFromString("sharedAddressBook"))?.takeUnretainedValue() as? NSObject {
            let candidateIDs = [
                savedContact.identifier,
                savedContact.identifier.split(separator: ":").first.map(String.init) ?? savedContact.identifier
            ]
            for uid in candidateIDs {
                if let person = sharedAB.perform(NSSelectorFromString("recordForUniqueId:"), with: uid)?.takeUnretainedValue() {
                    _ = sharedAB.perform(NSSelectorFromString("setMe:"), with: person)
                    let saveSel = NSSelectorFromString("save")
                    if let saveIMP = class_getMethodImplementation(type(of: sharedAB), saveSel) {
                        typealias SaveIMP = @convention(c) (AnyObject, Selector) -> Bool
                        let fn = unsafeBitCast(saveIMP, to: SaveIMP.self)
                        if fn(sharedAB, saveSel) {
                            return
                        }
                    }
                }
            }
        }

        throw ContactsServiceError.meCardUpdateFailed(lastErrorDetail ?? "Permission or system error.")
    }

    // MARK: - vCard & Contact Copying Helpers

    static func vCardZipEntries(from records: [ContactRecord]) throws -> [ZipEntry] {
        var usedNames: [String: Int] = [:]
        let hasMeCard = records.contains(where: { $0.isMe })
        if hasMeCard {
            // Reserve `MyCard.vcf` exclusively for the designated My Card contact.
            usedNames["MyCard"] = 1
        }

        var entries: [ZipEntry] = []
        var assignedMyCard = false

        for record in records {
            let cleanContact = copyContactWithoutNote(record.contact)
            let vCardData = try vCardData(for: cleanContact)

            let fileName: String
            if record.isMe && !assignedMyCard {
                assignedMyCard = true
                fileName = "MyCard.vcf"
            } else {
                let baseName = sanitizedFileBaseName(for: cleanContact)
                let count = (usedNames[baseName] ?? 0) + 1
                usedNames[baseName] = count
                fileName = count == 1 ? "\(baseName).vcf" : "\(baseName) (\(count)).vcf"
            }

            entries.append(ZipEntry(path: fileName, data: vCardData))
        }

        return entries
    }

    static func copyRecordWithoutNote(_ record: ContactRecord) -> ContactRecord {
        ContactRecord(contact: copyContactWithoutNote(record.contact), isMe: record.isMe)
    }

    /// Serializes a contact to vCard 3.0 data (without notes), preserving `imageData` as a `PHOTO` property.
    static func vCardData(for contact: CNContact, maxTotalBytes: Int? = nil) throws -> Data {
        let cleanContact = copyContactWithoutNote(contact)
        let baseData = try CNContactVCardSerialization.data(with: [cleanContact])

        guard cleanContact.isKeyAvailable(CNContactImageDataKey),
              let imageData = cleanContact.imageData,
              !imageData.isEmpty else {
            return baseData
        }

        return injectPhoto(imageData, into: baseData, maxTotalBytes: maxTotalBytes)
    }

    /// Extracts an inline or `data:`-URI `PHOTO` payload from raw vCard bytes, or returns an external URI string.
    static func extractVCardPhoto(from vCardData: Data) -> (inlineData: Data?, externalURLString: String?) {
        guard let rawText = String(data: vCardData, encoding: .utf8) ?? String(data: vCardData, encoding: .isoLatin1) else {
            return (nil, nil)
        }

        // Unfold RFC 2426 / 6350 continuation lines (CRLF/LF followed by single space or tab).
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n ", with: "")
            .replacingOccurrences(of: "\n\t", with: "")

        for line in normalized.components(separatedBy: "\n") {
            guard let colonIndex = firstUnquotedColon(in: line) else { continue }
            let header = String(line[..<colonIndex])
            let propName = header.split(separator: ";", maxSplits: 1).first.map(String.init) ?? header
            let baseName = propName.split(separator: ".").last.map(String.init) ?? propName
            guard baseName.caseInsensitiveCompare("PHOTO") == .orderedSame else { continue }

            let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }

            if value.lowercased().hasPrefix("data:"),
               let base64Range = value.range(of: ";base64,", options: .caseInsensitive) {
                let b64 = String(value[base64Range.upperBound...])
                if let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !decoded.isEmpty {
                    return (decoded, nil)
                }
            }

            let lowerHeader = header.lowercased()
            if lowerHeader.contains("encoding=b") || lowerHeader.contains("encoding=base64") || lowerHeader.contains("base64") {
                if let decoded = Data(base64Encoded: value, options: .ignoreUnknownCharacters), !decoded.isEmpty {
                    return (decoded, nil)
                }
            }

            let unescapedValue = unescapeVCardURI(value)
            let lowerValue = unescapedValue.lowercased()
            if lowerHeader.contains("value=uri") ||
               lowerValue.hasPrefix("http://") ||
               lowerValue.hasPrefix("https://") ||
               lowerValue.hasPrefix("file://") {
                return (nil, unescapedValue)
            }

            let compactBase64 = value.filter { !$0.isWhitespace && !$0.isNewline }
            if !compactBase64.isEmpty,
               let decoded = Data(base64Encoded: compactBase64),
               !decoded.isEmpty {
                return (decoded, nil)
            }

            if lowerValue.hasPrefix("/") {
                return (nil, unescapedValue)
            }

            return (nil, unescapedValue)
        }

        return (nil, nil)
    }

    static func attachImageData(_ imageData: Data, to contact: CNContact) -> CNContact {
        let mutable = copyMutableContact(contact, includeNote: false)
        applyImageData(imageData, to: mutable)
        return (mutable.copy() as? CNContact) ?? contact
    }

    private static func injectPhoto(_ imageData: Data, into vCardData: Data, maxTotalBytes: Int?) -> Data {
        guard var text = String(data: vCardData, encoding: .utf8) else {
            return vCardData
        }

        if hasProperty(named: "PHOTO", in: text) {
            if let maxTotalBytes, vCardData.count > maxTotalBytes {
                text = removeProperty(named: "PHOTO", from: text)
            } else {
                return vCardData
            }
        }

        guard let endRange = text.range(of: "END:VCARD", options: [.backwards, .caseInsensitive]) else {
            return vCardData
        }

        let preparedData = prepareImageDataForVCard(
            imageData,
            baseCardByteCount: text.utf8.count,
            maxTotalBytes: maxTotalBytes
        )
        let imageType = vCardImageType(for: preparedData) ?? "JPEG"
        let base64 = preparedData.base64EncodedString()
        let rawLine = "PHOTO;ENCODING=b;TYPE=\(imageType):\(base64)"
        let foldedLine = foldVCardLine(rawLine) + "\r\n"

        text.insert(contentsOf: foldedLine, at: endRange.lowerBound)
        return Data(text.utf8)
    }

    static func splitVCards(from data: Data) -> [Data] {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return []
        }

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var cards: [Data] = []
        var currentLines: [String]?

        for line in normalized.components(separatedBy: "\n") {
            let trimmedUpper = line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if trimmedUpper == "BEGIN:VCARD" {
                currentLines = [line]
            } else if var lines = currentLines {
                lines.append(line)
                if trimmedUpper == "END:VCARD" {
                    let block = lines.joined(separator: "\r\n") + "\r\n"
                    cards.append(Data(block.utf8))
                    currentLines = nil
                } else {
                    currentLines = lines
                }
            }
        }

        return cards
    }

    static func hasProperty(named propertyName: String, in vCardText: String) -> Bool {
        let unfolded = vCardText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n ", with: "")
            .replacingOccurrences(of: "\n\t", with: "")

        for line in unfolded.components(separatedBy: "\n") {
            guard let colonIndex = firstUnquotedColon(in: line) else { continue }
            let header = String(line[..<colonIndex])
            let propName = header.split(separator: ";", maxSplits: 1).first.map(String.init) ?? header
            let baseName = propName.split(separator: ".").last.map(String.init) ?? propName
            if baseName.caseInsensitiveCompare(propertyName) == .orderedSame {
                return true
            }
        }
        return false
    }

    private static func removeProperty(named propertyName: String, from vCardText: String) -> String {
        let normalized = vCardText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var keptLines: [String] = []
        var skippingContinuations = false

        for line in normalized.components(separatedBy: "\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if !skippingContinuations {
                    keptLines.append(line)
                }
                continue
            }

            if let colonIndex = firstUnquotedColon(in: line) {
                let header = String(line[..<colonIndex])
                let propName = header.split(separator: ";", maxSplits: 1).first.map(String.init) ?? header
                let baseName = propName.split(separator: ".").last.map(String.init) ?? propName
                if baseName.caseInsensitiveCompare(propertyName) == .orderedSame {
                    skippingContinuations = true
                    continue
                }
            }

            skippingContinuations = false
            keptLines.append(line)
        }

        return keptLines.joined(separator: "\r\n")
    }

    private static func firstUnquotedColon(in line: String) -> String.Index? {
        var inQuotes = false
        var index = line.startIndex
        while index < line.endIndex {
            let ch = line[index]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == ":" && !inQuotes {
                return index
            }
            index = line.index(after: index)
        }
        return nil
    }

    private static func unescapeVCardURI(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\:", with: ":")
            .replacingOccurrences(of: "\\,", with: ",")
            .replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func vCardImageType(for data: Data) -> String? {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            return "JPEG"
        }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            return "PNG"
        }
        if data.starts(with: [0x47, 0x49, 0x46, 0x38]) {
            return "GIF"
        }
        if data.starts(with: [0x42, 0x4D]) {
            return "BMP"
        }
        if data.starts(with: [0x49, 0x49, 0x2A, 0x00]) || data.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return "TIFF"
        }
        return nil
    }

    private static let thumbnailMaxPixelSize = 512

    /// Populates `imageData` along with `thumbnailImageData`, `cropRect`, and `imageType` so
    /// Contacts.app and `CNAvatarImageRenderer` / `ContactsUICore` display the contact photo
    /// instead of falling back to a monogram.
    static func applyImageData(
        _ rawImageData: Data,
        existingThumbnailData: Data? = nil,
        existingCropRect: CGRect? = nil,
        existingImageType: String? = nil,
        to mutable: CNMutableContact
    ) {
        let normalizedFullData = normalizedLocalImageData(rawImageData)
        mutable.imageData = normalizedFullData

        let resolvedCropRect: CGRect
        if let existingCropRect, !existingCropRect.isNull, !existingCropRect.isEmpty {
            resolvedCropRect = existingCropRect
        } else {
            resolvedCropRect = defaultCenteredSquareCropRect(for: normalizedFullData)
        }

        let resolvedThumbnailData: Data
        if let existingThumbnailData, !existingThumbnailData.isEmpty {
            resolvedThumbnailData = existingThumbnailData
        } else if isCompactSquareUprightJPEG(normalizedFullData, maxPixelSize: thumbnailMaxPixelSize) {
            resolvedThumbnailData = normalizedFullData
        } else {
            resolvedThumbnailData = makeSquareThumbnailJPEG(from: normalizedFullData, cropRect: resolvedCropRect)
                ?? normalizedFullData
        }

        mutable.setValue(resolvedThumbnailData, forKey: "thumbnailImageData")
        if !resolvedCropRect.isNull && !resolvedCropRect.isEmpty {
            mutable.setValue(NSValue(rect: resolvedCropRect), forKey: "cropRect")
        }
        let resolvedImageType = (existingImageType?.isEmpty == false) ? existingImageType! : "AVATAR"
        mutable.setValue(resolvedImageType, forKey: "imageType")
    }

    private static func orientedImageProperties(for data: Data) -> (width: CGFloat, height: CGFloat, orientation: UInt32)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        if (5...8).contains(orientation) {
            return (height, width, orientation)
        }
        return (width, height, orientation)
    }

    private static func isCompactSquareUprightJPEG(_ data: Data, maxPixelSize: Int) -> Bool {
        guard vCardImageType(for: data) == "JPEG",
              let info = orientedImageProperties(for: data) else {
            return false
        }
        return info.orientation == 1 && info.width == info.height && Int(info.width) <= maxPixelSize
    }

    private static func defaultCenteredSquareCropRect(for data: Data) -> CGRect {
        guard let info = orientedImageProperties(for: data) else {
            return .zero
        }
        let side = floor(min(info.width, info.height))
        guard side > 0 else { return .zero }
        let originX = floor((info.width - side) / 2.0)
        let originY = floor((info.height - side) / 2.0)
        return CGRect(x: originX, y: originY, width: side, height: side)
    }

    private static func makeSquareThumbnailJPEG(from data: Data, cropRect: CGRect) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize * 2
        ]
        guard let orientedImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let imgWidth = CGFloat(orientedImage.width)
        let imgHeight = CGFloat(orientedImage.height)
        let croppedImage: CGImage
        if let origInfo = orientedImageProperties(for: data),
           origInfo.width > 0, origInfo.height > 0,
           !cropRect.isNull, !cropRect.isEmpty,
           (cropRect.width < origInfo.width || cropRect.height < origInfo.height) {
            let scaleX = imgWidth / origInfo.width
            let scaleY = imgHeight / origInfo.height
            let scaledRect = CGRect(
                x: cropRect.origin.x * scaleX,
                y: cropRect.origin.y * scaleY,
                width: cropRect.width * scaleX,
                height: cropRect.height * scaleY
            ).integral.intersection(CGRect(x: 0, y: 0, width: imgWidth, height: imgHeight))
            croppedImage = (!scaledRect.isEmpty ? orientedImage.cropping(to: scaledRect) : nil) ?? orientedImage
        } else {
            croppedImage = orientedImage
        }

        let maxDim = max(croppedImage.width, croppedImage.height)
        guard maxDim > 0 else { return nil }
        let finalSide = min(maxDim, thumbnailMaxPixelSize)
        let targetWidth = croppedImage.width >= croppedImage.height
            ? finalSide
            : max(1, Int(round(CGFloat(finalSide) * CGFloat(croppedImage.width) / CGFloat(croppedImage.height))))
        let targetHeight = croppedImage.height >= croppedImage.width
            ? finalSide
            : max(1, Int(round(CGFloat(finalSide) * CGFloat(croppedImage.height) / CGFloat(croppedImage.width))))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        context.interpolationQuality = .high
        context.draw(croppedImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let finalImage = context.makeImage() else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(destination, finalImage, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    private static func normalizedLocalImageData(_ data: Data) -> Data {
        if let type = vCardImageType(for: data), ["JPEG", "PNG", "GIF", "TIFF"].contains(type) {
            return data
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let uti = CGImageSourceGetType(source) as String?,
           uti == UTType.heic.identifier || uti == UTType.jpeg.identifier || uti == UTType.png.identifier || uti == UTType.tiff.identifier || uti == UTType.gif.identifier {
            return data
        }
        return encodeAsJPEG(data, maxPixelSize: nil, quality: 0.9) ?? data
    }

    private static func prepareImageDataForVCard(
        _ data: Data,
        baseCardByteCount: Int,
        maxTotalBytes: Int?
    ) -> Data {
        let iCloudSupportedTypes: Set<String> = ["JPEG", "PNG", "GIF", "BMP"]
        var working = data

        // Convert unsupported formats (e.g. TIFF, HEIC, WebP) to JPEG for vCard/iCloud compatibility.
        if let detected = vCardImageType(for: working), iCloudSupportedTypes.contains(detected) {
            // Keep supported image bytes if size fits.
        } else {
            working = encodeAsJPEG(working, maxPixelSize: 1024, quality: 0.88) ?? working
        }

        guard let maxTotalBytes else {
            return working
        }

        func estimatedVCardSize(for imgData: Data) -> Int {
            let b64Len = ((imgData.count + 2) / 3) * 4
            let foldingLines = max(0, (32 + b64Len) / 74)
            return baseCardByteCount + 36 + b64Len + foldingLines * 3
        }

        if estimatedVCardSize(for: working) <= maxTotalBytes && working.count <= 220 * 1024 {
            return working
        }

        let candidateSizes = [1024, 768, 640, 512, 384, 256, 192]
        let candidateQualities: [CGFloat] = [0.82, 0.68, 0.54, 0.4]
        var smallestAttempt = working

        for maxDim in candidateSizes {
            for quality in candidateQualities {
                if let compressed = encodeAsJPEG(data, maxPixelSize: maxDim, quality: quality) {
                    if compressed.count < smallestAttempt.count {
                        smallestAttempt = compressed
                    }
                    if estimatedVCardSize(for: compressed) <= maxTotalBytes && compressed.count <= 220 * 1024 {
                        return compressed
                    }
                }
            }
        }

        return smallestAttempt
    }

    private static func encodeAsJPEG(_ data: Data, maxPixelSize: Int?, quality: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }

        let cgImage: CGImage?
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }

        guard let cgImage else { return nil }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    private static func foldVCardLine(_ line: String) -> String {
        var result = ""
        var index = line.startIndex
        var isFirstSegment = true

        while index < line.endIndex {
            let maxLength = isFirstSegment ? 75 : 74
            let nextIndex = line.index(index, offsetBy: maxLength, limitedBy: line.endIndex) ?? line.endIndex
            if isFirstSegment {
                result += line[index..<nextIndex]
                isFirstSegment = false
            } else {
                result += "\r\n " + line[index..<nextIndex]
            }
            index = nextIndex
        }

        return result
    }

    static func copyContactWithoutNote(_ source: CNContact) -> CNContact {
        let mutable = copyMutableContact(source, includeNote: false)
        return (mutable.copy() as? CNContact) ?? source
    }

    static func copyMutableContact(_ source: CNContact, includeNote: Bool) -> CNMutableContact {
        let mutable = CNMutableContact()

        if source.isKeyAvailable(CNContactTypeKey) {
            mutable.contactType = source.contactType
        }
        if source.isKeyAvailable(CNContactNamePrefixKey) { mutable.namePrefix = source.namePrefix }
        if source.isKeyAvailable(CNContactGivenNameKey) { mutable.givenName = source.givenName }
        if source.isKeyAvailable(CNContactMiddleNameKey) { mutable.middleName = source.middleName }
        if source.isKeyAvailable(CNContactFamilyNameKey) { mutable.familyName = source.familyName }
        if source.isKeyAvailable(CNContactPreviousFamilyNameKey) { mutable.previousFamilyName = source.previousFamilyName }
        if source.isKeyAvailable(CNContactNameSuffixKey) { mutable.nameSuffix = source.nameSuffix }
        if source.isKeyAvailable(CNContactNicknameKey) { mutable.nickname = source.nickname }

        if source.isKeyAvailable(CNContactOrganizationNameKey) { mutable.organizationName = source.organizationName }
        if source.isKeyAvailable(CNContactDepartmentNameKey) { mutable.departmentName = source.departmentName }
        if source.isKeyAvailable(CNContactJobTitleKey) { mutable.jobTitle = source.jobTitle }

        if source.isKeyAvailable(CNContactPhoneticGivenNameKey) { mutable.phoneticGivenName = source.phoneticGivenName }
        if source.isKeyAvailable(CNContactPhoneticMiddleNameKey) { mutable.phoneticMiddleName = source.phoneticMiddleName }
        if source.isKeyAvailable(CNContactPhoneticFamilyNameKey) { mutable.phoneticFamilyName = source.phoneticFamilyName }
        if source.isKeyAvailable(CNContactPhoneticOrganizationNameKey) {
            mutable.phoneticOrganizationName = source.phoneticOrganizationName
        }

        if includeNote, source.isKeyAvailable(CNContactNoteKey) {
            mutable.note = source.note
        }

        let existingThumbnailData: Data?
        if source.isKeyAvailable(CNContactThumbnailImageDataKey),
           let thumbData = source.thumbnailImageData,
           !thumbData.isEmpty {
            existingThumbnailData = thumbData
        } else {
            existingThumbnailData = nil
        }

        let existingCropRect: CGRect?
        if source.isKeyAvailable("cropRect"),
           let cropValue = source.value(forKey: "cropRect") as? NSValue,
           !cropValue.rectValue.isNull,
           !cropValue.rectValue.isEmpty {
            existingCropRect = cropValue.rectValue
        } else {
            existingCropRect = nil
        }

        let existingImageType: String?
        if source.isKeyAvailable("imageType"),
           let imageType = source.value(forKey: "imageType") as? String,
           !imageType.isEmpty {
            existingImageType = imageType
        } else {
            existingImageType = nil
        }

        if source.isKeyAvailable(CNContactImageDataKey),
           let imageData = source.imageData,
           !imageData.isEmpty {
            applyImageData(
                imageData,
                existingThumbnailData: existingThumbnailData,
                existingCropRect: existingCropRect,
                existingImageType: existingImageType,
                to: mutable
            )
        } else if let existingThumbnailData {
            applyImageData(
                existingThumbnailData,
                existingThumbnailData: existingThumbnailData,
                existingCropRect: existingCropRect,
                existingImageType: existingImageType,
                to: mutable
            )
        }

        if source.isKeyAvailable(CNContactPhoneNumbersKey) { mutable.phoneNumbers = source.phoneNumbers }
        if source.isKeyAvailable(CNContactEmailAddressesKey) { mutable.emailAddresses = source.emailAddresses }
        if source.isKeyAvailable(CNContactPostalAddressesKey) { mutable.postalAddresses = source.postalAddresses }
        if source.isKeyAvailable(CNContactUrlAddressesKey) { mutable.urlAddresses = source.urlAddresses }
        if source.isKeyAvailable(CNContactRelationsKey) { mutable.contactRelations = source.contactRelations }
        if source.isKeyAvailable(CNContactSocialProfilesKey) { mutable.socialProfiles = source.socialProfiles }
        if source.isKeyAvailable(CNContactInstantMessageAddressesKey) {
            mutable.instantMessageAddresses = source.instantMessageAddresses
        }

        if source.isKeyAvailable(CNContactBirthdayKey),
           let birthday = source.birthday,
           birthday.month != nil, birthday.day != nil {
            mutable.birthday = birthday
        }

        if source.isKeyAvailable(CNContactNonGregorianBirthdayKey),
           let altBirthday = source.nonGregorianBirthday,
           altBirthday.month != nil, altBirthday.day != nil {
            mutable.nonGregorianBirthday = altBirthday
        }

        if source.isKeyAvailable(CNContactDatesKey) {
            mutable.dates = source.dates.filter { labeled in
                let comps = labeled.value as DateComponents
                return comps.month != nil && comps.day != nil
            }
        }

        return mutable
    }

    private static func sanitizedFileBaseName(for contact: CNContact) -> String {
        let nameParts = [
            contact.namePrefix,
            contact.givenName,
            contact.middleName,
            contact.familyName,
            contact.nameSuffix
        ].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var rawName = nameParts.joined(separator: " ")
        if rawName.isEmpty {
            rawName = contact.organizationName
        }
        if rawName.isEmpty {
            rawName = contact.nickname
        }
        if rawName.isEmpty, let email = contact.emailAddresses.first?.value as String? {
            rawName = email
        }
        if rawName.isEmpty {
            rawName = "Contact"
        }

        let invalidChars = CharacterSet(charactersIn: "/\\:?%*|\"<>")
            .union(.controlCharacters)
        let sanitized = rawName
            .components(separatedBy: invalidChars)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return sanitized.isEmpty ? "Contact" : sanitized
    }
}
