# ScreenSwoop licensing FAQ

The [ScreenSwoop Community License 1.0](../LICENSE) is the governing text for the community grant. This page summarizes how it applies to the Mac and mobile apps, SwiftDeskKit, the relay and the rest of the project. ScreenSwoop is source-available. The license reserves public binary distribution and commercial product rights.

## What can I do?

| Example | Under the community license |
| --- | --- |
| Read the code, audit the relay or publish security findings | Allowed. Credit the project and link the applicable terms when quoting code. |
| Modify the app and install it on your own iPad or a family member’s Mac | Allowed. Include the license with copies you share. |
| Use ScreenSwoop for paid work or deploy a private build to employees | Allowed for internal operations. Contractors may act on the organization’s behalf. |
| Run a relay for your household or company on a rented server | Allowed. Limit access to those users. |
| Publish an unofficial source fork or propose a patch | Allowed without charge. Mark changes, retain notices and keep the same community terms for your changes. See [Contributing](../CONTRIBUTING.md). |
| Publish a free DMG, IPA, compiled SDK, public beta or Docker image | Separate permission required. |
| Sell a rebranded app or embed SwiftDeskKit in a product offered to customers | Separate permission required, including ad-supported and bundled products. |
| Run a public relay, a hosted relay for a client or a remote support service using this code | Separate permission required, even if the service is free. Occasional unpaid help for friends and family is allowed. |

These examples concern rights granted by the community license. Exceptions under applicable law still apply.

## What does a purchase cover?

The planned one-time App Store purchase covers the official iPhone and iPad app. A separate optional in-app subscription is planned for the bandwidth and operation of the official hosted relay. Direct connections, VPN access and private self-hosting require no hosted subscription.

Building from source gives you no entitlement to the official App Store download, hosted relay or publisher credentials. Purchasing an app or subscription does not authorize redistribution. Official builds and services have their own applicable end-user and service terms.

## Requesting permission

For external distribution, commercial integration or a hosted offering, contact the [project maintainers](https://github.com/nickcpan/screenswoop) before proceeding. Describe the components, intended users, distribution channels and pricing. Keep confidential details out of public issues. Obtain written authorization from the applicable rights holders. A fork, merged pull request or attribution alone provides no such permission.

## Maintaining the notices

Keep the root `LICENSE` synchronized with the copies in `Packages/SwiftDeskKit/` and `relay/`. The package and relay have local copies so they can be checked out or built separately. See [build outputs](build-and-release.md#build-outputs) for notice locations.
