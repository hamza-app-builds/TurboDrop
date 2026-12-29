## Change summary
<!-- Describe the root cause and the smallest safe change. -->

## Defect register
- [ ] Every related defect uses its existing TD-001 … TD-030 ID; no duplicate IDs created.
- [ ] `docs/DEFECT_REGISTER.md` updated with evidence and current status.
- [ ] `docs/QUALITY_GATE.md` updated if release criteria or evidence changed.
- [ ] No defect marked CLOSED based on code edits alone.

## Required evidence
- [ ] Regression test added or existing test identified.
- [ ] `flutter analyze` passes.
- [ ] `flutter test` passes.
- [ ] Relevant platform build passes.
- [ ] Security review completed for authentication, secrets, permissions and logging.
- [ ] Physical-device/network evidence attached where required; otherwise status remains OPEN/PARTIAL.
- [ ] Build run URL, fix commit SHA and test names recorded in the defect register.

## Release safety
- [ ] No signing keys, passwords, tokens or private data committed.
- [ ] No public release, tag, merge-to-main or publishing action without owner approval.
- [ ] Remaining limitations are explicitly listed.
