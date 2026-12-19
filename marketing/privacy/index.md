---
title: "Your journal stays yours. — Calorie"
description: "How Calorie handles local journal data, optional private cloud sync, and deletion."
canonical: https://calorie.significanthobbies.com/privacy/
product: "Calorie"
status: "Internal TestFlight only. No public invite or App Store listing."
last_updated: 2026-12-19
---

# Your journal stays yours.

How Calorie handles local journal data, optional private cloud sync, and deletion.

## Marketing-site analytics

This static marketing site uses Microsoft Clarity to understand aggregate page use, heatmaps, and session replays. Clarity may process interaction and device data under Microsoft's privacy terms; sensitive page content is masked. This tracking is limited to the website and is not included in the native app.

## The default journal stays on your device

Foods, entries, calories, carbs, protein, fibre, water, routine check-offs, weight, goals, and profile fields are stored locally on your iPhone or iPad. Recent versions open the local journal with Sign in with Apple and remain usable offline.

## Optional private sync

Recent versions sync your journal through your private iCloud database when you enable sync. The previous version used a private, account-scoped journal in Cloudflare D1.

## Optional MCP connection

When private iCloud MCP access is enabled, you can authorize your connected Google identity and the Apple Account used for your Calorie journal. Calorie stores the associated account identifiers and an encrypted, rotating Apple web session credential in Cloudflare D1. Requested journal records and changes pass through the MCP service to or from your private iCloud database. The MCP service does not keep a second copy of the journal. Journal content may be shared with your chosen MCP client when you request it. Writes require a separate OAuth permission and confirmation. Disconnecting the iCloud connection removes the stored pairing and credential, and your Apple sign-in may need periodic renewal. You can disconnect through the Calorie account verification page even if you granted only read access.

## Account and service data

Signed-in mode stores the account identifier and service records needed for authentication, synchronization, reliability, and abuse prevention. The static marketing pages never receive the contents of a local-only journal. Website analytics is disclosed separately and is not included in the native app.

When the optional service ingestion key is configured, App Health may receive a generic account-created event with the fixed title “New account created” and no account or profile properties.

The same optional key enables endpoint health measurements for API performance: the HTTP method, matched route template, response status, duration, declared response size, and timestamp. Route parameters are represented by their template placeholders. These endpoint measurements do not include account or user identifiers, food or health records, request or response bodies, headers, cookies, or query values. Without the key, endpoint monitoring is disabled. Both App Health signals are separate from the marketing site's Microsoft Clarity analytics.

## Your controls

The native app includes local data export and deletion controls. Signing out does not silently delete a local journal. If you use sync, account and cloud-data deletion are handled through the app’s account controls or the support route. Exported files are your responsibility once they leave the app.

## Sensitive information and estimates

Calorie is a personal tracking tool, not medical care. Do not use it for diagnosis, treatment, dosage instructions, or emergencies. Timing and target estimates are derived from the information you enter and visible rules; they can be incomplete or wrong.

## Effective date

Last updated 19 December 2026. Material privacy changes will be reflected on this page before a public App Store release.

## Product boundaries

- No social feed
- Not medical advice
- Default data is local-first; optional private cloud sync
- No App Store listing yet

Canonical HTML: https://calorie.significanthobbies.com/privacy/
