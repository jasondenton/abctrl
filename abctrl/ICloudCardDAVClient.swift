import Contacts
import Darwin
import Foundation
import Security

/// Errors thrown when communicating with iCloud's CardDAV service.
enum ICloudCardDAVError: LocalizedError {
    case credentialsNotAvailable
    case keychainFailure(String)
    case networkFailure(String)
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .credentialsNotAvailable:
            return "iCloud credentials are not available."
        case .keychainFailure(let detail):
            return detail
        case .networkFailure(let detail):
            return "iCloud CardDAV request failed: \(detail)"
        case .protocolError(let detail):
            return "iCloud CardDAV protocol error: \(detail)"
        }
    }
}

/// CardDAV client for iCloud Contacts using system-supplied credentials when accessible.
final class ICloudCardDAVClient {
    private struct Credentials {
        let username: String
        let password: String
        let serverURL: URL
    }

    private static let maxICloudVCardBytes = 220 * 1024

    private let sessionDelegate = RedirectAuthSessionDelegate()
    private let serverURLOverride: URL?
    private let credentialOverride: (username: String, password: String)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        return URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
    }()

    init(
        serverURL: URL? = nil,
        username: String? = nil,
        password: String? = nil
    ) {
        self.serverURLOverride = serverURL
        if let username, let password {
            self.credentialOverride = (username, password)
        } else {
            self.credentialOverride = nil
        }
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    // MARK: - Public Operations

    func pullContacts() async throws -> [ContactRecord] {
        let credentials = try resolveSystemCredentials()
        let endpoints = try await discoverAddressBookEndpoints(credentials: credentials)
        let meCardURL = await fetchMeCardURL(
            addressBookURL: endpoints.addressBookURL,
            homeURL: endpoints.homeURL,
            credentials: credentials
        )
        let resourceURLs = try await listVCardResourceURLs(at: endpoints.addressBookURL, credentials: credentials)

        var contacts: [ContactRecord] = []
        for resourceURL in resourceURLs {
            let vcfData = try await fetchVCardData(at: resourceURL, credentials: credentials)
            let blocks = ContactsStoreService.splitVCards(from: vcfData)
            let chunks = blocks.count > 1 ? blocks : [vcfData]
            let isMeResource = meCardURL.map { urlsReferToSameResource(resourceURL, $0) } ?? false
            var assignedMeForResource = false

            for chunk in chunks {
                let parsed = try CNContactVCardSerialization.contacts(with: chunk)

                var fallbackPhotoData: Data?
                var didResolveFallbackPhoto = false

                for contact in parsed {
                    var clean = ContactsStoreService.copyContactWithoutNote(contact)
                    let hasImage = clean.isKeyAvailable(CNContactImageDataKey) && !(clean.imageData?.isEmpty ?? true)
                    if !hasImage {
                        if !didResolveFallbackPhoto {
                            didResolveFallbackPhoto = true
                            let extracted = ContactsStoreService.extractVCardPhoto(from: chunk)
                            if let inline = extracted.inlineData {
                                fallbackPhotoData = inline
                            } else if let urlString = extracted.externalURLString {
                                fallbackPhotoData = await fetchExternalPhotoData(
                                    urlString: urlString,
                                    relativeTo: resourceURL,
                                    credentials: credentials
                                )
                            }
                        }
                        if let fallbackPhotoData {
                            clean = ContactsStoreService.attachImageData(fallbackPhotoData, to: clean)
                        }
                    }
                    let isMe = isMeResource && !assignedMeForResource
                    if isMe {
                        assignedMeForResource = true
                    }
                    contacts.append(ContactRecord(contact: clean, isMe: isMe))
                }
            }
        }
        return contacts
    }

    func pushContacts(_ inputRecords: [ContactRecord]) async throws {
        let credentials = try resolveSystemCredentials()
        let endpoints = try await discoverAddressBookEndpoints(credentials: credentials)
        let existingURLs = try await listVCardResourceURLs(at: endpoints.addressBookURL, credentials: credentials)

        for existingURL in existingURLs {
            try await deleteResource(at: existingURL, credentials: credentials)
        }

        var meTargetURL: URL?
        for record in inputRecords {
            let uid = UUID().uuidString
            let rawVCardData = try ContactsStoreService.vCardData(for: record.contact, maxTotalBytes: Self.maxICloudVCardBytes)
            let vCardData = injectUIDIfMissing(uid, into: rawVCardData)
            let targetURL = endpoints.addressBookURL.appendingPathComponent("\(uid).vcf")
            try await putVCardData(vCardData, to: targetURL, credentials: credentials)
            if record.isMe && meTargetURL == nil {
                meTargetURL = targetURL
            }
        }

        if let meTargetURL {
            try await updateMeCard(
                to: meTargetURL,
                addressBookURL: endpoints.addressBookURL,
                homeURL: endpoints.homeURL,
                credentials: credentials
            )
        }
    }

    private func injectUIDIfMissing(_ uid: String, into vCardData: Data) -> Data {
        guard var text = String(data: vCardData, encoding: .utf8),
              !ContactsStoreService.hasProperty(named: "UID", in: text) else {
            return vCardData
        }
        if let versionRange = text.range(of: "VERSION:3.0\r\n", options: [.caseInsensitive]) {
            text.insert(contentsOf: "UID:\(uid)\r\n", at: versionRange.upperBound)
            return Data(text.utf8)
        }
        if let versionLFRange = text.range(of: "VERSION:3.0\n", options: [.caseInsensitive]) {
            text.insert(contentsOf: "UID:\(uid)\r\n", at: versionLFRange.upperBound)
            return Data(text.utf8)
        }
        if let endRange = text.range(of: "END:VCARD", options: [.backwards, .caseInsensitive]) {
            text.insert(contentsOf: "UID:\(uid)\r\n", at: endRange.lowerBound)
            return Data(text.utf8)
        }
        return vCardData
    }

    // MARK: - System Credential Discovery

    private func resolveSystemCredentials() throws -> Credentials {
        if let credentialOverride,
           let baseURL = serverURLOverride ?? URL(string: "https://contacts.icloud.com") {
            return Credentials(
                username: credentialOverride.username,
                password: credentialOverride.password,
                serverURL: baseURL
            )
        }

        let preferredUsername = discoverICloudAccountUsername()

        // 1. Check Keychain (allowing interactive Keychain authorization dialogs if needed).
        if let preferredUsername,
           let keychainCreds = lookupKeychainCredentials(account: preferredUsername) {
            return keychainCreds
        }
        if let keychainCreds = lookupKeychainCredentials(account: nil) {
            return keychainCreds
        }

        // 2. If running in an interactive terminal, prompt for Apple Account and app-specific password.
        if isatty(STDIN_FILENO) != 0 {
            return try promptForCredentials(defaultUsername: preferredUsername)
        }

        throw ICloudCardDAVError.credentialsNotAvailable
    }

    private func lookupKeychainCredentials(account: String?) -> Credentials? {
        let servers = ["contacts.icloud.com", "icloud.com"]
        for server in servers {
            var query: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: server,
                kSecReturnAttributes as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            if let account, !account.isEmpty {
                query[kSecAttrAccount as String] = account
            }

            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess,
               let attrs = item as? [String: Any],
               let passwordData = attrs[kSecValueData as String] as? Data,
               let password = String(data: passwordData, encoding: .utf8),
               let resolvedAccount = (attrs[kSecAttrAccount as String] as? String) ?? account,
               !resolvedAccount.isEmpty,
               !password.isEmpty,
               let serverURL = URL(string: "https://contacts.icloud.com") {
                return Credentials(username: resolvedAccount, password: password, serverURL: serverURL)
            }
        }
        return nil
    }

    private func promptForCredentials(defaultUsername: String?) throws -> Credentials {
        guard let serverURL = URL(string: "https://contacts.icloud.com") else {
            throw ICloudCardDAVError.credentialsNotAvailable
        }

        if let defaultUsername, !defaultUsername.isEmpty {
            writePrompt("Apple Account [\(defaultUsername)]: ")
        } else {
            writePrompt("Apple Account: ")
        }

        guard let rawUsername = readLine(strippingNewline: true) else {
            throw ICloudCardDAVError.credentialsNotAvailable
        }
        let trimmedUsername = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = trimmedUsername.isEmpty ? (defaultUsername ?? "") : trimmedUsername
        guard !username.isEmpty else {
            throw ICloudCardDAVError.credentialsNotAvailable
        }

        writePrompt("App-Specific Password: ")
        let password = readHiddenLine()
        writePrompt("\n")

        guard let password, !password.isEmpty else {
            throw ICloudCardDAVError.credentialsNotAvailable
        }

        writePrompt("Save credentials to Keychain? [y/N]: ")
        if let answer = readLine(strippingNewline: true)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           answer == "y" || answer == "yes" {
            saveCredentialsToKeychain(username: username, password: password)
        }

        return Credentials(username: username, password: password, serverURL: serverURL)
    }

    static func storeKeychainCredentials(username: String, password: String) throws {
        let passwordData = Data(password.utf8)
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: "contacts.icloud.com",
            kSecAttrAccount as String: username,
            kSecAttrProtocol as String: kSecAttrProtocolHTTPS
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: passwordData,
            kSecAttrLabel as String: "iCloud Contacts CardDAV (abctrl)"
        ]

        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            let detail = (SecCopyErrorMessageString(updateStatus, nil) as String?) ?? "OSStatus \(updateStatus)"
            throw ICloudCardDAVError.keychainFailure("Failed to update Keychain credentials: \(detail)")
        }

        var addQuery = matchQuery
        addQuery[kSecAttrPort as String] = 443
        addQuery[kSecAttrLabel as String] = "iCloud Contacts CardDAV (abctrl)"
        addQuery[kSecValueData as String] = passwordData

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            let detail = (SecCopyErrorMessageString(addStatus, nil) as String?) ?? "OSStatus \(addStatus)"
            throw ICloudCardDAVError.keychainFailure("Failed to store credentials in Keychain: \(detail)")
        }
    }

    private func saveCredentialsToKeychain(username: String, password: String) {
        do {
            try Self.storeKeychainCredentials(username: username, password: password)
        } catch {
            writePrompt("Warning: \(error.localizedDescription)\n")
        }
    }

    private func writePrompt(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    private func readHiddenLine() -> String? {
        var oldTermios = termios()
        guard tcgetattr(STDIN_FILENO, &oldTermios) == 0 else {
            return readLine(strippingNewline: true)
        }

        var newTermios = oldTermios
        newTermios.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &newTermios)
        defer {
            tcsetattr(STDIN_FILENO, TCSANOW, &oldTermios)
        }

        return readLine(strippingNewline: true)
    }

    private func discoverICloudAccountUsername() -> String? {
        if let accounts = UserDefaults(suiteName: "MobileMeAccounts")?.array(forKey: "Accounts") as? [[String: Any]] {
            for account in accounts {
                if let accountID = account["AccountID"] as? String, !accountID.isEmpty {
                    return accountID
                }
            }
        }
        return nil
    }

    // MARK: - CardDAV Protocol

    private func discoverAddressBookEndpoints(credentials: Credentials) async throws -> (homeURL: URL, addressBookURL: URL) {
        let principalBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:current-user-principal />
          </d:prop>
        </d:propfind>
        """
        let principalData = try await sendCardDAVRequest(
            method: "PROPFIND",
            url: credentials.serverURL,
            depth: "0",
            body: Data(principalBody.utf8),
            contentType: "application/xml; charset=utf-8",
            credentials: credentials
        )
        let principalHrefs = CardDAVXMLParser.extractHrefs(in: principalData, parentTag: "current-user-principal")
        guard let principalPath = principalHrefs.first,
              let principalURL = URL(string: principalPath, relativeTo: credentials.serverURL)?.absoluteURL else {
            throw ICloudCardDAVError.protocolError("Unable to discover current-user-principal.")
        }

        let homeBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propfind xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
          <d:prop>
            <card:addressbook-home-set />
          </d:prop>
        </d:propfind>
        """
        let homeData = try await sendCardDAVRequest(
            method: "PROPFIND",
            url: principalURL,
            depth: "0",
            body: Data(homeBody.utf8),
            contentType: "application/xml; charset=utf-8",
            credentials: credentials
        )
        let homeHrefs = CardDAVXMLParser.extractHrefs(in: homeData, parentTag: "addressbook-home-set")
        guard let homePath = homeHrefs.first,
              let homeURL = URL(string: homePath, relativeTo: principalURL)?.absoluteURL else {
            throw ICloudCardDAVError.protocolError("Unable to discover addressbook-home-set.")
        }

        let listBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propfind xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
          <d:prop>
            <d:resourcetype />
          </d:prop>
        </d:propfind>
        """
        let listData = try await sendCardDAVRequest(
            method: "PROPFIND",
            url: homeURL,
            depth: "1",
            body: Data(listBody.utf8),
            contentType: "application/xml; charset=utf-8",
            credentials: credentials
        )

        let responses = CardDAVXMLParser.extractResponses(in: listData)
        for response in responses where response.isAddressBook {
            if let url = URL(string: response.href, relativeTo: homeURL)?.absoluteURL {
                return (homeURL, url)
            }
        }

        throw ICloudCardDAVError.protocolError("No CardDAV address book collection found.")
    }

    private func fetchMeCardURL(
        addressBookURL: URL,
        homeURL: URL,
        credentials: Credentials
    ) async -> URL? {
        let meCardBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/">
          <d:prop>
            <cs:me-card />
          </d:prop>
        </d:propfind>
        """
        for targetURL in [addressBookURL, homeURL] {
            guard let data = try? await sendCardDAVRequest(
                method: "PROPFIND",
                url: targetURL,
                depth: "0",
                body: Data(meCardBody.utf8),
                contentType: "application/xml; charset=utf-8",
                credentials: credentials
            ) else {
                continue
            }
            let hrefs = CardDAVXMLParser.extractHrefs(in: data, parentTag: "me-card")
            if let href = hrefs.first,
               let resolved = URL(string: href, relativeTo: targetURL)?.absoluteURL {
                return resolved
            }
        }
        return nil
    }

    private func updateMeCard(
        to meResourceURL: URL,
        addressBookURL: URL,
        homeURL: URL,
        credentials: Credentials
    ) async throws {
        let rawPath = URLComponents(url: meResourceURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? meResourceURL.path
        let escapedHref = xmlEscaped(rawPath)
        let proppatchBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propertyupdate xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/">
          <d:set>
            <d:prop>
              <cs:me-card>
                <d:href>\(escapedHref)</d:href>
              </cs:me-card>
            </d:prop>
          </d:set>
        </d:propertyupdate>
        """

        var lastFailure = "Server rejected me-card PROPPATCH."
        for collectionURL in [addressBookURL, homeURL] {
            do {
                let responseData = try await sendCardDAVRequest(
                    method: "PROPPATCH",
                    url: collectionURL,
                    depth: nil,
                    body: Data(proppatchBody.utf8),
                    contentType: "application/xml; charset=utf-8",
                    credentials: credentials
                )
                let statuses = CardDAVXMLParser.extractPropstatStatusCodes(in: responseData)
                if statuses.isEmpty || statuses.allSatisfy({ (200...299).contains($0) }) {
                    return
                }
                lastFailure = "CardDAV PROPPATCH returned propstat status \(statuses)."
            } catch {
                lastFailure = error.localizedDescription
            }
        }

        throw ICloudCardDAVError.protocolError("Unable to update iCloud My Card: \(lastFailure)")
    }

    private func urlsReferToSameResource(_ lhs: URL, _ rhs: URL) -> Bool {
        let leftPath = lhs.standardized.path
        let rightPath = rhs.standardized.path
        if leftPath == rightPath {
            return true
        }
        let leftName = lhs.lastPathComponent
        let rightName = rhs.lastPathComponent
        return !leftName.isEmpty && leftName == rightName
    }

    private func xmlEscaped(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func listVCardResourceURLs(at addressBookURL: URL, credentials: Credentials) async throws -> [URL] {
        let propfindBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:getcontenttype />
            <d:getetag />
          </d:prop>
        </d:propfind>
        """
        let data = try await sendCardDAVRequest(
            method: "PROPFIND",
            url: addressBookURL,
            depth: "1",
            body: Data(propfindBody.utf8),
            contentType: "application/xml; charset=utf-8",
            credentials: credentials
        )

        let responses = CardDAVXMLParser.extractResponses(in: data)
        var urls: [URL] = []
        for response in responses {
            guard let url = URL(string: response.href, relativeTo: addressBookURL)?.absoluteURL else { continue }
            if url.path == addressBookURL.path || response.href.hasSuffix("/") {
                continue
            }
            if url.pathExtension.lowercased() == "vcf" || (response.contentType?.contains("vcard") == true) {
                urls.append(url)
            }
        }
        return urls
    }

    private func fetchVCardData(at url: URL, credentials: Credentials) async throws -> Data {
        try await sendCardDAVRequest(
            method: "GET",
            url: url,
            depth: nil,
            body: nil,
            contentType: nil,
            credentials: credentials
        )
    }

    private func fetchExternalPhotoData(
        urlString: String,
        relativeTo resourceURL: URL,
        credentials: Credentials
    ) async -> Data? {
        guard let rawURL = URL(string: urlString, relativeTo: resourceURL)?.absoluteURL else {
            return nil
        }

        let photoURL: URL
        if var components = URLComponents(url: rawURL, resolvingAgainstBaseURL: true) {
            if components.port == 0 {
                components.port = nil
            }
            photoURL = components.url ?? rawURL
        } else {
            photoURL = rawURL
        }

        let photoScheme = photoURL.scheme?.lowercased() ?? ""
        let photoHost = photoURL.host?.lowercased() ?? ""
        let resourceHost = resourceURL.host?.lowercased() ?? ""
        let serverHost = credentials.serverURL.host?.lowercased() ?? ""
        let isSameOriginAsDAV = !photoHost.isEmpty && (photoHost == resourceHost || photoHost == serverHost)
        let isICloudHTTPSHost = photoScheme == "https" && (photoHost == "icloud.com" || photoHost.hasSuffix(".icloud.com"))
        let isCardDAVHost = isSameOriginAsDAV || isICloudHTTPSHost

        let token = Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()

        func performFetch(includeAuth: Bool) async -> (data: Data, statusCode: Int)? {
            var request = URLRequest(url: photoURL)
            request.httpMethod = "GET"
            if includeAuth {
                request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
            }
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else {
                return nil
            }
            return (data, http.statusCode)
        }

        if let initial = await performFetch(includeAuth: isCardDAVHost) {
            if (200...299).contains(initial.statusCode), !initial.data.isEmpty {
                return initial.data
            }
            if !isCardDAVHost,
               (initial.statusCode == 401 || initial.statusCode == 403),
               photoScheme == "https" && (photoHost == "icloud.com" || photoHost.hasSuffix(".icloud.com")),
               let retryWithAuth = await performFetch(includeAuth: true),
               (200...299).contains(retryWithAuth.statusCode),
               !retryWithAuth.data.isEmpty {
                return retryWithAuth.data
            }
            if isCardDAVHost,
               (initial.statusCode == 400 || initial.statusCode == 401 || initial.statusCode == 403),
               let retryWithoutAuth = await performFetch(includeAuth: false),
               (200...299).contains(retryWithoutAuth.statusCode),
               !retryWithoutAuth.data.isEmpty {
                return retryWithoutAuth.data
            }
        }

        return nil
    }

    private func putVCardData(_ data: Data, to url: URL, credentials: Credentials) async throws {
        _ = try await sendCardDAVRequest(
            method: "PUT",
            url: url,
            depth: nil,
            body: data,
            contentType: "text/vcard; charset=utf-8",
            credentials: credentials
        )
    }

    private func deleteResource(at url: URL, credentials: Credentials) async throws {
        _ = try await sendCardDAVRequest(
            method: "DELETE",
            url: url,
            depth: nil,
            body: nil,
            contentType: nil,
            credentials: credentials
        )
    }

    private func sendCardDAVRequest(
        method: String,
        url: URL,
        depth: String?,
        body: Data?,
        contentType: String?,
        credentials: Credentials
    ) async throws -> Data {
        let token = Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
        let maxAttempts = 3

        for attempt in 1...maxAttempts {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
            if let depth {
                request.setValue(depth, forHTTPHeaderField: "Depth")
            }
            if let contentType {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ICloudCardDAVError.networkFailure("Invalid HTTP response.")
            }
            if http.statusCode == 401 || (http.statusCode == 403 && method.uppercased() == "PROPFIND") {
                throw ICloudCardDAVError.credentialsNotAvailable
            }
            if http.statusCode == 403 {
                throw ICloudCardDAVError.protocolError("HTTP 403 Forbidden for \(method) \(url.absoluteString).")
            }
            if (http.statusCode == 429 || http.statusCode == 503), attempt < maxAttempts {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
                continue
            }
            guard (200...299).contains(http.statusCode) else {
                throw ICloudCardDAVError.networkFailure("HTTP \(http.statusCode) from \(url.absoluteString).")
            }
            return data
        }

        throw ICloudCardDAVError.networkFailure("Request failed for \(url.absoluteString).")
    }
}

