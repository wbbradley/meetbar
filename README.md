# MeetBar

A small macOS menu bar app that shows your upcoming meetings and opens their links (Zoom, Teams, Meet, Google Docs and more) in one click.

<img src="docs/menu.png" alt="MeetBar's menu: the next meeting with a countdown in the menu bar, today's and tomorrow's meetings below, and a submenu with a meeting's Zoom and Google Docs links" width="780">

- **Countdown in the menu bar.** The ring fills over the 15 minutes before your next meeting then flashes red from two minutes before the start, and beeps from 25 seconds before, until you click it (or the meeting ends). The beep can be turned off in Settings.
- **Every link in the invite.** Links that match your patterns are listed. A meeting with several links gets a submenu, so you can join the call and then open the agenda doc.
- **Works with any calendar on your Mac.** That includes Microsoft 365/Exchange, Google and iCloud. Choose which calendars to include from the **Calendars** submenu (⌥-click to change several at once).
- **Configurable.** Edit the link patterns (regular expressions) in **Settings…**, and test a link against them.
- **Private.** MeetBar reads your calendar locally through macOS. It sends nothing anywhere and only goes online when you open a link.

## Requirements

- macOS 14 or later
- Swift 5.10 or later: Xcode, or just the Command Line Tools (`xcode-select --install`)
- Your calendar accounts added to macOS in **System Settings → Internet Accounts**. MeetBar reads what the Calendar app sees. It doesn't sign in to Microsoft or Google itself.

## Build and install

```sh
git clone https://github.com/wbbradley/meetbar.git
cd meetbar
./build.sh --install
```

This builds `MeetBar.app`, copies it to `~/Applications`, and launches it (restarting it if it's already running). On first launch, allow calendar access. Run `./build.sh` without `--install` to build into `build/` only.

To start MeetBar automatically, turn on **Launch MeetBar at login** in **Settings…**.

The app is ad-hoc signed. macOS may ask for calendar access again after you rebuild it.

## Settings

Settings are stored as JSON in `~/Library/Application Support/MeetBar/settings.json`. The file has a `version` field. If MeetBar can't read the file, or it was written by a newer version, MeetBar uses its defaults and leaves the file alone.

The default link patterns cover Teams, Zoom, Google Meet, Webex, Chime, Whereby and FaceTime calls, plus Google Docs, Google Drive, OneDrive and SharePoint files. When an update adds new defaults, MeetBar adds them to your settings file once, without touching patterns you have edited. Add your own in **Settings…**.

## Troubleshooting

**The icon doesn't appear.** macOS hides menu bar items that don't fit, which often happens beside the notch on a laptop screen. Remove some other items (⌘-drag them out), or check **System Settings → Menu Bar** to make sure MeetBar is allowed.

**No meetings are listed.** Check that the account is in **System Settings → Internet Accounts** with Calendars turned on, and that its calendars are ticked in MeetBar's **Calendars** submenu.

## License

MIT. See [LICENSE](LICENSE).
