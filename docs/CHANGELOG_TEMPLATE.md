# Changelog template

`CHANGELOG.md` follows the Kami changelog format (https://github.com/tw93/Kami).
Every PR edits only the `## [Unreleased]` block. Releases move that block to a
version heading. Old version sections stay unchanged. On a release commit the
new `## [Unreleased]` block may be empty; the format check then validates the
latest versioned section instead.

Rules:

- Put breaking changes first, then features, then fixes. Drop a section that has no entries.
- Use numbered entries with a bold lead-in and a colon, then one short detail.
- One change per entry. Write for users, not for the source tree. Keep each entry to 200 characters or less.
- Keep 1 to 8 entries in `[Unreleased]` by grouping related work. No em dashes or en dashes.
- No Markdown links are required; code names and shortcuts can sit in backticks.

Template:

```markdown
## [Unreleased]

### Breaking changes

1. **What changed**: What users must do about it.

### Features

1. **Feature**: One sentence about what it does.

### Fixes

1. **Area**: What was fixed.
```

Check with `./scripts/check-changelog-format.sh` before pushing.
