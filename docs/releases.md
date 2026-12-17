# Releases

A release is a signed version of the application component, published to `ghcr.io/lioramilbaum/ocm` under the tag without `v`. The release workflow (`.github/workflows/release.yaml`) builds, signs and publishes the component on a `v*.*.*` tag. A `workflow_dispatch` run on `main` is a rehearsal: it builds, signs, runs Sigstore, checks the version against GHCR and uploads the CTF artifact, but does not publish. Dispatch only from `main`: a run dispatched from a `v*` tag does publish, under the version typed in the input.

Component reference: `oci::ghcr.io/lioramilbaum/ocm//github.com/lioramilbaum/application:<version>`

## Resolve a release

- **By version**: the tag, for example `:0.1.0`. A tag can be moved in GHCR, so do not rely on it alone.
- **By normalised digest** (`@jsonNormalisation.v4alpha3+sha256:<hex>`): the digest that the signatures cover. It stays the same across transfer and signing, so it identifies the content in any registry. Use this form for verification.
- **By OCI digest** (`@sha256:<hex>`): the digest of the stored artifact. It identifies one copy in one registry. The verifier reports it in its log, and the release metadata records it as `ociReference`.

The release's `release.json` asset lists both references, the component digest with its algorithms, the source repository and commit, the SHA-256 of the DER public key, the signature names, and each resource with its identity, type, digest and access.

## Get the public key

Take the key from the GitHub release assets (`application-release-key.pem`), not from GHCR. Release assets can be locked by immutable releases; GHCR tags cannot. Compare the key's SHA-256 (DER) with `publicKeySHA256` in `release.json`. The workflow's step summary shows the same value.

Cross-check the key with the keyless Sigstore signature. That signature confirms that the release workflow signed this component digest, so a key that also verifies the same digest is the key that workflow used. It does not independently prove who owns the key. Write the Sigstore config with `scripts/sigstore.sh`, narrowed to this release's tag (the default also accepts `main`):

```sh
SIGSTORE_IDENTITY_REGEXP='^https://github\.com/lioramilbaum/application/\.github/workflows/release\.yaml@refs/tags/v0\.1\.0$' \
  bash scripts/sigstore.sh
ocm --config build/verify-sigstore.ocmconfig verify cv --signature sigstore \
  "oci::ghcr.io/lioramilbaum/ocm//github.com/lioramilbaum/application:0.1.0@jsonNormalisation.v4alpha3+sha256:<hex>"
```

When both signatures verify on the same component digest, the key is the one that workflow used. Commit that copy to the product repository and pin it there, instead of taking a later version's key from its release page.

## Verify online

With a checkout of this repository, `make` runs the same checks as the workflow:

```sh
make release-verify VERSION=0.1.0 \
  OCM_COMPONENT_REPO=oci::ghcr.io/lioramilbaum/ocm \
  VERIFY_KEY=application-release-key.pem \
  COMPONENT_DIGEST=<hex from release.json>
```

`release-verify` verifies the signature against the pinned normalised digest, then verifies again the OCI digest that the first check reported, and checks that its signature covers `COMPONENT_DIGEST`. Every later read uses that OCI digest. It checks that the signed commit label matches `access.commit` (and `SOURCE_COMMIT` when given), downloads every resource, and writes `build/release/release.json`.

