## Backlit 0.2.17

Closing your MacBook while using an external display could trigger a “Logo control was stopped” alert. Backlit now shows a normal pause when macOS temporarily makes the logo light unavailable.

- Backlit keeps your selected effect and brightness. It resumes when you reopen the lid or when closed-lid lighting is still enabled and the light source is stable again.
- Turning the light off during a pause cancels automatic resume. Backlit still reports hardware failures and asks for recovery when it can’t verify cleanup.
- The optional Stream Deck plug-in updates its WebSocket library to fix two security issues.

## Backlit 0.2.16

Backlit can now reconnect the logo automatically after a brief interruption during cleanup. It waits for a safe, stable reading and checks that the previous session finished before applying your latest brightness setting. Turning the light off cancels the retry. If cleanup can’t be verified, **Restore Light** stays available.

- **Brightness.** Backlit retries once if the driver holds on to a lower level after a mode change. The menu bar and preview refresh when the light crosses zero and show fractions of a percent at low levels.
- **System Activity.** Network uses a finer brightness range for faint traffic to reduce flicker under load. Your full-brightness speed stays the same. Backlit ignores stale readings after an adapter change and pauses sampling with the lid closed unless closed-lid lighting is active.
- **Remote controls.** Backlit checks whether a mode can run before saving remote changes. Home Assistant reports paused controls.
- **Control Center.** Closing a preview leaves the running app’s status intact.

## Backlit 0.2.15

**System Activity** turns the Apple logo into a live usage meter. Choose **CPU**, **Memory**, or **Network** in the menu bar or the main window. The logo updates about once a second from dark to full brightness.

- **CPU** follows the percentage of time your Mac’s cores are busy.
- **Memory** follows an estimate of the percentage of physical memory in use.
- **Network** shows download and upload speeds separately and uses their sum for brightness. Pick a full-brightness speed from 1 Mbps to 10 Gbps. At the default 100 Mbps, a combined 25 Mbps gives 25% brightness.

Backlit remembers your metric and network scale. Switching back to Steady restores your saved manual brightness. Turning the light off stops sampling. System Activity reads local counters without inspecting network traffic or running a speed test.

## Backlit 0.2.14

Fixes Steady brightness changes that could leave the logo at its old level, and restores physical pulsing in Breathe mode. Backlit retries if the logo hardware is slow to reconnect and clears Restore Light when it verifies that the previous settings are already restored.

## Backlit 0.2.13

- Backlit waits for the first successful logo update and hardware state read before showing the logo as connected.
- The menu bar distinguishes an unavailable logo state from an off state. Backlit refreshes the Control Center tile when it can report fresh state after sleep or a lid reopen. The tile requires macOS 27 or later and Backlit running in the background.
- On a compatible Mac, Backlit briefly retries a logo service that has yet to return its brightness mapping at login. A saved Off setting skips that retry.
- The brightness slider shows the requested level. Existing lighting settings carry over.
- Updates the Stream Deck plugin’s WebSocket dependency to fix denial-of-service vulnerabilities.

## Backlit 0.2.12

- **Control Center.** Add the Backlit tile on macOS 27 or later to switch the
  logo light on or off without opening the app window. Keep Backlit running
  in the background.
- **Six new languages.** Italian, Dutch, Polish, Turkish, Vietnamese and
  Indonesian bring the interface to sixteen languages.
- **Smoother startup.** Backlit checks access to saved Home Assistant and MCP
  keys in the background. When upgrading from 0.2.11, you may need to grant
  Keychain access or re-enable the connection in **Connections**.
- **Signed and notarized downloads.** The Apple silicon ZIP and DMG carry
  the same Developer ID-signed app. Updates remain manual. Earlier supported
  versions of macOS still use the existing Backlit controls.

Translations passed automated checks and sampled layout review, not a full
native-speaker or VoiceOver audit. Some low-level diagnostics remain in English.
Existing hardware and closed-lid limits are unchanged.

