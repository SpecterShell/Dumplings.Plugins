# Network.GitHub

`Invoke-GitHubApi` is a checked-in `Invoke-RestMethod` proxy for GitHub REST and GraphQL. Use `Get-Command Invoke-GitHubApi -Syntax` for its parameter sets. Options such as `-Proxy`, `-NoProxy`, native timeout parameters, `-Headers`, and `-OutFile` follow the proxy's native parameter sets.

The proxy forces bearer authentication with a plain string or `SecureString` supplied to `-Token`, or with `GH_DUMPLINGS_TOKEN` when no token is supplied. There is no anonymous fallback. By default it accepts only HTTPS on port 443 at `api.github.com` or `uploads.github.com`, without userinfo. For official GitHub API requests, strict same-origin `301`/`302`/`303`/`307`/`308` redirects (such as transferred or renamed repositories on `https://api.github.com:443`) preserve bearer authentication per hop, while cross-origin redirects strip credentials, session state, and auth headers permanently for the remainder of the redirect chain and allow only bodyless `GET`/`HEAD` requests. Unauthenticated IP rate-limit responses and cross-origin responses never publish cooldowns onto authenticated `github:cred:*` buckets. `-AllowNonGitHubUri` bypasses the origin guard and the restrictions on `-PreserveAuthorizationOnRedirect` and `-FollowRelLink`; use it only when every target is trusted.

Dictionary bodies passed with `-Body` are serialized to JSON. The proxy supplies JSON request defaults and enumerates top-level response arrays. Native output controls can suppress output. Terminating HTTP failures get GitHub diagnostics when available, and GraphQL `errors` fail even in an HTTP 200 response.

Use the module directly or select it through the [store loader](../../README.md#loading). See the [shared networking reference](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/networking.md#invoke-githubapi) for the request example.

The [owner tests](Tests/GitHubApi.Tests.ps1) cover the proxy parameters, credential guard, and error handling without a token.

Licensed under [Apache 2.0](LICENSE).
