#!/usr/bin/env bash
set -euo pipefail
# Release of the application component to an OCI registry, in three steps:
#   check    prints new or same; dies when OCM_REPO already holds VERSION with different content
#   publish  runs check, then transfers the signed CTF to OCM_REPO when the version is new
#   verify   consumer side: verifies a published component against VERIFY_KEY and COMPONENT_DIGEST,
#            then downloads every resource into build/release/resources
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/registry-credentials.sh
source "$(dirname "$0")/registry-credentials.sh"
# shellcheck source=scripts/bootstrap-bundle.sh
source "$(dirname "$0")/bootstrap-bundle.sh"

require "$OCM" jq openssl

# Gate: jsonNormalisation/v4alpha3 digest pins (ref@jsonNormalisation.v4alpha3+sha256:<hex>) ship in OCM 0.24.0.
_ocm_ver="$("$OCM" version 2>/dev/null | sed -n 's/^[[:space:]]*Version:[[:space:]]*//p' | head -n1 || true)"
_ocm_ver="${_ocm_ver#v}"
_ocm_ver="${_ocm_ver%%-*}"
IFS=. read -r _ocm_major _ocm_minor _ <<<"$_ocm_ver"
# Allow source builds (OCM built from main reports "(devel)")
if [[ "$_ocm_ver" != *"devel"* ]] && { [[ ! "${_ocm_major:-}" =~ ^[0-9]+$ || ! "${_ocm_minor:-}" =~ ^[0-9]+$ ]] \
  || (( _ocm_major == 0 && _ocm_minor < 24 )); }; then
  die "scripts/release.sh requires OCM CLI >= 0.24.0 (found: ${_ocm_ver:-unknown}) — jsonNormalisation/v4alpha3 digest pins first ship in 0.24.0"
fi

# Uploader routing for publish, and the config every other ocm call in this script loads
TRANSFER_CONFIG="${TRANSFER_CONFIG:-$ROOT/transfer.ocmconfig}"
[[ -f "$TRANSFER_CONFIG" ]] || die "TRANSFER_CONFIG file not found: $TRANSFER_CONFIG"
export TRANSFER_CONFIG

RELEASE_DIR="$BUILD_DIR/release"
RELEASE_SIGNATURE="default"
COMMIT_LABEL="git.lioramilbaum.github.com/commit"
RELEASE_STATE=""

# release_ocm ARGS...: runs ocm with TRANSFER_CONFIG. With OCM_REGISTRY_USERNAME/PASSWORD set, the registry
# credentials for OCM_REPO come in on stdin; --config - turns off ~/.ocmconfig, so the credentials come from here only.
release_ocm() {
  if [[ -n "${OCM_REGISTRY_USERNAME:-}" || -n "${OCM_REGISTRY_PASSWORD:-}" ]]; then
    [[ -n "${OCM_REGISTRY_USERNAME:-}" ]] || die "OCM_REGISTRY_USERNAME is required when OCM_REGISTRY_PASSWORD is set"
    [[ -n "${OCM_REGISTRY_PASSWORD:-}" ]] || die "OCM_REGISTRY_PASSWORD is required when OCM_REGISTRY_USERNAME is set"
    render_registry_ocmconfig | "$OCM" --config - --config "$TRANSFER_CONFIG" "$@"
  else
    "$OCM" --config "$TRANSFER_CONFIG" "$@" < /dev/null
  fi
}

# release_signature_digest: prints the hex digest that the default signature in $CTF covers.
# Only jsonNormalisation/v4alpha3 with SHA-256 is accepted, the algorithms the verifier recomputes.
release_signature_digest() {
  local sig hex
  sig="$(release_ocm get cv "ctf::$CTF//$ROOT_COMPONENT:$VERSION" -o json | jq -c --arg n "$RELEASE_SIGNATURE" '.[0].signatures[]? | select(.name==$n) | .digest')"
  [[ -n "$sig" ]] || die "no $RELEASE_SIGNATURE signature in $CTF (run make sign first)"
  [[ "$(jq -r .hashAlgorithm <<< "$sig")" == "SHA-256" ]] || die "signature digest is not SHA-256: $sig"
  [[ "$(jq -r .normalisationAlgorithm <<< "$sig")" == "jsonNormalisation/v4alpha3" ]] || die "signature digest is not jsonNormalisation/v4alpha3: $sig"
  hex="$(jq -r .value <<< "$sig")"
  [[ "$hex" =~ ^[0-9a-f]{64}$ ]] || die "signature digest is not 64 hex characters: $hex"
  echo "$hex"
}

