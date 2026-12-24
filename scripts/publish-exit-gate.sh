#!/usr/bin/env bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail
umask 077

DRY_RUN="false"
SKIP_COMPILE="false"
NPM_TAG="latest"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --skip-compile)
      SKIP_COMPILE="true"
      shift
      ;;
    --tag)
      NPM_TAG="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--dry-run] [--skip-compile] [--tag <npm-dist-tag>]"
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ ! "${NPM_TAG}" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "ERROR: Invalid npm dist-tag: ${NPM_TAG}" >&2
  exit 1
fi

AR_PROJECT="oss-exit-gate-prod"
AR_LOCATION="us"
AR_REPO="otel-operations-js--npm"
REGISTRY_HOST="us-npm.pkg.dev/${AR_PROJECT}/${AR_REPO}"
REGISTRY_URL="https://${REGISTRY_HOST}/"
MANIFEST_BUCKET="gs://oss-exit-gate-prod-projects-bucket/otel-operations-js/npm/manifests"

PACKAGE_DIRS=(
  "packages/opentelemetry-cloud-monitoring-exporter"
  "packages/opentelemetry-cloud-trace-exporter"
  "packages/opentelemetry-cloud-trace-propagator"
  "packages/opentelemetry-resource-util"
)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/otel-ops-js-exit-gate.XXXXXX")"
cleanup() {
  rm -rf "${work_dir}"
}
trap cleanup EXIT

to_publish_dirs=()
to_publish_names=()
to_publish_versions=()

for pkg_dir in "${PACKAGE_DIRS[@]}"; do
  pkg_json="${pkg_dir}/package.json"
  pkg_name="$(jq -er '.name' "${pkg_json}")"
  pkg_version="$(jq -er '.version' "${pkg_json}")"
  encoded_pkg="${pkg_name//\//%2F}"

  meta_file="${work_dir}/npm-meta.json"
  http_code="$(curl -sS -o "${meta_file}" -w '%{http_code}' \
    -H 'Accept: application/vnd.npm.install-v1+json' \
    "https://registry.npmjs.org/${encoded_pkg}")"
  if [[ "${http_code}" == "200" ]]; then
    if jq -e --arg ver "${pkg_version}" '.versions[$ver] != null' "${meta_file}" >/dev/null; then
      echo "Skipping ${pkg_name}@${pkg_version} (already published on registry.npmjs.org)."
    else
      echo "Queued ${pkg_name}@${pkg_version} for publication."
      to_publish_dirs+=("${pkg_dir}")
      to_publish_names+=("${pkg_name}")
      to_publish_versions+=("${pkg_version}")
    fi
  elif [[ "${http_code}" == "404" ]]; then
    echo "Queued ${pkg_name}@${pkg_version} for initial publication (not yet on registry.npmjs.org)."
    to_publish_dirs+=("${pkg_dir}")
    to_publish_names+=("${pkg_name}")
    to_publish_versions+=("${pkg_version}")
  else
    echo "ERROR: Failed to query registry.npmjs.org for ${pkg_name} (HTTP ${http_code})." >&2
    exit 1
  fi
done

if [[ "${#to_publish_dirs[@]}" -eq 0 ]]; then
  echo "All workspace packages are already published on registry.npmjs.org; nothing to do."
  exit 0
fi

if [[ "${DRY_RUN}" == "true" ]]; then
  echo "Dry run complete. Would build, stage to ${REGISTRY_URL}, and trigger OSS Exit Gate (tag: ${NPM_TAG}) for:"
  for i in "${!to_publish_names[@]}"; do
    echo "  - ${to_publish_names[$i]}@${to_publish_versions[$i]}"
  done
  exit 0
fi

if [[ "${SKIP_COMPILE}" != "true" ]]; then
  echo "Compiling packages..."
  npm run compile
fi

echo "Cleaning up prior staged versions in staging repo (${AR_REPO})..."
existing_packages_json="$(gcloud artifacts packages list \
  --project="${AR_PROJECT}" \
  --location="${AR_LOCATION}" \
  --repository="${AR_REPO}" \
  --format=json)"
