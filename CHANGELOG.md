# Changelog

## 0.2.2

### Fixed

- Release profile and project locks when Terminal closes, even if Codex does not exit on its own.
- Open the selected profile from Overview without acquiring a project lock on the unregistered home folder. Show launch errors in Switchboard before opening Terminal.
- Keep the launch target picker and profile cards in place when switching accounts or showing a status message.

## 0.2.1

### Fixed

- Save the selected profile for future sessions while an older Codex CLI session holds its profile lock.
- Let new Codex CLI sessions share the profile lock with account selection and quota checks. Project access and credential changes still use their own locks.
- Prepare the Codex Desktop configuration when opening Desktop. Swiping to select a profile only updates the default.

## 0.2.0

### Added

- Launch Codex Desktop from Overview with a separate default profile and private app data per profile. Selecting a profile again focuses its running instance.
- Launch Codex CLI in Terminal directly from Overview with the selected profile.
- Add projects by entering or browsing to a folder path. Open a newly added project directly in the built-in client.

### Fixed

- Discover the Codex CLI bundled in Codex and ChatGPT under both system and user Applications folders.
- Preserve existing profile configuration when preparing Codex Desktop and keep authentication in Keychain.
- Keep swipe-to-select from opening an external client. Include the selected Desktop profile in the expedited quota refresh schedule.

## 0.1.0

- Initial macOS release of Codex Switchboard.
