# Security policy

Phasmoor is a privacy tool: a bug in it can expose the people who rely on it. Please report security problems
privately so a fix can ship before the details are public.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting: open the repository's **Security** tab and choose
**Report a vulnerability**. Please include:

- the affected component (server installer, `phasmoor-server`, `phasmoor-ctl`, desktop app, `phasmoor-helper`)
  and version or commit;
- what an attacker needs (network position, local account, a crafted link, a malicious server) and what they get;
- steps or a proof of concept.

Please do not open public issues for security problems, and do not test against servers you do not own.

You can expect an acknowledgement within a few days. Confirmed issues are fixed in a release and published as a
GitHub security advisory crediting the reporter, unless you prefer not to be named.

## Scope

In scope: leaks around the tunnel (IP, DNS, IPv6, UDP, WebRTC) while Phasmoor reports a protected state;
privilege escalation through `phasmoor-helper`; authentication bypass of the exit control service; injection
through links, server responses or installer options; insecure handling of keys and links.

Out of scope: weaknesses in Tor, Xray or sing-box themselves (report those upstream), browser fingerprinting, and
attacks that need full control of the user's machine or server.
