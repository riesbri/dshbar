# Security

Please report vulnerabilities privately, through **Security > Report a vulnerability** on the GitHub repository. Do not open a public issue. This is a small project, so replies may take a few days.

Only the latest release is supported.

Useful areas to look at:

- the installers, which edit Claude Code and Codex settings and Harness profiles
- the `dshbar-status-writer` helper, which agents run with your privileges
- anything that would store or send prompts, tool content, full paths or session IDs

Another process running as the same user is outside the threat model. See [the threat model](docs/harness-plugin.md#threat-model) for what is covered.
