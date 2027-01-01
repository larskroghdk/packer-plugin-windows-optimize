## Summary

<!-- What changes and why. For behavior changes, describe the before and after. Link issues with `Closes #` or `Refs #`. -->

## Compatibility and security

<!-- Breaking changes to configuration, profiles, the report or the journal, and any effect on WinRM or security. "None" is a fine answer. -->

## Testing

<!-- What you ran. For a live run: Windows release, installation type and profile, with the report attached. -->

- [ ] `make check` passes
- [ ] A bug fix has a test that fails without it
- [ ] Changes to `provisioner/` or the guest scripts ran against a disposable VM, with the report attached
- [ ] The change keeps every rule in [INVARIANTS.md](https://github.com/larskroghdk/packer-plugin-windows-optimize/blob/main/INVARIANTS.md)
- [ ] Documentation matches the new behavior

For a new or changed optimization:

- [ ] It cites a Microsoft source and meets the [acceptance criteria](https://github.com/larskroghdk/packer-plugin-windows-optimize/blob/main/docs/research.md#method)
- [ ] The effect on each declared Windows release and installation type is documented or measured, and side effects are described
