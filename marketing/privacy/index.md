---
title: "Your journal stays yours. — Calorie"
description: "How Calorie handles local journal data, optional private cloud sync, and deletion."
canonical: https://calorie.significanthobbies.com/privacy/
product: "Calorie"
status: "Internal TestFlight only. No public invite or App Store listing."
last_updated: 2026-12-23
---

# Your journal stays yours.

How Calorie handles local journal data, optional private cloud sync, and deletion.

## Marketing-site analytics

This static marketing site uses Microsoft Clarity to understand aggregate page use, heatmaps, and session replays. Clarity may process interaction and device data under Microsoft's privacy terms; sensitive page content is masked. This tracking is limited to the website and is not included in the native app.

## The default journal stays on your device

Foods, entries, calories, carbs, protein, fibre, water, routine check-offs, weight, goals, and profile fields are stored locally on your iPhone or iPad. Recent versions open the local journal with Sign in with Apple and remain usable offline.

## Optional private sync

Calorie can sync through your private iCloud database. For eligible internal testers, a separately consented hosted journal can instead keep an authoritative, account-scoped journal in Calorie’s Cloudflare D1 service. The native app retains an offline copy. Moving to this mode requires your explicit approval, account verification and a complete source migration.

## Optional MCP connection

When private iCloud MCP access is enabled, you can authorize your connected Google identity and the Apple Account used for your Calorie journal. Calorie stores the associated account identifiers and an encrypted, rotating Apple web session credential in Cloudflare D1. Requested journal records and changes pass through the MCP service to or from your private iCloud database. The MCP service does not keep a second copy of the journal. Journal content may be shared with your chosen MCP client when you request it. Writes require a separate OAuth permission and confirmation. Disconnecting the iCloud connection removes the stored pairing and credential, and your Apple sign-in may need periodic renewal. You can disconnect through the Calorie account verification page even if you granted only read access.

## Optional hosted journal and MCP access

If you choose hosted journal mode, the migrated record contents can include saved foods and nutrition entries, water, weight, user-named routines and check-ins, goals, profile, cycle context, appearance settings and daily notes. Calorie encrypts stored record contents, change history and mutation receipts. The service can process the records to complete your authorized requests even when your device is offline. Your selected MCP client receives the journal information needed for the requests you authorize. Separate delegated permission and confirmation are required for writes. You can revoke MCP permission while retaining native synchronization and authorize it again from the app.

## Account and service data

Signed-in mode stores the account identifier and service records needed for authentication, synchronization, reliability, and abuse prevention. The static marketing pages never receive the contents of a local-only journal. Website analytics is disclosed separately and is not included in the native app.

When the optional service ingestion key is configured, App Health may receive a generic account-created event with the fixed title “New account created” and no account or profile properties.

The same optional key enables endpoint health measurements for API performance: the HTTP method, matched route template, response status, duration, declared response size, and timestamp. Route parameters are represented by their template placeholders. These endpoint measurements do not include account or user identifiers, food or health records, request or response bodies, headers, cookies, or query values. Without the key, endpoint monitoring is disabled. Both App Health signals are separate from the marketing site's Microsoft Clarity analytics.

## Your controls

The native app includes local data export and deletion controls. Signing out does not erase a local journal. For a hosted journal, export and verify the current projection before explicitly erasing the hosted copy. Erasure removes live records, stored changes and content-bearing receipts and disables hosted grants. Minimal identity and revocation metadata remains to prevent an old connection from reopening a deleted journal. Cloudflare D1 point-in-time backups may retain encrypted data for up to 30 days depending on the service plan. The original private iCloud source is preserved during migration and has separate deletion controls. Account deletion and other data requests can be made through the app or support. Exported files are your responsibility once they leave the app.

## Sensitive information and estimates

Calorie is a personal tracking tool, not medical care. Do not use it for diagnosis, treatment, dosage instructions, or emergencies. Timing and target estimates are derived from the information you enter and visible rules; they can be incomplete or wrong.

## Effective date

Last updated 23 December 2026. Material privacy changes will be reflected on this page before a public App Store release.

## Product boundaries

- No social feed
- Not medical advice
- Default data is local-first; optional private cloud sync
- No App Store listing yet

Canonical HTML: https://calorie.significanthobbies.com/privacy/