# release_state: sets RELEASE_STATE to new or same. Dies when OCM_REPO holds VERSION with different content,
# and when the registry cannot be asked: only a "component version not found" answer means new.
release_state() {
  [[ -n "${OCM_REPO:-}" ]] || die "OCM_REPO must be set (e.g. oci::ghcr.io/lioramilbaum/ocm)"
  local hex ref err
  hex="$(release_signature_digest)"
  mkdir -p "$RELEASE_DIR"
  printf '%s\n' "$hex" > "$RELEASE_DIR/component-digest"
  ref="$OCM_REPO//$ROOT_COMPONENT:$VERSION"
  if err="$(release_ocm get cv "$ref" 2>&1 >/dev/null)"; then
    if err="$(release_ocm get cv "$ref@jsonNormalisation.v4alpha3+sha256:$hex" 2>&1 >/dev/null)"; then
      RELEASE_STATE=same
    elif [[ "$err" == *"does not match pinned digest"* ]]; then
      die "$VERSION is already published with different content; release a new version"
    else
      echo "$err" >&2
      die "cannot check $ref; not publishing"
    fi
  elif [[ "$err" == *"component version not found"* ]]; then
    RELEASE_STATE=new
  else
    echo "$err" >&2
    die "cannot check $ref; not publishing"
  fi
}

release_check() {
  release_state
  echo "$RELEASE_STATE"
}

release_publish() {
  release_state
  if [[ "$RELEASE_STATE" == same ]]; then
    echo "$VERSION is already published with the same content; nothing to publish"
    return 0
  fi
  bash "$(dirname "$0")/publish.sh"
}

