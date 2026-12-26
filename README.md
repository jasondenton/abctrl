# ABCTRL
A program to let you take back control of the macOS Address Book.

## The Problem
Apple hates you.

If you have carefully added contacts to the address book on your Mac, and turn on iCloud syncing, your Mac sends all of those contacts to iCloud. Then it removes them from the local store. Silently, without explanation or warning. If, later, you turn off iCloud syncing, all the contacts you entered locally disappear. If you used the export function to save them to an .abbu archive first, you cannot use it without turning iCloud syncing back on. Try to restore the archive with iCloud sync turned off, and nothing happens. No contacts appear, and no error message or explanation is offered. Nothing happens. Just silent, intentional failure. You cannot make use of the backed up contacts until you turn iCloud syncing back on. And good luck trying to manage and sync contacts across multiple devices; you're likely to end up with a truncated address book that keeps deleting contacts as you try to re-add them.

And FU if you want to use your own software to manage the notes field. Apple reserves the ability to read and write the notes field for its own software. They claim this is a safety concern, because you might have entered sensitive data into that field. Apple has a fine-grained permission mechanism they could use to allow you to authorize programs to access that field, and extending that ability to the address book would make it easier for users to own their data and leave the walled garden. So FU.

To be clear, none of this is necessary. When Address Book first got multi-device syncing, in the days of the iPod and Palm Pilot, multi-device syncing just worked. Before iCloud ever existed. Apple removed valuable functionality. Because FU.

## The Solution
ABctrl lets you take back control of your local address book and iCloud contacts. It can back up your contacts, from either the local store or iCloud, even with iCloud syncing turned off. It saves them as a collection of standard, portable vCards in a standard .zip file. And it can set the contents of your local address book or iCloud contacts to match such an archive.

## A Warning
ABctrl makes no attempt to merge or reconcile contacts. When it "pushes" contacts to either the local store or iCloud, it first deletes everything that is already there. A failed push will likely leave you with no contacts.

## Installing
Install with brew.

`brew tap jasondenton/denton-tap`

`brew trust jasondenton/denton-tap`

`brew install abctrl`
