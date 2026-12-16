# Security

Dev Project Coordinator runs locally. It reads and writes a local JSON knowledge base and validates project paths against configured base-path allowlists. When the optional local HTTP desk is started, it binds to loopback and requires the persisted desk write token for mutations.

## Data and token handling

- Keep runtime `KnowledgeBase/projects/` and `KnowledgeBase/analytics/` JSON files private and out of version control.
- Do not expose the local desk HTTP port outside loopback without your own authenticated tunnel.
- Never commit desk tokens, `.env` files, or personal workspace paths.

## Reporting a vulnerability

Use GitHub's private advisory form:

https://github.com/M-Pineapple/Dev-Project-Coordinator/security/advisories/new

Do not open a public issue for a vulnerability.