release_verify() {
  [[ -n "${OCM_COMPONENT_REPO:-}" ]] || die "OCM_COMPONENT_REPO must be set (e.g. oci::ghcr.io/lioramilbaum/ocm)"
  [[ -n "${VERIFY_KEY:-}" && -f "$VERIFY_KEY" ]] || die "VERIFY_KEY must be the public key file (PEM) to verify with"
  VERIFY_KEY="$(cd "$(dirname "$VERIFY_KEY")" && pwd)/$(basename "$VERIFY_KEY")"
  [[ "${COMPONENT_DIGEST:-}" =~ ^[0-9a-f]{64}$ ]] || die "COMPONENT_DIGEST must be the 64-hex digest from build/release/component-digest"
  # Registry credentials, when set, belong to the repository this step reads
  OCM_REPO="$OCM_COMPONENT_REPO"
  export OCM_REPO

  local cfg pinned log reference cv_json source_repo commit label identities dl identity file der key_sha
  mkdir -p "$RELEASE_DIR"
  cfg="$RELEASE_DIR/verify.ocmconfig"
  _verify_config "$VERIFY_KEY" "$cfg"

  # Verify against the normalised digest, so the signature and the expected content are checked together
  pinned="$OCM_COMPONENT_REPO//$ROOT_COMPONENT:$VERSION@jsonNormalisation.v4alpha3+sha256:$COMPONENT_DIGEST"
  if ! log="$(release_ocm verify cv "$pinned" --signature "$RELEASE_SIGNATURE" --logformat json --config "$cfg" 2>&1)"; then
    echo "$log" >&2
    die "signature verification failed for $pinned"
  fi
  # Every later read uses the OCI digest the verifier reports, so a moved tag cannot change what is read
  reference="$(jq -rR 'fromjson? | select(type == "object" and .msg == "SIGNATURE VERIFICATION SUCCESSFUL") | .reference' <<< "$log")"
  [[ "$reference" =~ ^[^[:space:]]+@sha256:[0-9a-f]{64}$ ]] || \
    die "verify log has no SIGNATURE VERIFICATION SUCCESSFUL reference with @sha256: '$reference'"

  # Every read below uses $reference. Verify it again, and check that the digest its signature covers is COMPONENT_DIGEST
  release_ocm verify cv "$reference" --signature "$RELEASE_SIGNATURE" --config "$cfg" >/dev/null \
    || die "signature verification failed for $reference"
  cv_json="$(release_ocm get cv "$reference" -o json)"
  jq -e --arg n "$RELEASE_SIGNATURE" --arg v "$COMPONENT_DIGEST" \
    '[.[0].signatures[]? | select(.name==$n) | .digest | select(.hashAlgorithm=="SHA-256" and .normalisationAlgorithm=="jsonNormalisation/v4alpha3" and .value==$v)] | length == 1' \
    <<< "$cv_json" >/dev/null || die "the $RELEASE_SIGNATURE signature of $reference does not cover COMPONENT_DIGEST $COMPONENT_DIGEST"
  source_repo="$(jq -r '.[0].component.sources[] | select(.name=="application-source") | .access.repoUrl' <<< "$cv_json")"
  commit="$(jq -r '.[0].component.sources[] | select(.name=="application-source") | .access.commit' <<< "$cv_json")"
  # The label is signed, so it binds the commit; access.commit is not part of the signature
  label="$(jq -r --arg n "$COMMIT_LABEL" '.[0].component.sources[] | select(.name=="application-source") | .labels[]? | select(.name==$n and .signing==true) | .value' <<< "$cv_json")"
  [[ "$label" =~ ^[0-9a-f]{40}$ ]] || die "signed commit label is missing or not a 40-character commit: '$label'"
  [[ "$label" == "$commit" ]] || die "signed commit label ($label) differs from source access.commit ($commit)"
  if [[ -n "${SOURCE_COMMIT:-}" ]]; then
    [[ "$label" == "$SOURCE_COMMIT" ]] || die "signed commit label ($label) differs from SOURCE_COMMIT ($SOURCE_COMMIT)"
  fi

  # ocm checks each resource digest on download; a changed byte fails here
  # Read the list first: a failing jq here must stop the run, not end the loop early with no downloads
  identities="$(jq -r '.[0].component.resources[] | (["name=\(.name)"] + [(.extraIdentity // {} | to_entries[] | "\(.key)=\(.value)")]) | join(",")' <<< "$cv_json")"
  [[ -n "$identities" ]] || die "$reference has no resources to download"
  dl="$RELEASE_DIR/resources"
  rm -rf "$dl"
  mkdir -p "$dl"
  while IFS= read -r identity; do
    [[ "$identity" =~ ^[A-Za-z0-9._=,-]+$ ]] || die "unsupported resource identity: $identity"
    file="$dl/${identity//[=,]/_}"
    release_ocm download resource "$reference" --identity "$identity" --extraction-policy disable --output "$file" >/dev/null
  done <<< "$identities"

  der="$RELEASE_DIR/public-key.der"
  openssl pkey -pubin -in "$VERIFY_KEY" -outform DER -out "$der" 2>/dev/null
  key_sha="$(sha256 "$der")"
  rm -f "$der"

  jq -n \
    --arg component "$ROOT_COMPONENT" \
    --arg version "$VERSION" \
    --arg repository "$OCM_COMPONENT_REPO" \
    --arg normalised "$pinned" \
    --arg oci "$reference" \
    --arg digest "$COMPONENT_DIGEST" \
    --arg source "$source_repo" \
    --arg commit "$commit" \
    --arg key "$key_sha" \
    --argjson signatures "$(jq -c '[.[0].signatures[]?.name]' <<< "$cv_json")" \
    --argjson resources "$(jq -c '[.[0].component.resources[] | {identity: ({name: .name} + (.extraIdentity // {})), type, digest, access}]' <<< "$cv_json")" \
    '{component: $component, version: $version, repository: $repository,
      normalisedReference: $normalised, ociReference: $oci,
      componentDigest: {value: $digest, hashAlgorithm: "SHA-256", normalisationAlgorithm: "jsonNormalisation/v4alpha3"},
      source: {repository: $source, commit: $commit},
      publicKeySHA256: $key, signatures: $signatures, resources: $resources}' \
    > "$RELEASE_DIR/release.json"
  echo "verified $pinned; resources in $dl; wrote $RELEASE_DIR/release.json"
}

cmd="${1:-}"
case "$cmd" in
  check)   release_check ;;
  publish) release_publish ;;
  verify)  release_verify ;;
  *) die "usage: release.sh check|publish|verify" ;;
esac
