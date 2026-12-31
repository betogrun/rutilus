# Security Policy

## Supported Versions

Rutilus is currently in early development (`0.x`, pre-1.0). Security fixes are applied to the latest minor release on the `main` branch.

| Version | Supported |
| --- | --- |
| `0.x` (latest) | Yes |
| Older `0.x` releases | No |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report suspected vulnerabilities privately using **GitHub Security Advisories**:
- Go to the repository's **Security** tab → **Advisories** → **Report a vulnerability** (`https://github.com/betogrun/rutilus/security/advisories/new`).

Please include:
- A clear description of the issue and affected component(s) (e.g., Ruby core, router, effect bridge, Cloudflare Worker host).
- Minimal reproduction steps or a proof-of-concept test case.
- Any relevant version numbers (Rutilus, Ruby, `@ruby/3.4-wasm-wasi`, `cf`).

We aim to acknowledge reports within a few days and coordinate a fix and disclosure timeline where applicable.

## Shared Responsibility Model

Rutilus aims to provide secure-by-default primitives (such as parameterized SQL effect helpers, Fiber cleanup, bounded request bodies, path traversal guards, CRLF header validation, and `Rutilus::Middleware.secure_headers`).

However, running a web application securely is a shared responsibility:
- **Platform (e.g., Cloudflare Workers):** TLS termination, isolate sandboxing, DDoS mitigation, WAF, and network edge controls.
- **Framework (Rutilus):** Safe request/response primitives, effect bridge safety, and documented security helpers.
- **Application Operator (You):** Authentication and authorization rules, input validation, secret management (e.g., `cf` secrets — never hardcoding credentials in Ruby source), avoiding unsafe dynamic evaluation (`eval`, unescaped HTML, raw string-interpolated SQL), and configuring account/WAF/rate-limiting rules for your deployment.

## No Warranty / Limitation of Liability

Rutilus is open-source software licensed under the [MIT License](LICENSE) and is provided **"AS IS"**, without warranty of any kind. The authors and contributors are not liable for any claims, damages, data breaches, or other liabilities arising from the use of this software in your applications or infrastructure.
