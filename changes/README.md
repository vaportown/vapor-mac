# Release notes

Add one file per user-facing pull request, such as `changes/account-hover-card.md`, with the bullets for the changelog:

```markdown
- Rest the pointer on an account to see when each quota window resets.
```

Leave the version and `CHANGELOG.md` alone. `scripts/cut-release.py` sets the version and collects these files at release time.
