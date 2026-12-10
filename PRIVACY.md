# Polyform Slicer Privacy Policy

Effective December 1, 2026

This policy covers Polyform Slicer for iPad and iPhone. Contact POLYFORM privately at [info@polyform.qa](mailto:info@polyform.qa) about privacy or deletion.

## Projects and local printer access

The iPad processes models and slices them on the device. The app keeps projects, print settings, and recovery history in its local workspace. It opens files from a storage provider you choose and writes to an external location when you export or create a backup. That provider handles files saved to it under its own terms.

The mobile app stores your printer connection details and pairing credentials on the device. It uses the local network to find and connect to a printer or Companion you choose. When you use printer features, the app exchanges settings, job files, printer status, and camera frames with the selected printer or Companion as needed for that operation. A printer or Companion can retain its own files, print history, and settings.

## Optional non-local connection

A configured Companion and relay are required to use the optional non-local connection. The relay authenticates paired endpoints, routes their connection, and keeps route identifiers, authentication verifiers, connection records, and usage counters to operate the service and enforce limits. Enrollment can use rate-limit counters derived from network addresses to help prevent abuse. The infrastructure provider processes network metadata such as addresses, request timing, and traffic volume. For a relay hosted on Cloudflare, see the [Cloudflare privacy policy](https://www.cloudflare.com/privacypolicy/). If you use a relay or Companion operated by another party, that operator is responsible for its configuration and data handling.

The relay forwards printer traffic to the paired endpoints. Its forwarding code does not create a project or camera archive. Information you send to a printer or Companion is subject to that endpoint's storage and history. The service does not use project files, camera frames, or route records for advertising. Polyform Slicer does not request permission to track you across other companies' apps or websites.

## Optional usage measurement

Usage measurement is off by default on iPad and iPhone. If you turn it on in Settings, the app keeps a local record of your first successful slice, confirmed direct and Companion connections, and first confirmed print start. It also records whether you return on another day and whether you open the app on days 7 and 30 after opting in. Earlier activity is excluded. The iPhone does not slice models.

The usage record contains the app platform, the consent day, a random receipt for deduplication and deletion, and yes/no milestone values. It contains no account details, addresses, printer identifiers, credentials, project names, print files, G-code, raw errors, or logs. The record stays on this device in this version. It expires after 90 days. Turning measurement off or choosing **Delete usage data** in Settings erases the local record. Opting in again creates a fresh receipt.

## Retention and deletion

Projects and local settings remain on your device until you delete them or remove the app's data. Copies you export or back up stay in the destination you chose until you remove them there. Delete printer files or history on the printer and Companion records on the computer where they are stored.

Disable non-local access or remove the pairing to stop using it. Disconnecting alone ends the current connection. A relay route can be revoked by its operator or can expire after inactivity. Connection records and counters are kept for service operation and security until removed or expired under the relay's retention settings. Network infrastructure may apply its own security and operational retention.

If you email support, we use the details you send to respond and investigate. We keep correspondence as needed for support, security, and legal obligations. Email us to ask what information we hold or to request correction or deletion. Keep printer codes, private keys, tokens, and personal files out of a support request.