## Backlit 0.2.11

### Interface languages

- Adds Spanish, French, German, Japanese, Korean, Brazilian Portuguese,
  Simplified Chinese and Thai alongside English and Traditional Chinese.
- System Default follows macOS language preferences for Backlit. A manual
  language choice is available in Settings; existing choices are preserved.
- Mac regional number conventions remain independent of interface language.
- Native String Catalogs provide interface and permission-description resources;
  actionable connection errors preserve app names and diagnostic details.
- Includes localized menu, shortcut and accessibility text, including reconnect
  controls, with layout and placeholder regression coverage.
- Localizes additional typing, Home Assistant, Low Power Mode, permission and recovery
  messages. Combined failures retain their separate instructions, while opaque
  diagnostic details, app names and native error codes remain unchanged.

### Limits

Translations have automated consistency checks and sampled visual review, not a
complete native-speaker or live VoiceOver audit. macOS permission dialogs follow
its app-language choice and can require relaunch; the in-app choice does not
change system preferences. Some low-level diagnostics remain in English.

This remains an ad-hoc signed, non-notarized arm64 build. In-app updates are not
enabled without a trusted publisher feed and signing key. Existing hardware,
permission and closed-lid safety limits, including the 30-minute maximum, are unchanged.
No new hardware-compatibility
claim is made by this language update.

## Backlit 0.2.10

The 0.2.9 tag is retained as a failed release attempt: packaging fixtures inherited the CI tag and stopped verification before any release files were published. 0.2.10 fixes that fixture isolation without weakening production package validation.

### Improvements

- New installations and Reset keep Control–Command–B for Toggle and leave brightness-up/down shortcuts Off. Existing shortcut choices are preserved on upgrade.

- Rejects excessively nested MCP requests before JSON parsing, preventing crashes of the local stdio MCP process.
- Breathing pace now ranges from 3 to 30 seconds, preserving existing settings.
- Supports native measured-output readback used by newer MacBook logo hardware.
- Known transient closed-lid failures receive bounded automatic recovery with persisted retry limits and exact-session cleanup verification. Recovery preserves the original closed-lid deadline; unknown faults and exhausted budgets still stop safely.
- Restore Light explicitly retries a recovered closed-lid fault without requiring an off/on toggle.
- More reliable ambient-setting reconnects and rapid closed-lid off/on changes.
- Removed an unnecessary launch-time Dock request that could leave a misleading warning in menu-bar-only mode.

### Validation limits

- Native logo output and breathing were observed on the local Mac after the readback correction. Automatic fault/relaunch recovery is covered by isolated end-to-end tests, not a deliberate live hardware-fault injection.
- Existing permission requirements, the 30-minute closed-lid limit, and ad-hoc signing/notarization limitations remain unchanged.

## Backlit 0.2.8

### New

- **Menu-bar mode:** Hide the Dock icon while keeping Backlit accessible from the menu bar.
- New installations show the menu-bar icon and hide the Dock icon by default. Existing preferences are preserved.

### Improvements

- **Clearer Connections:** MCP controls and AI agent activity are easier to distinguish.
- Click anywhere in a sidebar row to switch panels.
- Improved shortcut disabling and brightness-key handling while recording shortcuts.
- More accurate agent connection status, clearer repair options, and a warning when session counts are incomplete.
- Better preservation of customized agent hooks.
- Unavailable Trackpad mode stays selected and dark instead of unexpectedly switching to Steady.
- More reliable status refreshes during busy and recovery states.
- Added checks to keep release packages aligned with their source and build information.

### Good to know

- After updating, macOS may ask you to re-enable Backlit under Input Monitoring.
- Shift + hardware brightness keys remain experimental.
- Closed-lid lighting is limited to 30 minutes per cycle and may keep the built-in display lit.
- Backlit is ad-hoc signed, not notarized by Apple.
- An existing pinned Dock shortcut is retained, even when the running app's Dock icon is hidden.