// MARK: - Minimal CardDAV XML Parser

private final class CardDAVXMLParser: NSObject, XMLParserDelegate {
    struct ResponseItem {
        var href: String = ""
        var contentType: String?
        var isAddressBook: Bool = false
    }

    private var stack: [String] = []
    private var currentText = ""
    private var targetParentTag: String?
    private var capturedHrefs: [String] = []

    private var responses: [ResponseItem] = []
    private var currentResponse: ResponseItem?
    private var propstatStatusCodes: [Int] = []

    static func extractHrefs(in data: Data, parentTag: String) -> [String] {
        let delegate = CardDAVXMLParser()
        delegate.targetParentTag = parentTag
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()
        return delegate.capturedHrefs
    }

    static func extractResponses(in data: Data) -> [ResponseItem] {
        let delegate = CardDAVXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()
        return delegate.responses
    }

    static func extractPropstatStatusCodes(in data: Data) -> [Int] {
        let delegate = CardDAVXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()
        return delegate.propstatStatusCodes
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let localName = elementName.lowercased()
        stack.append(localName)
        currentText = ""

        if localName == "response" {
            currentResponse = ResponseItem()
        } else if localName == "addressbook", currentResponse != nil {
            currentResponse?.isAddressBook = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if let targetParent = targetParentTag?.lowercased(),
           localName == "href",
           stack.contains(targetParent),
           !trimmed.isEmpty {
            capturedHrefs.append(trimmed)
        }

        if localName == "href", currentResponse != nil, stack.dropLast().last == "response" {
            currentResponse?.href = trimmed
        } else if localName == "getcontenttype", currentResponse != nil {
            currentResponse?.contentType = trimmed
        } else if localName == "status", stack.contains("propstat"), !trimmed.isEmpty {
            let parts = trimmed.split(separator: " ")
            if parts.count >= 2, let code = Int(parts[1]) {
                propstatStatusCodes.append(code)
            }
        } else if localName == "response", let item = currentResponse {
            responses.append(item)
            currentResponse = nil
        }

        if !stack.isEmpty {
            stack.removeLast()
        }
        currentText = ""
    }
}
// MARK: - HTTP Redirect Delegate

private final class RedirectAuthSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirectedRequest = request
        if response.statusCode == 307 || response.statusCode == 308,
           let original = task.originalRequest {
            redirectedRequest.httpMethod = original.httpMethod
            if redirectedRequest.httpBody == nil {
                redirectedRequest.httpBody = original.httpBody
            }
            if redirectedRequest.value(forHTTPHeaderField: "Content-Type") == nil,
               let contentType = original.value(forHTTPHeaderField: "Content-Type") {
                redirectedRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            if redirectedRequest.value(forHTTPHeaderField: "Depth") == nil,
               let depth = original.value(forHTTPHeaderField: "Depth") {
                redirectedRequest.setValue(depth, forHTTPHeaderField: "Depth")
            }
        }
        if redirectedRequest.value(forHTTPHeaderField: "Authorization") == nil,
           let originalAuth = task.originalRequest?.value(forHTTPHeaderField: "Authorization")
            ?? task.currentRequest?.value(forHTTPHeaderField: "Authorization"),
           let targetURL = redirectedRequest.url,
           targetURL.scheme?.lowercased() == "https",
           let host = targetURL.host?.lowercased(),
           host == "icloud.com" || host.hasSuffix(".icloud.com") {
            redirectedRequest.setValue(originalAuth, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirectedRequest)
    }
}

