import Contacts
import Foundation
import SQLite3

/// Errors thrown while reading Apple's native `.abbu` contact archive directory.
enum ABBUReaderError: LocalizedError {
    case invalidBundle(String)
    case sqliteError(String)

    var errorDescription: String? {
        switch self {
        case .invalidBundle(let detail):
            return "Invalid .abbu contact archive: \(detail)"
        case .sqliteError(let detail):
            return "Failed to read AddressBook database: \(detail)"
        }
    }
}

/// Reads contacts from Apple's native `.abbu` archive directory format.
enum ABBUReader {
    static func readContacts(from abbuURL: URL) throws -> [ContactRecord] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: abbuURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ABBUReaderError.invalidBundle("'\(abbuURL.path)' is not a directory.")
        }

        // Collect the root bundle directory and any Sources/<UUID> subdirectories.
        var storeDirectories: [URL] = [abbuURL]
        let sourcesURL = abbuURL.appendingPathComponent("Sources", isDirectory: true)
        if fm.fileExists(atPath: sourcesURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
            let children = try fm.contentsOfDirectory(
                at: sourcesURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for child in children {
                let values = try child.resourceValues(forKeys: [.isDirectoryKey])
                if values.isDirectory == true {
                    storeDirectories.append(child)
                }
            }
        }

        var foundAnyStoreStructure = false
        var allContacts: [ContactRecord] = []
        let rootImagesURL = abbuURL.appendingPathComponent("Images", isDirectory: true)
        let rootExternalDataURL = abbuURL
            .appendingPathComponent(".AddressBook-v22_SUPPORT", isDirectory: true)
            .appendingPathComponent("_EXTERNAL_DATA", isDirectory: true)

        for storeDir in storeDirectories {
            let dbURL = storeDir.appendingPathComponent("AddressBook-v22.abcddb")
            let metadataURL = storeDir.appendingPathComponent("Metadata", isDirectory: true)
            let storeImagesURL = storeDir.appendingPathComponent("Images", isDirectory: true)
            let imageDirectories = storeImagesURL.standardizedFileURL == rootImagesURL.standardizedFileURL
                ? [storeImagesURL]
                : [storeImagesURL, rootImagesURL]
            let storeExternalDataURL = storeDir
                .appendingPathComponent(".AddressBook-v22_SUPPORT", isDirectory: true)
                .appendingPathComponent("_EXTERNAL_DATA", isDirectory: true)
            let externalDataDirectories = storeExternalDataURL.standardizedFileURL == rootExternalDataURL.standardizedFileURL
                ? [storeExternalDataURL]
                : [storeExternalDataURL, rootExternalDataURL]

            let hasDB = fm.fileExists(atPath: dbURL.path)
            var metadataIsDir: ObjCBool = false
            let hasMetadata = fm.fileExists(atPath: metadataURL.path, isDirectory: &metadataIsDir) && metadataIsDir.boolValue

            if hasDB || hasMetadata {
                foundAnyStoreStructure = true
            }

            if hasDB {
                let dbContacts = try readContactsFromSQLite(
                    dbURL: dbURL,
                    imageDirectories: imageDirectories,
                    externalDataDirectories: externalDataDirectories
                )
                if !dbContacts.isEmpty {
                    allContacts.append(contentsOf: dbContacts)
                    continue
                }
            }

            if hasMetadata {
                let plistContacts = try readContactsFromMetadata(metadataURL: metadataURL, imageDirectories: imageDirectories)
                allContacts.append(contentsOf: plistContacts)
            }
        }

        guard foundAnyStoreStructure else {
            throw ABBUReaderError.invalidBundle("No AddressBook database or Metadata directory found inside '\(abbuURL.path)'.")
        }

        return allContacts
    }

    // MARK: - SQLite (.abcddb) Reader

    private static func readContactsFromSQLite(
        dbURL: URL,
        imageDirectories: [URL],
        externalDataDirectories: [URL]
    ) throws -> [ContactRecord] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("abctrl-abbu-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let tempDBURL = tempDir.appendingPathComponent("AddressBook-v22.abcddb")
        try fm.copyItem(at: dbURL, to: tempDBURL)

        for suffix in ["-wal", "-shm"] {
            let sidecarSrc = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: sidecarSrc.path) {
                let sidecarDst = URL(fileURLWithPath: tempDBURL.path + suffix)
                try? fm.copyItem(at: sidecarSrc, to: sidecarDst)
            }
        }

        var db: OpaquePointer?
        let openFlags = SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(tempDBURL.path, &db, openFlags, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open SQLite database."
            if let db { sqlite3_close(db) }
            throw ABBUReaderError.sqliteError(message)
        }
        defer { sqlite3_close(db) }

        let tables = try existingTables(in: db)
        guard tables.contains("ZABCDRECORD") else {
            return []
        }

        let contactEntityID = try contactEntityIdentifier(in: db, tables: tables)
        let recordColumns = try tableColumns("ZABCDRECORD", in: db)

        // Build SELECT dynamically from available columns to stay resilient across macOS schemas.
        let desiredColumns = [
            "Z_PK", "Z_ENT", "ZUNIQUEID", "ZDISPLAYFLAGS", "ZISDELETED",
            "ZCONTAINERWHERECONTACTISME",
            "ZTITLE", "ZFIRSTNAME", "ZMIDDLENAME", "ZLASTNAME", "ZMAIDENNAME",
            "ZSUFFIX", "ZNICKNAME", "ZORGANIZATION", "ZDEPARTMENT", "ZJOBTITLE",
            "ZPHONETICFIRSTNAME", "ZPHONETICMIDDLENAME", "ZPHONETICLASTNAME",
            "ZPHONETICORGANIZATION", "ZBIRTHDAY", "ZBIRTHDAYYEAR",
            "ZIMAGEDATA", "ZTHUMBNAILIMAGEDATA"
        ].filter { recordColumns.contains($0) }

        guard desiredColumns.contains("Z_PK") else {
            return []
        }

        var mePrimaryKeys: Set<Int64> = []
        if recordColumns.contains("ZME") {
            let meRows = try queryRows("SELECT ZME FROM ZABCDRECORD WHERE ZME IS NOT NULL", in: db)
            for meRow in meRows {
                if case .integer(let mePK) = meRow["ZME"] {
                    mePrimaryKeys.insert(mePK)
                }
            }
        }

        var whereClauses: [String] = []
        if let contactEntityID, recordColumns.contains("Z_ENT") {
            whereClauses.append("Z_ENT = \(contactEntityID)")
        }
        if recordColumns.contains("ZISDELETED") {
            whereClauses.append("(ZISDELETED IS NULL OR ZISDELETED = 0)")
        }

        let whereSQL = whereClauses.isEmpty ? "" : " WHERE " + whereClauses.joined(separator: " AND ")
        let sql = "SELECT \(desiredColumns.joined(separator: ", ")) FROM ZABCDRECORD\(whereSQL) ORDER BY Z_PK"

        let rows = try queryRows(sql, in: db)
        if rows.isEmpty {
            return []
        }

        let phonesByOwner = try loadPhoneNumbers(in: db, tables: tables)
        let emailsByOwner = try loadSimpleMultiValue(
            table: "ZABCDEMAILADDRESS",
            valueCol: "ZADDRESS",
            in: db,
            tables: tables
        )
        let urlsByOwner = try loadSimpleMultiValue(
            table: "ZABCDURLADDRESS",
            valueCol: "ZURL",
            in: db,
            tables: tables
        )
        let relationsByOwner = try loadSimpleMultiValue(
            table: "ZABCDRELATEDNAME",
            valueCol: "ZNAME",
            in: db,
            tables: tables
        )
        let postalByOwner = try loadPostalAddresses(in: db, tables: tables)
        let datesByOwner = try loadContactDates(in: db, tables: tables)
        let socialByOwner = try loadSocialProfiles(in: db, tables: tables)
        let imByOwner = try loadInstantMessages(in: db, tables: tables)

        var contacts: [ContactRecord] = []
        for row in rows {
            guard case .integer(let pk) = row["Z_PK"] else { continue }

            let mutable = CNMutableContact()
            if case .integer(let flags) = row["ZDISPLAYFLAGS"], (flags & 1) != 0 {
                mutable.contactType = .organization
            } else {
                mutable.contactType = .person
            }

            if let value = row.string("ZTITLE") { mutable.namePrefix = value }
            if let value = row.string("ZFIRSTNAME") { mutable.givenName = value }
            if let value = row.string("ZMIDDLENAME") { mutable.middleName = value }
            if let value = row.string("ZLASTNAME") { mutable.familyName = value }
            if let value = row.string("ZMAIDENNAME") { mutable.previousFamilyName = value }
            if let value = row.string("ZSUFFIX") { mutable.nameSuffix = value }
            if let value = row.string("ZNICKNAME") { mutable.nickname = value }
            if let value = row.string("ZORGANIZATION") { mutable.organizationName = value }
            if let value = row.string("ZDEPARTMENT") { mutable.departmentName = value }
            if let value = row.string("ZJOBTITLE") { mutable.jobTitle = value }
            if let value = row.string("ZPHONETICFIRSTNAME") { mutable.phoneticGivenName = value }
            if let value = row.string("ZPHONETICMIDDLENAME") { mutable.phoneticMiddleName = value }
            if let value = row.string("ZPHONETICLASTNAME") { mutable.phoneticFamilyName = value }
            if let value = row.string("ZPHONETICORGANIZATION") { mutable.phoneticOrganizationName = value }

            if let birthdayInterval = row.double("ZBIRTHDAY") {
                let year = row.int("ZBIRTHDAYYEAR")
                mutable.birthday = dateComponents(fromCoreDataTimestamp: birthdayInterval, explicitYear: year)
            }

            let primaryImageData = decodeCoreDataBinary(
                row.blob("ZIMAGEDATA"),
                externalDataDirectories: externalDataDirectories
            )
            let thumbnailImageData = decodeCoreDataBinary(
                row.blob("ZTHUMBNAILIMAGEDATA"),
                externalDataDirectories: externalDataDirectories
            )
            if let imageData = loadImageData(
                uniqueID: row.string("ZUNIQUEID"),
                primaryData: primaryImageData,
                thumbnailData: thumbnailImageData,
                imageDirectories: imageDirectories
            ) {
                ContactsStoreService.applyImageData(
                    imageData,
                    existingThumbnailData: thumbnailImageData,
                    to: mutable
                )
            }

            if let phones = phonesByOwner[pk] { mutable.phoneNumbers = phones }
            if let emails = emailsByOwner[pk] { mutable.emailAddresses = emails }
            if let urls = urlsByOwner[pk] { mutable.urlAddresses = urls }
            if let relations = relationsByOwner[pk] {
                mutable.contactRelations = relations.map {
                    CNLabeledValue(label: $0.label, value: CNContactRelation(name: $0.value as String))
                }
            }
            if let postal = postalByOwner[pk] { mutable.postalAddresses = postal }
            if let dates = datesByOwner[pk] { mutable.dates = dates }
            if let social = socialByOwner[pk] { mutable.socialProfiles = social }
            if let im = imByOwner[pk] { mutable.instantMessageAddresses = im }

            let isMe = row.int("ZCONTAINERWHERECONTACTISME") != nil || mePrimaryKeys.contains(pk)
            if let finalized = mutable.copy() as? CNContact {
                contacts.append(ContactRecord(contact: finalized, isMe: isMe))
            }
        }

        return contacts
    }

    private static func contactEntityIdentifier(in db: OpaquePointer, tables: Set<String>) throws -> Int64? {
        guard tables.contains("Z_PRIMARYKEY") else { return nil }
        let rows = try queryRows("SELECT Z_ENT, Z_NAME FROM Z_PRIMARYKEY", in: db)
        for row in rows {
            if row.string("Z_NAME") == "ABCDContact", case .integer(let ent) = row["Z_ENT"] {
                return ent
            }
        }
        return nil
    }

    private static func loadPhoneNumbers(in db: OpaquePointer, tables: Set<String>) throws -> [Int64: [CNLabeledValue<CNPhoneNumber>]] {
        guard tables.contains("ZABCDPHONENUMBER") else { return [:] }
        let cols = try tableColumns("ZABCDPHONENUMBER", in: db)
        guard cols.contains("ZOWNER"), cols.contains("ZFULLNUMBER") else { return [:] }

        let labelSelect = cols.contains("ZLABEL") ? ", ZLABEL" : ""
        let orderSQL = cols.contains("ZORDERINGINDEX") ? " ORDER BY ZOWNER, ZORDERINGINDEX, Z_PK" : ""
        let rows = try queryRows("SELECT ZOWNER, ZFULLNUMBER\(labelSelect) FROM ZABCDPHONENUMBER\(orderSQL)", in: db)

        var result: [Int64: [CNLabeledValue<CNPhoneNumber>]] = [:]
        for row in rows {
            guard case .integer(let owner) = row["ZOWNER"],
                  let number = row.string("ZFULLNUMBER"), !number.isEmpty else { continue }
            let label = row.string("ZLABEL")
            result[owner, default: []].append(CNLabeledValue(label: label, value: CNPhoneNumber(stringValue: number)))
        }
        return result
    }

    private static func loadSimpleMultiValue(
        table: String,
        valueCol: String,
        in db: OpaquePointer,
        tables: Set<String>
    ) throws -> [Int64: [CNLabeledValue<NSString>]] {
        guard tables.contains(table) else { return [:] }
        let cols = try tableColumns(table, in: db)
        guard cols.contains("ZOWNER"), cols.contains(valueCol) else { return [:] }

        let labelSelect = cols.contains("ZLABEL") ? ", ZLABEL" : ""
        let orderSQL = cols.contains("ZORDERINGINDEX") ? " ORDER BY ZOWNER, ZORDERINGINDEX, Z_PK" : ""
        let rows = try queryRows("SELECT ZOWNER, \(valueCol)\(labelSelect) FROM \(table)\(orderSQL)", in: db)

        var result: [Int64: [CNLabeledValue<NSString>]] = [:]
        for row in rows {
            guard case .integer(let owner) = row["ZOWNER"],
                  let value = row.string(valueCol), !value.isEmpty else { continue }
            let label = row.string("ZLABEL")
            result[owner, default: []].append(CNLabeledValue(label: label, value: value as NSString))
        }
        return result
    }

    private static func loadPostalAddresses(in db: OpaquePointer, tables: Set<String>) throws -> [Int64: [CNLabeledValue<CNPostalAddress>]] {
        guard tables.contains("ZABCDPOSTALADDRESS") else { return [:] }
        let cols = try tableColumns("ZABCDPOSTALADDRESS", in: db)
        guard cols.contains("ZOWNER") else { return [:] }

        let wanted = ["ZOWNER", "ZLABEL", "ZSTREET", "ZCITY", "ZSTATE", "ZZIPCODE", "ZCOUNTRYNAME", "ZCOUNTRYCODE"]
            .filter { cols.contains($0) }
        let orderSQL = cols.contains("ZORDERINGINDEX") ? " ORDER BY ZOWNER, ZORDERINGINDEX, Z_PK" : ""
        let rows = try queryRows("SELECT \(wanted.joined(separator: ", ")) FROM ZABCDPOSTALADDRESS\(orderSQL)", in: db)

        var result: [Int64: [CNLabeledValue<CNPostalAddress>]] = [:]
        for row in rows {
            guard case .integer(let owner) = row["ZOWNER"] else { continue }
            let address = CNMutablePostalAddress()
            if let v = row.string("ZSTREET") { address.street = v }
            if let v = row.string("ZCITY") { address.city = v }
            if let v = row.string("ZSTATE") { address.state = v }
            if let v = row.string("ZZIPCODE") { address.postalCode = v }
            if let v = row.string("ZCOUNTRYNAME") { address.country = v }
            if let v = row.string("ZCOUNTRYCODE") { address.isoCountryCode = v }
            if let finalized = address.copy() as? CNPostalAddress {
                result[owner, default: []].append(CNLabeledValue(label: row.string("ZLABEL"), value: finalized))
            }
        }
        return result
    }

    private static func loadContactDates(in db: OpaquePointer, tables: Set<String>) throws -> [Int64: [CNLabeledValue<NSDateComponents>]] {
        guard tables.contains("ZABCDCONTACTDATE") else { return [:] }
        let cols = try tableColumns("ZABCDCONTACTDATE", in: db)
        guard cols.contains("ZOWNER"), cols.contains("ZDATE") else { return [:] }

        let wanted = ["ZOWNER", "ZDATE", "ZDATEYEAR", "ZLABEL"].filter { cols.contains($0) }
        let orderSQL = cols.contains("ZORDERINGINDEX") ? " ORDER BY ZOWNER, ZORDERINGINDEX, Z_PK" : ""
        let rows = try queryRows("SELECT \(wanted.joined(separator: ", ")) FROM ZABCDCONTACTDATE\(orderSQL)", in: db)

        var result: [Int64: [CNLabeledValue<NSDateComponents>]] = [:]
        for row in rows {
            guard case .integer(let owner) = row["ZOWNER"],
                  let timestamp = row.double("ZDATE") else { continue }
            let components = dateComponents(fromCoreDataTimestamp: timestamp, explicitYear: row.int("ZDATEYEAR"))
            result[owner, default: []].append(CNLabeledValue(label: row.string("ZLABEL"), value: components as NSDateComponents))
        }
        return result
    }

    private static func loadSocialProfiles(in db: OpaquePointer, tables: Set<String>) throws -> [Int64: [CNLabeledValue<CNSocialProfile>]] {
        guard tables.contains("ZABCDSOCIALPROFILE") else { return [:] }
        let cols = try tableColumns("ZABCDSOCIALPROFILE", in: db)
        guard cols.contains("ZOWNER") else { return [:] }

        let wanted = ["ZOWNER", "ZLABEL", "ZSERVICE", "ZUSERNAME", "ZURLSTRING", "ZUSERIDENTIFIER"]
            .filter { cols.contains($0) }
        let orderSQL = cols.contains("ZORDERINGINDEX") ? " ORDER BY ZOWNER, ZORDERINGINDEX, Z_PK" : ""
        let rows = try queryRows("SELECT \(wanted.joined(separator: ", ")) FROM ZABCDSOCIALPROFILE\(orderSQL)", in: db)

        var result: [Int64: [CNLabeledValue<CNSocialProfile>]] = [:]
        for row in rows {
            guard case .integer(let owner) = row["ZOWNER"] else { continue }
            let profile = CNSocialProfile(
                urlString: row.string("ZURLSTRING"),
                username: row.string("ZUSERNAME"),
                userIdentifier: row.string("ZUSERIDENTIFIER"),
                service: row.string("ZSERVICE")
            )
            result[owner, default: []].append(CNLabeledValue(label: row.string("ZLABEL"), value: profile))
        }
        return result
    }

    private static func loadInstantMessages(in db: OpaquePointer, tables: Set<String>) throws -> [Int64: [CNLabeledValue<CNInstantMessageAddress>]] {
        guard tables.contains("ZABCDMESSAGINGADDRESS") else { return [:] }
        let cols = try tableColumns("ZABCDMESSAGINGADDRESS", in: db)
        guard cols.contains("ZOWNER"), cols.contains("ZADDRESS") else { return [:] }

        var serviceMap: [Int64: String] = [:]
        if tables.contains("ZABCDMESSAGINGSERVICE") {
            let serviceCols = try tableColumns("ZABCDMESSAGINGSERVICE", in: db)
            if serviceCols.contains("Z_PK"), serviceCols.contains("ZSERVICENAME") {
                let sRows = try queryRows("SELECT Z_PK, ZSERVICENAME FROM ZABCDMESSAGINGSERVICE", in: db)
                for row in sRows {
                    if case .integer(let pk) = row["Z_PK"], let name = row.string("ZSERVICENAME") {
                        serviceMap[pk] = name
                    }
                }
            }
        }

        let wanted = ["ZOWNER", "ZLABEL", "ZADDRESS", "ZSERVICE"].filter { cols.contains($0) }
        let orderSQL = cols.contains("ZORDERINGINDEX") ? " ORDER BY ZOWNER, ZORDERINGINDEX, Z_PK" : ""
        let rows = try queryRows("SELECT \(wanted.joined(separator: ", ")) FROM ZABCDMESSAGINGADDRESS\(orderSQL)", in: db)

        var result: [Int64: [CNLabeledValue<CNInstantMessageAddress>]] = [:]
        for row in rows {
            guard case .integer(let owner) = row["ZOWNER"],
                  let address = row.string("ZADDRESS"), !address.isEmpty else { continue }
            var serviceName = row.string("ZSERVICE") ?? ""
            if serviceName.isEmpty, let serviceFK = row.int("ZSERVICE"), let mapped = serviceMap[Int64(serviceFK)] {
                serviceName = mapped
            }
            let im = CNInstantMessageAddress(username: address, service: serviceName)
            result[owner, default: []].append(CNLabeledValue(label: row.string("ZLABEL"), value: im))
        }
        return result
    }

    /// Decodes a Core Data external-storage SQLite blob:
    /// - `0x01` + payload: inline binary payload
    /// - `0x02` + NUL-terminated UTF-8 filename: external file under `_EXTERNAL_DATA/`
    /// - Otherwise: raw inline binary payload
    private static func decodeCoreDataBinary(_ blob: Data?, externalDataDirectories: [URL]) -> Data? {
        guard let blob, !blob.isEmpty else {
            return nil
        }

        if blob.first == 0x01 {
            let inlinePayload = Data(blob.dropFirst())
            return inlinePayload.isEmpty ? nil : inlinePayload
        }

        if blob.first == 0x02 {
            var nameData = Data(blob.dropFirst())
            while nameData.last == 0x00 {
                nameData.removeLast()
            }
            if let fileName = String(data: nameData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !fileName.isEmpty {
                for extDir in externalDataDirectories {
                    let externalURL = extDir.appendingPathComponent(fileName)
                    if let externalData = try? Data(contentsOf: externalURL), !externalData.isEmpty {
                        return externalData
                    }
                }
            }
            return nil
        }

        return blob
    }

    private static func loadImageData(
        uniqueID: String?,
        primaryData: Data?,
        thumbnailData: Data?,
        imageDirectories: [URL]
    ) -> Data? {
        if let primaryData, !primaryData.isEmpty {
            return primaryData
        }
        if let uniqueID, !uniqueID.isEmpty {
            let uuidPart = uniqueID.split(separator: ":").first.map(String.init) ?? uniqueID
            let baseNames = uuidPart == uniqueID ? [uuidPart] : [uuidPart, uniqueID]
            let extensions = ["", ".jpeg", ".jpg", ".png", ".tiff", ".tif", ".gif", ".heic", ".webp"]

            for imagesURL in imageDirectories {
                for baseName in baseNames {
                    for ext in extensions {
                        let candidate = imagesURL.appendingPathComponent(baseName + ext)
                        if let data = try? Data(contentsOf: candidate), !data.isEmpty {
                            return data
                        }
                    }
                }
            }
        }
        if let thumbnailData, !thumbnailData.isEmpty {
            return thumbnailData
        }
        return nil
    }

    // MARK: - Metadata (.abcdp) Reader

    private static func readContactsFromMetadata(metadataURL: URL, imageDirectories: [URL]) throws -> [ContactRecord] {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(
            at: metadataURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        var meUniqueIDs: Set<String> = []
        for infoURL in files where infoURL.lastPathComponent.contains(":ABInfo.") || infoURL.lastPathComponent == "ABInfo.abcdp" {
            if let data = try? Data(contentsOf: infoURL),
               let plistObj = try? PropertyListSerialization.propertyList(from: data, format: nil),
               let infoDict = plistObj as? [String: Any] {
                if let meUID = (infoDict["MeUniqueId"] as? String) ?? (infoDict["ABMeIdentifier"] as? String),
                   !meUID.isEmpty {
                    meUniqueIDs.insert(meUID)
                    if let uuidPart = meUID.split(separator: ":").first.map(String.init) {
                        meUniqueIDs.insert(uuidPart)
                    }
                }
            }
        }

        let personFiles = files
            .filter { $0.lastPathComponent.hasSuffix(":ABPerson.abcdp") || $0.lastPathComponent.hasSuffix(".abcdp") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var contacts: [ContactRecord] = []
        for fileURL in personFiles {
            let data = try Data(contentsOf: fileURL)
            let plistObj = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let dict = plistObj as? [String: Any] else { continue }

            // Skip group or info records if a generic .abcdp file slipped in.
            if fileURL.lastPathComponent.contains(":ABGroup.") || fileURL.lastPathComponent.contains(":ABInfo.") {
                continue
            }

            let mutable = CNMutableContact()
            if let flags = dict["ABPersonFlags"] as? Int, (flags & 1) != 0 {
                mutable.contactType = .organization
            } else {
                mutable.contactType = .person
            }

            if let v = dict["Title"] as? String { mutable.namePrefix = v }
            if let v = dict["First"] as? String { mutable.givenName = v }
            if let v = dict["Middle"] as? String { mutable.middleName = v }
            if let v = dict["Last"] as? String { mutable.familyName = v }
            if let v = dict["MaidenName"] as? String { mutable.previousFamilyName = v }
            if let v = dict["Suffix"] as? String { mutable.nameSuffix = v }
            if let v = dict["Nickname"] as? String { mutable.nickname = v }
            if let v = dict["Organization"] as? String { mutable.organizationName = v }
            if let v = dict["Department"] as? String { mutable.departmentName = v }
            if let v = dict["JobTitle"] as? String { mutable.jobTitle = v }
            if let v = dict["FirstPhonetic"] as? String { mutable.phoneticGivenName = v }
            if let v = dict["MiddlePhonetic"] as? String { mutable.phoneticMiddleName = v }
            if let v = dict["LastPhonetic"] as? String { mutable.phoneticFamilyName = v }
            if let v = dict["PhoneticOrganization"] as? String { mutable.phoneticOrganizationName = v }

            if let birthday = dict["Birthday"] as? Date {
                mutable.birthday = dateComponents(fromDate: birthday, explicitYear: dict["BirthdayYear"] as? Int)
            }

            mutable.phoneNumbers = extractMultiValue(dict["Phone"], transform: { value in
                guard let str = value as? String, !str.isEmpty else { return nil }
                return CNPhoneNumber(stringValue: str)
            })
            mutable.emailAddresses = extractMultiValue(dict["Email"], transform: { value in
                guard let str = value as? String, !str.isEmpty else { return nil }
                return str as NSString
            })
            mutable.urlAddresses = extractMultiValue(dict["URLs"], transform: { value in
                guard let str = value as? String, !str.isEmpty else { return nil }
                return str as NSString
            })
            mutable.contactRelations = extractMultiValue(dict["ABRelatedNames"], transform: { value in
                guard let str = value as? String, !str.isEmpty else { return nil }
                return CNContactRelation(name: str)
            })
            mutable.postalAddresses = extractMultiValue(dict["Address"], transform: { value in
                guard let addrDict = value as? [String: Any] else { return nil }
                let postal = CNMutablePostalAddress()
                if let v = addrDict["Street"] as? String { postal.street = v }
                if let v = addrDict["City"] as? String { postal.city = v }
                if let v = addrDict["State"] as? String { postal.state = v }
                if let v = addrDict["ZIP"] as? String { postal.postalCode = v }
                if let v = addrDict["Country"] as? String { postal.country = v }
                if let v = addrDict["CountryCode"] as? String { postal.isoCountryCode = v }
                return postal.copy() as? CNPostalAddress
            })
            mutable.dates = extractMultiValue(dict["ABDate"], transform: { value in
                guard let date = value as? Date else { return nil }
                return dateComponents(fromDate: date, explicitYear: nil) as NSDateComponents
            })
            mutable.socialProfiles = extractMultiValue(dict["SocialProfile"], transform: { value in
                guard let sp = value as? [String: Any] else { return nil }
                return CNSocialProfile(
                    urlString: sp["url"] as? String,
                    username: sp["username"] as? String,
                    userIdentifier: sp["identifier"] as? String,
                    service: sp["service"] as? String
                )
            })
            mutable.instantMessageAddresses = extractMultiValue(dict["InstantMessage"], transform: { value in
                guard let im = value as? [String: Any],
                      let username = im["InstantMessageUsername"] as? String else { return nil }
                let service = (im["InstantMessageService"] as? String) ?? ""
                return CNInstantMessageAddress(username: username, service: service)
            })

            let fallbackFileID = fileURL.lastPathComponent
                .replacingOccurrences(of: ":ABPerson.abcdp", with: "")
                .replacingOccurrences(of: ".abcdp", with: "")
            let uid = (dict["UID"] as? String) ?? fallbackFileID
            let metadataThumbData = dict["ThumbnailImageData"] as? Data
            if let imageData = loadImageData(
                uniqueID: uid,
                primaryData: dict["ImageData"] as? Data,
                thumbnailData: metadataThumbData,
                imageDirectories: imageDirectories
            ) {
                ContactsStoreService.applyImageData(
                    imageData,
                    existingThumbnailData: metadataThumbData,
                    to: mutable
                )
            }

            let uidPrefix = uid.split(separator: ":").first.map(String.init) ?? uid
            let isMe = meUniqueIDs.contains(uid) || meUniqueIDs.contains(uidPrefix)
            if let finalized = mutable.copy() as? CNContact {
                contacts.append(ContactRecord(contact: finalized, isMe: isMe))
            }
        }

        return contacts
    }

    private static func extractMultiValue<T: NSCopying & NSSecureCoding>(
        _ raw: Any?,
        transform: (Any) -> T?
    ) -> [CNLabeledValue<T>] {
        guard let dict = raw as? [String: Any],
              let values = dict["values"] as? [Any] else {
            return []
        }
        let labels = dict["labels"] as? [String] ?? []
        var result: [CNLabeledValue<T>] = []
        for (index, val) in values.enumerated() {
            guard let converted = transform(val) else { continue }
            let label = index < labels.count ? labels[index] : nil
            result.append(CNLabeledValue(label: label, value: converted))
        }
        return result
    }

    // MARK: - Date & SQLite Helpers

    private static func dateComponents(fromCoreDataTimestamp timestamp: Double, explicitYear: Int?) -> DateComponents {
        dateComponents(fromDate: Date(timeIntervalSinceReferenceDate: timestamp), explicitYear: explicitYear)
    }

    private static func dateComponents(fromDate date: Date, explicitYear: Int?) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        if let explicitYear, explicitYear != 1604, explicitYear > 1 {
            comps.year = explicitYear
        } else if comps.year == 1604 || comps.year == 1 {
            comps.year = nil
        }
        comps.calendar = calendar
        return comps
    }

    fileprivate enum SQLiteValue {
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
        case null
    }

    private static func existingTables(in db: OpaquePointer) throws -> Set<String> {
        let rows = try queryRows("SELECT name FROM sqlite_master WHERE type = 'table'", in: db)
        var names: Set<String> = []
        for row in rows {
            if let name = row.string("name") {
                names.insert(name)
            }
        }
        return names
    }

    private static func tableColumns(_ table: String, in db: OpaquePointer) throws -> Set<String> {
        let rows = try queryRows("PRAGMA table_info(\(table))", in: db)
        var cols: Set<String> = []
        for row in rows {
            if let name = row.string("name") {
                cols.insert(name)
            }
        }
        return cols
    }

    private static func queryRows(_ sql: String, in db: OpaquePointer) throws -> [[String: SQLiteValue]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ABBUReaderError.sqliteError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let colCount = sqlite3_column_count(stmt)
        let colNames = (0..<colCount).map { String(cString: sqlite3_column_name(stmt, $0)) }
        var rows: [[String: SQLiteValue]] = []

        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_ROW {
                var row: [String: SQLiteValue] = [:]
                for colIndex in 0..<colCount {
                    let name = colNames[Int(colIndex)]
                    let type = sqlite3_column_type(stmt, colIndex)
                    switch type {
                    case SQLITE_INTEGER:
                        row[name] = .integer(sqlite3_column_int64(stmt, colIndex))
                    case SQLITE_FLOAT:
                        row[name] = .real(sqlite3_column_double(stmt, colIndex))
                    case SQLITE_TEXT:
                        if let cStr = sqlite3_column_text(stmt, colIndex) {
                            row[name] = .text(String(cString: cStr))
                        } else {
                            row[name] = .null
                        }
                    case SQLITE_BLOB:
                        let length = Int(sqlite3_column_bytes(stmt, colIndex))
                        if let ptr = sqlite3_column_blob(stmt, colIndex), length > 0 {
                            row[name] = .blob(Data(bytes: ptr, count: length))
                        } else {
                            row[name] = .null
                        }
                    default:
                        row[name] = .null
                    }
                }
                rows.append(row)
            } else if stepResult == SQLITE_DONE {
                break
            } else {
                throw ABBUReaderError.sqliteError(String(cString: sqlite3_errmsg(db)))
            }
        }

        return rows
    }
}

private extension Dictionary where Key == String, Value == ABBUReader.SQLiteValue {
    func string(_ key: String) -> String? {
        guard let val = self[key] else { return nil }
        if case .text(let str) = val {
            return str
        }
        return nil
    }

    func int(_ key: String) -> Int? {
        guard let val = self[key] else { return nil }
        if case .integer(let intVal) = val {
            return Int(intVal)
        }
        return nil
    }

    func double(_ key: String) -> Double? {
        guard let val = self[key] else { return nil }
        switch val {
        case .real(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }

    func blob(_ key: String) -> Data? {
        guard let val = self[key] else { return nil }
        if case .blob(let data) = val {
            return data
        }
        return nil
    }
}
