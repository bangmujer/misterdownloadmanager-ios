# Privacy & Security

## What stays on the device

Downloads, browsing history, bookmarks, saved logins, and settings stay on the device. There is no account, no analytics, no telemetry, and no tracking. The app contains no analytics SDK; its only third-party packages are ZIPFoundation and YouTubeKit.

## Backups

A backup file (Settings → Backup & Restore) contains your data — download history, browser state, AI chats, login metadata, and optionally your downloaded files. The whole file is encrypted with a passphrase only you choose (chunked AES-GCM); the passphrase is never stored on the device, never sent anywhere, and cannot be recovered. Whoever holds the file still needs the passphrase to open it. Keep the file somewhere only you can reach, the same as any copy of your data.

## Keychain

Secrets are stored only in the iOS Keychain (service `com.bangmujer.misterdownloadmanager.secrets`), never in settings files:

- Debrid provider keys (Real-Debrid, AllDebrid, Premiumize, TorBox, Mega-Debrid).
- AI provider API keys.
- The pairing token used by Wi-Fi file sharing and LAN remote control.

Saved login passwords also live only in the Keychain; login metadata stays on the device.

## What leaves the device

Only what you explicitly ask for:

- **Downloads and streaming** go to the hosts you download from (including Terabox, MEGA, and YouTube/Google Video servers for the content you request).
- **Ask AI and Translate** send the page text you choose to the provider you chose (your configured AI provider, or Google for Translate). Cookie values are never sent to any AI model.
- **Model lists** are read from the AI provider's own API when available.
- **Wi-Fi file sharing and remote control** run over plain HTTP on your trusted local network, protected only by the pairing token, while the app is in the foreground.
- **Forensic recording** only observes what the page does in your own browser; recordings and exports are saved locally in Downloads.

## What the app cannot see

Other apps' containers are not accessible from this sandbox, and nothing in the app attempts a sandbox escape. Incognito tabs use a non-persistent data store and are not restored after the app restarts.
