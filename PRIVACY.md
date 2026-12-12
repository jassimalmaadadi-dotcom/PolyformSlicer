# Polyform Slicer Privacy Policy

Updated 12 December 2026. The optional sharing terms apply from version 1.1.3 when the feature is offered.

This policy covers Polyform Slicer for iPad and iPhone. Contact POLYFORM privately at [info@polyform.qa](mailto:info@polyform.qa) about privacy or deletion.

**Sharing usage with Polyform is optional and starts off.** You can use all app features without sharing. Review your choices in **Settings** on iPad or **Tools** on iPhone. You’ll also find this policy under **About** there.

## Projects and local printer access

The iPad processes models and slices them on the device. The app keeps projects, print settings, and recovery history in its local workspace. It opens files from a storage provider you choose and writes to an external location when you export or create a backup. That provider handles files saved to it under its own terms.

The mobile app stores your printer connection details and pairing credentials on the device. It uses the local network to find and connect to a printer or Companion you choose. When you use printer features, the app exchanges settings, job files, printer status, and camera frames with the selected printer or Companion as needed for that operation. A printer or Companion can retain its own files, print history, and settings. Direct LAN printing and saving a file for USB on iPad work without pairing a Companion.

## Optional non-local connection

A configured Companion and relay are required to use the optional non-local connection. The relay authenticates paired endpoints, routes their connection, and keeps route identifiers, authentication verifiers, connection records, and usage counters to operate the service and enforce limits. Enrollment can use rate-limit counters derived from network addresses to help prevent abuse. The infrastructure provider processes network metadata such as addresses, request timing, and traffic volume. For a relay hosted on Cloudflare, see the [Cloudflare privacy policy](https://www.cloudflare.com/privacypolicy/). If you use a relay or Companion operated by another party, that operator is responsible for its configuration and data handling.

The relay forwards printer traffic to the paired endpoints. Its forwarding code does not create a project or camera archive. Information you send to a printer or Companion is subject to that endpoint's storage and history. The service does not use project files, camera frames, or route records for advertising. Polyform Slicer does not request permission to track you across other companies' apps or websites.

## Optional measurement on your device

**Measure usage on this device** starts off. Turning it on never enables sharing with Polyform, including after an update. The app keeps your consent time, the device type, a random receipt and yes/no milestones on this device. **On this device** shows whether you requested or completed a new slice on iPad, connected to a computer or printer, submitted a print, confirmed a running job or returned on another day, including days 7 and 30.

The app checks for expiry when it starts or records activity and removes the record after 90 calendar days measured in UTC. If you leave the app closed, the record can remain until you open it again. Turn off this setting or choose **Delete on-device record** to erase it sooner. The app marks the record’s folder for exclusion from device backups.

## Optional sharing with Polyform

In versions offering this feature, only **Share Analytics** starts sharing. **Not Now** keeps sharing off for this version and build. The app may ask again after an update. A choice to share continues across updates. Turn off **Share usage with Polyform** at any time to stop sending. This switch stays off across updates. Removing the app’s data can reset these choices.

We use these reports to estimate how many installations use Slicer, understand feature use and find reliability problems. Sharing begins with a report for the day you agree. Opening the app can record an active day even if you never print. The app sends updated counts over an encrypted connection as you use it. We receive the UTC date, iPad or iPhone, app version, a random installation code and daily counts of the following activity.

- New slice requests, successful slices and saves of print-ready files on iPad. A save cannot tell us whether you used a USB drive or printed the file.
- Confirmed print starts by route, which can be direct to a local printer, through a local Companion, through a remote relay or unknown. Failed and unconfirmed submissions are counted separately. These reports cannot establish how many prints finished.
- Companion pairing attempts, requested reconnections to a printer or Companion and their outcomes.

Only activity begun after consent is eligible. We never upload the on-device milestone record. Analytics reports exclude models, filenames, print files, commands, camera frames, names, printer and job identifiers, network addresses, location, credentials, logs and detailed errors.

The code is specific to this Slicer installation. The app creates a new one on first activity after 30 UTC days or when you enable sharing again. Our service stores a one-way hash of the code with each day’s counts, device type and app version. This lets us recognise repeat use while the code lasts. These records are pseudonymous. The owner dashboard shows totals only. We do not match reports to accounts, printers, orders or relay records, use them for advertising, sell them or track you across apps or websites.

Cloudflare hosts the reporting service and its database. Like other internet services, the provider receives your IP address, request time and network headers. The analytics handler does not save these in the usage database. Hosting and security systems may keep separate connection records. We require our service providers to protect data they handle for us at least as carefully as this policy requires.

### How long usage reports last

**On your device** the app keeps daily counts for today and the previous six UTC dates, including reports awaiting delivery. It drops older counts as it runs. Files can remain while the app is closed. The app also keeps the sharing choice, consent time, installation code and up to 1,024 one-way fingerprints to prevent duplicate counts. The fingerprints stay on your device until replaced or cleared. The app marks this folder for exclusion from device backups.

**Turning sharing off** cancels delivery and clears the queued reports, installation code and fingerprints. The app remembers your choice. A report already sent or in transit may still reach us. Switching off cannot recall it. We have no account lookup for usage reports. You can still email us about deletion.

**On our service** reports cover today and the previous 29 UTC dates. The service schedules an hourly cleanup to remove older rows from the active database. If cleanup is interrupted, deletion can take longer. Database recovery copies can retain removed records for up to a further 30 days under [Cloudflare’s backup policy](https://developers.cloudflare.com/d1/reference/time-travel/). Infrastructure and security logs follow the provider’s own retention rules. They can outlast the reports shown in the dashboard.

Apple separately makes aggregate App Store download and update statistics available to developers. We keep these separate from Slicer usage reports. Changing the Slicer setting has no effect on Apple’s statistics or your Apple privacy choices.

## Retention and deletion

Projects and local settings remain on your device until you delete them or remove the app's data. Copies you export or back up stay in the destination you chose until you remove them there. Delete printer files or history on the printer and Companion records on the computer where they are stored.

Disable non-local access or remove the pairing to stop using it. Disconnecting alone ends the current connection. A relay route can be revoked by its operator or can expire after inactivity. Connection records and counters are kept for service operation and security until removed or expired under the relay's retention settings. Network infrastructure may apply its own security and operational retention.

**Give Feedback** and **Report a Bug** open an email draft. If you choose **Include details in bug report**, you can review your device type, app build and any printer model, connection, step or error code you choose to include. You decide whether to send the email. Keep access codes, private keys, tokens and personal files out of support requests.

We use your email address and the details you send to respond and investigate. We keep correspondence as needed for support, security and legal obligations. Email [info@polyform.qa](mailto:info@polyform.qa) to ask what information we hold or to request correction or deletion.
