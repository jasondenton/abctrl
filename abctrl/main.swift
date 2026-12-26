import Contacts
import Darwin
import Foundation

private enum OperationMode: String {
    case push
    case pull
    case setup
}

private enum PullTarget {
    case icloud
    case local
    case abbu(URL)
}

private enum PushTarget: String {
    case icloud
    case local
}

private let shortUsageMessage = """
Usage: abctrl pull <icloud|local|path/to/archive.abbu> <output.zip>
       abctrl push <icloud|local> <input-path>
       abctrl setup
"""

private enum CLIError: LocalizedError {
    case invalidArguments(String)
    case outputAlreadyExists
    case invalidOutputDirectory(String)
    case setupFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let detail):
            return "\(detail)\n\(shortUsageMessage)"
        case .outputAlreadyExists:
            return "The specified output path already exists."
        case .invalidOutputDirectory(let path):
            return "The output directory does not exist: '\(path)'."
        case .setupFailed(let detail):
            return detail
        }
    }
}

private func resolvePathURL(_ rawPath: String) -> URL {
    let expanded = (rawPath as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL
}

private func normalizedZipOutputURL(for rawPath: String) -> URL {
    var url = resolvePathURL(rawPath)
    if !url.lastPathComponent.lowercased().hasSuffix(".zip") {
        let withExtension = url.path + ".zip"
        url = URL(fileURLWithPath: withExtension)
    }
    return url
}

private func writePrompt(_ text: String) {
    if let data = text.data(using: .utf8) {
        FileHandle.standardOutput.write(data)
    }
}

private func readHiddenLine() -> String? {
    var oldTermios = termios()
    guard isatty(STDIN_FILENO) != 0, tcgetattr(STDIN_FILENO, &oldTermios) == 0 else {
        return readLine(strippingNewline: true)
    }

    var newTermios = oldTermios
    newTermios.c_lflag &= ~tcflag_t(ECHO)
    tcsetattr(STDIN_FILENO, TCSANOW, &newTermios)
    defer {
        tcsetattr(STDIN_FILENO, TCSANOW, &oldTermios)
    }

    let line = readLine(strippingNewline: true)
    writePrompt("\n")
    return line
}

private func runSetup() throws {
    writePrompt("Before connecting to icloud, you must request an app specific password. Go to https://account.apple.com and select \"App Specific Password\". Enter `abctrl` as the app name, and then enter generated app password when prompted by this app. Abctrl will then enter the generated password into your key chain, after your mac prompts you to enter your local password to unlock the key chain.\n")

    writePrompt("iCloud Account: ")
    guard let rawAccount = readLine(strippingNewline: true) else {
        throw CLIError.setupFailed("iCloud Account input was not provided.")
    }
    let account = rawAccount.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !account.isEmpty else {
        throw CLIError.setupFailed("iCloud Account cannot be empty.")
    }

    writePrompt("App Password: ")
    guard let password = readHiddenLine(), !password.isEmpty else {
        throw CLIError.setupFailed("App Password cannot be empty.")
    }

    do {
        try ICloudCardDAVClient.storeKeychainCredentials(username: account, password: password)
    } catch {
        throw CLIError.setupFailed(error.localizedDescription)
    }
}

private func printUsage() {
    let boldOn = "\u{001B}[1m"
    let boldOff = "\u{001B}[0m"
    func heading(_ text: String) -> String {
        "\(boldOn)\(text)\(boldOff)"
    }

    let message = """
    \(shortUsageMessage)

    \(heading("Commands"))
    * The setup command
      Explains how to setup your iCloud account for use with abctrl, and prompts you to enter the required
      account name and generated password. Adds those credentials to your keychain. Only needs to be done once.

    * The pull command
      Retrieves contacts from the place given by the target, and writes them to the .zip archive given by file.

    * The push command
      Sends the contacts found in the given zip file to the target.

    \(heading("Targets"))
    * The local target refers to your local address book.
    * The iCloud target refers to contacts in your iCloud account. Requires you first run setup.

    \(heading("Examples"))
    abctrl setup
    Sets up your local keychain so abctrl can access your iCloud account. Follow the onscreen instructions.

    abctrl pull local mycontacts.zip
    Extracts all contacts found on your machine and places a copy of them, in vCard format, in the zip
    archive mycontacts.zip

    abctrl push icloud mycontacts.zip
    Makes contacts in your iCloud account mirror what is found in mycontacts.zip.

    abctrl pull icloud mycontacts.zip
    Rescue your contacts from iCloud after you turn off sycning.

    abctrl push local mycontacts.zip
    Rebuild your local address book after you turn off syncing.

    abctrl pull "Contacts - 10-20-2026.abbu" mycontacts.zip
    Convert an Apple format contacts archive into a portable .zip archive of vCards.
    
    """
    print(message)
}

private func run() async throws {
    let args = CommandLine.arguments
    guard args.count >= 2 else {
        printUsage()
        return
    }

    guard let mode = OperationMode(rawValue: args[1].lowercased()) else {
        throw CLIError.invalidArguments("Invalid mode '\(args[1])'. Expected 'push', 'pull', or 'setup'.")
    }

    if mode == .setup {
        guard args.count == 2 else {
            throw CLIError.invalidArguments("Expected 1 argument for 'setup', got \(args.count - 1).")
        }
        try runSetup()
        return
    }

    // First check whether iCloud contact syncing is enabled.
    if ContactsStoreService.isICloudContactsEnabledViaPreferences() {
        throw ContactsServiceError.iCloudSyncEnabled
    }

    guard args.count == 4 else {
        throw CLIError.invalidArguments("Expected 3 arguments, got \(max(0, args.count - 1)).")
    }

    let targetArg = args[2]
    let locationArg = args[3]
    let contactsService = ContactsStoreService()
    try contactsService.checkICloudContainerIfAlreadyAuthorized()

    switch mode {
    case .setup:
        break

    case .pull:
        let pullTarget: PullTarget
        switch targetArg.lowercased() {
        case "icloud":
            pullTarget = .icloud
        case "local":
            pullTarget = .local
        default:
            let abbuURL = resolvePathURL(targetArg)
            guard abbuURL.lastPathComponent.lowercased().hasSuffix(".abbu") else {
                throw CLIError.invalidArguments(
                    "Invalid target '\(targetArg)'. Expected 'icloud', 'local', or a .abbu directory."
                )
            }
            var isABBUAreaDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: abbuURL.path, isDirectory: &isABBUAreaDir),
                  isABBUAreaDir.boolValue else {
                throw ABBUReaderError.invalidBundle("'\(abbuURL.path)' is not an existing .abbu directory.")
            }
            pullTarget = .abbu(abbuURL)
        }

        let outputURL = normalizedZipOutputURL(for: locationArg)
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            throw CLIError.outputAlreadyExists
        }

        let parentDir = outputURL.deletingLastPathComponent()
        var isParentDir: ObjCBool = false
        guard fm.fileExists(atPath: parentDir.path, isDirectory: &isParentDir), isParentDir.boolValue else {
            throw CLIError.invalidOutputDirectory(parentDir.path)
        }

        print("Unable to read the notes field. Apple restricts access to this field to its own software.")

        let contacts: [ContactRecord]
        switch pullTarget {
        case .local:
            contacts = try await contactsService.pullLocalContacts()
        case .icloud:
            let cardDAV = ICloudCardDAVClient()
            contacts = try await cardDAV.pullContacts()
        case .abbu(let abbuURL):
            contacts = try ABBUReader.readContacts(from: abbuURL)
                .map(ContactsStoreService.copyRecordWithoutNote)
        }

        let entries = try ContactsStoreService.vCardZipEntries(from: contacts)
        let zipData = try ZipArchive.writeArchive(entries: entries)

        // Re-check right before writing in case the file appeared concurrently.
        if fm.fileExists(atPath: outputURL.path) {
            throw CLIError.outputAlreadyExists
        }
        try zipData.write(to: outputURL, options: .withoutOverwriting)

    case .push:
        guard let pushTarget = PushTarget(rawValue: targetArg.lowercased()) else {
            throw CLIError.invalidArguments("Invalid target '\(targetArg)'. Expected 'icloud' or 'local'.")
        }

        let inputURL = resolvePathURL(locationArg)
        let inputContacts = try InputReader.readContacts(from: inputURL)

        switch pushTarget {
        case .local:
            try await contactsService.pushLocalContacts(inputContacts)
        case .icloud:
            let cardDAV = ICloudCardDAVClient()
            try await cardDAV.pushContacts(inputContacts)
        }
    }
}

do {
    try await run()
} catch {
    print(error.localizedDescription)
    exit(EXIT_FAILURE)
}
