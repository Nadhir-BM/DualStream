# Security Policy

## Supported Versions

Only the latest release of **DualStream** receives security updates and bug fixes.

| Version | Supported |
| ------- | --------- |
| 1.0.6+  | ✅ Yes    |
| < 1.0.6 | ❌ No     |

## Reporting a Vulnerability

If you discover a security vulnerability in DualStream, please **do not** open a public GitHub issue.

Instead, report it privately using one of the following channels:
- **GitHub Security Advisories**: open a private vulnerability report via the **Security → Advisories** tab on [Nadhir-BM/DualStream](https://github.com/Nadhir-BM/DualStream/security/advisories).
- **Direct contact**: email the maintainer at `nadhir.benmabrouk.pro@gmail.com`.

Please include:
- A clear description of the issue and its potential impact.
- Steps to reproduce or a minimal proof of concept.
- Your macOS version and DualStream build number.

You can expect an initial acknowledgment within **72 hours**, and we will coordinate disclosure once a fix is released.

## Security Architecture Notes

- **Local-only credentials**: Console pairing keys (`registKey`, `morningKey`) and PSN OAuth tokens are stored locally on your Mac and are only sent to your PlayStation console or official PlayStation Network endpoints.
- **Encrypted transport**: Remote Play sessions use PlayStation's handshake cipher, `secp256k1` ECDH key agreement, AES-CTR/GMAC stream encryption, and HTTPS/WSS for PSN signaling.
- **No telemetry or third-party tracking**: DualStream has zero external third-party dependencies and does not collect or transmit analytics.
