# Mobile legal packaging

Linear: `DEN-1401`.

The canonical counsel-review templates live in `sonus-auris/sonus-auris-docs`. This repository carries checked-in mobile renditions under `assets/legal/` so Flutter places the same content in Android and iOS asset bundles.

## Why snapshots instead of symlinks

Cross-repository symlinks are fragile in isolated GitHub Actions checkouts, mobile archive tooling, and source distributions. Legal assets therefore use the same content-addressed principle as Zed packages:

1. preserve the canonical repository, source commit, manifest commit, and source path;
2. render an app-facing Markdown snapshot using a named render profile;
3. pin the exact snapshot SHA-256 in `assets/legal/manifest.json`;
4. verify every digest and source marker in pull-request CI;
5. require explicit approval status, effective date, approval record, and aggregate release approval before a signed build;
6. package `assets/legal/` through `pubspec.yaml` for both Android and iOS.

Repository presence is not legal approval. Draft assets intentionally pass integrity checks but fail release-mode checks.

## Approval procedure

1. Counsel and the privacy, security, product, payments, and release owners approve exact text and jurisdictions.
2. Replace placeholders only in the approved public rendition; preserve the signed or electronic acceptance record outside Git.
3. Update each manifest digest, `approval_status`, `effective_date`, and `approval_record`.
4. Set `release_approved` only after every bundled asset is approved for the target release.
5. Run `python3 scripts/check_legal_assets.py` and then `python3 scripts/check_legal_assets.py --release`.
6. Preserve the checker output with the signed Android or iOS artifact evidence.

The release helpers call the release-mode checker themselves. Bypassing the helper is not an approved release process.