Each image resource is checked against its digest on download. A changed `access.imageReference` (for example, one that points at the other architecture's image) passes the signature check, because access is outside the signed form, but the download fails with a digest mismatch.

The raw `ocm` equivalent needs only `ocm` and a config that holds the key:

```yaml
type: generic.config.ocm.software/v1
configurations:
  - type: credentials.config.ocm.software
    consumers:
      - identity:
          type: RSA/v1alpha1
          algorithm: RSASSA-PSS
          signature: default
        credentials:
          - type: RSACredentials/v1
            publicKeyPEMFile: ./application-release-key.pem
```

```sh
ocm --config verify.ocmconfig verify cv --signature default \
  "oci::ghcr.io/lioramilbaum/ocm//github.com/lioramilbaum/application:0.1.0@jsonNormalisation.v4alpha3+sha256:<hex>"
```

## Re-run a failed release

Re-running a failed job is safe when the rebuilt content is identical: `release-publish` finds the version already published with the same content and does nothing. If the check reports `already published with different content`, the content differs from the published release. Do not overwrite it; release a new version.

## Verify offline

While online, copy the release into a CTF. Images are copied with it (the `localblob` uploader), so the copy needs no registry:

```sh
ocm transfer cv "<ociReference from release.json>" ctf::./application-ctf --recursive --config uploaders.ocmconfig
```

Then, without network access, verify and download from the CTF with the same key config and the expected digest:

```sh
ocm --config verify.ocmconfig verify cv --signature default \
  "ctf::./application-ctf//github.com/lioramilbaum/application:0.1.0@jsonNormalisation.v4alpha3+sha256:<hex>"
ocm --config verify.ocmconfig download resource \
  "ctf::./application-ctf//github.com/lioramilbaum/application:0.1.0@jsonNormalisation.v4alpha3+sha256:<hex>" \
  --identity name=hello-world-image,architecture=amd64 --extraction-policy disable --output hello-world-image-amd64
```

Offline, the default key needs only `ocm`, the CTF, the public key and the expected digest. Verifying the Sigstore signature offline also needs `cosign` and a `TrustedRoot/v1alpha1` file.

## Provenance

| Claim | Covered by the signature | What it tells you |
|---|---|---|
| `access.commit` of `application-source` | no (access is outside the normalised form) | recorded only; do not rely on it |
| Commit label `git.lioramilbaum.github.com/commit` | yes, the label is signed | the key holder asserts the commit. It does not prove that the build used that commit |
| Sigstore signature | yes, a separate signature | proves which workflow and ref signed. The certificate also carries the commit, but OCM's verifier checks only the issuer and identity |

## Limits

- The same workflow publishes the key and the component, so the key is not independent of the publisher. The release page and GHCR are two copies from one workflow run.
- GHCR tags can be moved. Pin the normalised digest in every consumer.
- The overwrite guard (`scripts/release.sh check`) covers only this workflow. A manual `ocm transfer` can still re-tag a version.
- Do not delete untagged versions of `ocm/library/nginx`. The component pins its images by digest, and deleting those versions breaks pulls.
- Immutable releases lock release tags and their assets. They do not lock GHCR tags.

## Interfaces for the product repository

Product composition belongs to the product repository (product#2). This page lists what the application exposes. [Product component](product.md) stays an educational demo of component references.

| Need | Interface |
|---|---|
| Deploy through controllers | Resources `hello-world-deploy`, `hello-world-instance`, `hello-world-rgd`, `hello-world-kustomize`, `hello-world-image` (amd64, arm64) |
| Deploy through the CLI | Resources `hello-world-manifests`, `hello-world-localization`, `hello-world-config`, and `deploy-bundle` |
| SBOM | Resource `hello-world-sbom` |
| Apply and readiness | `scripts/controller.sh apply` and `scripts/controller.sh check`, run from a checkout at the release tag. Inputs: `DEPLOY_FILE`, `INSTANCE_FILE`, `OCM_CONTROLLER_REPO`, `OCM_CONTROLLER_INSECURE`, `E2E_KUBECONFIG`, `TARGET_ARCH` |
| Instance settings | `HelloWorld` spec: `component`, `architecture`, `replicas`, `html`, `insecure` |
| Platform prerequisites | OCM controller, kro, Flux, and `k8s/controller/rbac.yaml`, which is **not** in the component |
| Test fixture only | `make target-bootstrap`; `scripts/sourcectl.sh` and `scripts/targetctl.sh` as reference |
| Version pin | `k8s/controller/deploy.yaml` uses `semver: ">=0.1.0"`. The product must patch it to the exact release version, or the cluster follows newer releases |
| Upgrade, uninstall | No application-level interface exists; `make target-down` deletes the whole cluster. Day 2, out of scope |

Out of scope for this release: product composition, product versioning, delivery packaging, target compatibility validation, and Day 1 delivery end-to-end tests.
