# Usage
abctrl <command> <target> <file>
## Commands
- The `setup` command
Explains how to setup your iCloud account for use with abctrl, and prompts you to enter the required
account name and generated password. Adds those credentials to your keychain. Only needs to be done once.

- The `pull` command
Retrieves contacts from the place given by the target, and writes them to the .zip archive given by `file`.

- The `push` command
Sends the contacts found in the given zip `file` to the target.

## Targets
- The `local` target refers to your local address book.
- The `iCloud` target refers to contacts in your iCloud account. Requires you first run setup.

## Examples
`abctrl setup`
Sets up your local keychain so abctrl can access your iCloud account. Follow the onscreen instructions.

`abctrl pull local mycontacts.zip`
Extracts all contacts found on your machine and places a copy of them, in vCard format, in the zip
archive mycontacts.zip

`abctrl push icloud mycontacts.zip`
Makes contacts in your iCloud account mirror what is found in mycontacts.zip.

`abctrl pull icloud mycontacts.zip`
Rescue your contacts from iCloud after you turn off sycning.

`abctrl push local mycontacts.zip`
Rebuild your local address book after you turn off syncing.

`abctrl pull "Contacts - 10-20-2026.abbu" mycontacts.zip`
Convert an Apple format contacts archive into a portable .zip archive of vCards.