for i in "${!to_publish_names[@]}"; do
  pkg_name="${to_publish_names[$i]}"
  pkg_version="${to_publish_versions[$i]}"
  existing_pkg="$(jq -r --arg pkg "${pkg_name}" \
    '.[] | select(
      .name == $pkg
      or (.name | endswith("/packages/" + $pkg))
      or (.name | endswith("/packages/" + ($pkg | gsub("/"; "%2F") | gsub("\\+"; "%2B") | gsub("\\^"; "%5E"))))
      or (.name | endswith("/packages/" + ($pkg | @uri)))
    ) | .name' <<< "${existing_packages_json}")"
  if [[ -n "${existing_pkg}" ]]; then
    existing_ver="$(gcloud artifacts versions list \
      --project="${AR_PROJECT}" \
      --location="${AR_LOCATION}" \
      --repository="${AR_REPO}" \
      --package="${pkg_name}" \
      --format=json | jq -r --arg ver "${pkg_version}" \
        '.[] | select(
          .name == $ver
          or (.name | endswith("/versions/" + $ver))
          or (.name | endswith("/versions/" + ($ver | gsub("/"; "%2F") | gsub("\\+"; "%2B") | gsub("\\^"; "%5E"))))
          or (.name | endswith("/versions/" + ($ver | @uri)))
        ) | .name')"
    if [[ -n "${existing_ver}" ]]; then
      echo "Deleting prior staged version ${pkg_name}@${pkg_version}..."
      gcloud artifacts versions delete "${pkg_version}" \
        --project="${AR_PROJECT}" \
        --location="${AR_LOCATION}" \
        --repository="${AR_REPO}" \
        --package="${pkg_name}" \
        --delete-tags \
        --quiet
    fi
  fi
done

pack_dir="${work_dir}/tarballs"
mkdir -p "${pack_dir}"
tarball_paths=()
for i in "${!to_publish_dirs[@]}"; do
  pkg_dir="${to_publish_dirs[$i]}"
  pkg_name="${to_publish_names[$i]}"
  sub_pack="${pack_dir}/pkg-${i}"
  mkdir -p "${sub_pack}"
  (
    cd "${pkg_dir}"
    npm pack --pack-destination "${sub_pack}" >/dev/null
  )
  shopt -s nullglob
  found=("${sub_pack}"/*.tgz)
  if [[ "${#found[@]}" -ne 1 ]]; then
    echo "ERROR: Expected 1 tarball for ${pkg_name}, found ${#found[@]}" >&2
    exit 1
  fi
  tarball="${found[0]}"
  tar_entries="$(tar -tzf "${tarball}")"
  if ! printf '%s\n' "${tar_entries}" | grep -q '^package/build/src/'; then
    echo "ERROR: Expected compiled files under package/build/src/ in tarball: ${tarball}" >&2
    exit 1
  fi
  if printf '%s\n' "${tar_entries}" | grep -Eq '(^|/)(gha-creds-[^/]*\.json|\.npmrc|manifest\.json)$'; then
    echo "ERROR: Refusing to publish tarball containing credentials or manifest metadata: ${tarball}" >&2
    exit 1
  fi
  tarball_paths+=("${tarball}")
done

ACCESS_TOKEN="$(gcloud auth print-access-token)"
if [[ -z "${ACCESS_TOKEN}" ]]; then
  echo "ERROR: Failed to obtain OAuth access token from gcloud (run 'gcloud auth login')." >&2
  exit 1
fi
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  echo "::add-mask::${ACCESS_TOKEN}"
fi

npmrc_path="${work_dir}/.npmrc"
{
  printf 'registry=%s\n' "${REGISTRY_URL}"
  printf '@google-cloud:registry=%s\n' "${REGISTRY_URL}"
  printf '//%s/:always-auth=true\n' "${REGISTRY_HOST}"
  printf '//%s/:_authToken=%s\n' "${REGISTRY_HOST}" "${ACCESS_TOKEN}"
} > "${npmrc_path}"

for i in "${!tarball_paths[@]}"; do
  echo "Staging ${to_publish_names[$i]}@${to_publish_versions[$i]} to ${REGISTRY_URL}..."
  (
    cd "${work_dir}"
    NPM_CONFIG_USERCONFIG="${npmrc_path}" npm publish "${tarball_paths[$i]}" \
      --ignore-scripts \
      --tag "${NPM_TAG}" \
      --access public \
      --provenance=false \
      --registry="${REGISTRY_URL}"
  )
done

packages_json="[]"
for i in "${!to_publish_names[@]}"; do
  short_name="${to_publish_names[$i]#@google-cloud/}"
  packages_json="$(jq \
    --arg name "${short_name}" \
    --arg ver "${to_publish_versions[$i]}" \
    '. + [{ name: $name, version: $ver }]' <<< "${packages_json}")"
done

manifest_path="${work_dir}/manifest.json"
jq -n \
  --argjson pkgs "${packages_json}" \
  --arg tag "${NPM_TAG}" \
  '{
    publish_all: false,
    publishing_groups: [
      {
        namespace: "@google-cloud",
        packages: $pkgs
      }
    ],
    registry_config: {
      npm: {
        tags: [$tag]
      }
    }
  }' > "${manifest_path}"

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
manifest_uri="${MANIFEST_BUCKET}/manifest-${timestamp}-$$.json"
gcloud storage cp --if-generation-match=0 "${manifest_path}" "${manifest_uri}"

echo "Uploaded OSS Exit Gate manifest (tag: ${NPM_TAG}): ${manifest_uri}"
