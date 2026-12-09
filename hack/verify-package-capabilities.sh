#!/usr/bin/env bash

# Copyright 2026 The Crossplane Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Verify that a published package actually declares the capabilities it
# claims in package/crossplane.yaml, by reading them back out of the real
# pushed image -- never by re-parsing the source file, which proves nothing
# about what the build tooling actually shipped.
#
# This exists because v0.5.1 through v0.5.3 silently shipped with NO
# capabilities at all, for three releases in a row, with nothing in CI to
# catch it: the vendored build/ submodule was pinned to an old
# crossplane/build commit whose CROSSPLANE_CLI_VERSION (v1.20.0) downloads
# the legacy `crank` binary, whose package-meta Go types predate
# spec.capabilities entirely -- so every `xpkg build` silently dropped the
# capabilities declared in package/crossplane.yaml when re-serializing the
# shipped package.yaml. source-file review and `git diff` both looked
# correct throughout; only the real built artifact was wrong. See
# package/crossplane.yaml's own comment for the full root-cause writeup.
#
# This script closes that gap for good: it does not care which CLI version
# built the package, whether the build/ submodule is current, or how the
# capability ends up in the artifact. It reads the capability out of the
# actual bytes a consumer pulls, the same way a real cluster's Crossplane
# RBAC manager does (ProviderRevision.status.capabilities, populated from
# this exact field). If a future change to the build tooling, the Makefile,
# or the build/ submodule ever drops a declared capability again, this
# fails the release before it is signed or promoted -- instead of silently
# shipping a provider that looks like it has a capability it does not.
#
# Usage: hack/verify-package-capabilities.sh <capability> <image-reference>...
#
# Example:
#   hack/verify-package-capabilities.sh safe-start ghcr.io/loafoe/provider-zitadel:v0.5.4

set -euo pipefail

if [[ $# -lt 2 ]]; then
	echo "usage: $0 <capability> <image-reference>..." >&2
	exit 2
fi

readonly want_capability="$1"
shift

# read_manifest mirrors hack/verify-multiarch.sh's fallback: crane first
# (works anonymously against a public registry, no docker login needed),
# docker buildx imagetools as a fallback.
read_manifest() {
	local ref="$1"

	if command -v crane >/dev/null 2>&1 && crane manifest "${ref}" 2>/dev/null; then
		return 0
	fi

	if docker buildx imagetools inspect "${ref}" --raw 2>/dev/null; then
		return 0
	fi

	if ! command -v docker >/dev/null 2>&1; then
		echo "neither crane nor docker is installed" >&2
	elif ! docker buildx version >/dev/null 2>&1; then
		echo "docker buildx is unavailable; install the buildx CLI plugin" >&2
	else
		echo "the registry refused the request; the reference may not exist, or the registry may require a login even for a public image" >&2
	fi

	return 1
}

# fetch_blob streams a layer's decompressed bytes to stdout. `crane blob`
# alone cannot decompress; the layer media type here is always a gzipped
# tar, so pipe through tar to extract package.yaml directly without ever
# writing the layer to disk.
fetch_blob_package_yaml() {
	local ref="$1" digest="$2"
	crane blob "${ref}@${digest}" | tar -xzO package.yaml
}

# provider_meta_doc isolates the single YAML document containing the
# Provider meta (kind: Provider) out of package.yaml, which otherwise
# concatenates the meta document with every CRD the package ships via `---`
# separators -- a CRD's own spec has no "capabilities" key, but matching the
# right document defends against that ever changing.
provider_meta_doc() {
	# Match a line ending in a literal newline within the accumulated `doc`
	# string, not end-of-string ($ anchors to the end of the whole
	# multi-line buffer in awk, not end-of-line) -- `doc` always has more
	# content after the "kind: Provider" line (metadata, spec, ...), so an
	# end-of-string anchor here would never match.
	awk '
		/^---$/ {
			if (doc ~ /kind:[[:space:]]*Provider[[:space:]]*\n/) { print doc; found=1; exit }
			doc = ""
			next
		}
		{ doc = doc $0 "\n" }
		END {
			if (!found && doc ~ /kind:[[:space:]]*Provider[[:space:]]*\n/) print doc
		}
	'
}

doc_has_capability() {
	local doc="$1" capability="$2" block
	block="$(grep -A5 '^[[:space:]]*capabilities:[[:space:]]*$' <<<"${doc}")"
	grep -qx -- "[[:space:]]*- ${capability}" <<<"${block}"
}

manifest_file="$(mktemp)"
reason_file="$(mktemp)"
# shellcheck disable=SC2064 # expand now, the variables outlive the trap body
trap "rm -f '${manifest_file}' '${reason_file}'" EXIT

failed=0

for ref in "$@"; do
	echo "==> ${ref}"

	if ! read_manifest "${ref}" >"${manifest_file}" 2>"${reason_file}"; then
		echo "::error::${ref} could not be read: $(<"${reason_file}")"
		failed=1
		continue
	fi

	media_type="$(jq -r '.mediaType // ""' <"${manifest_file}")"

	# Collect one or more platform manifest digests to check. An index has
	# one per real (non-attestation) platform; a plain manifest is itself
	# the only one to check.
	case "${media_type}" in
	*index* | *manifest.list*)
		# Exclude attestation manifests (buildx gives them platform
		# os/architecture "unknown") and any metadata-only manifest with no
		# platform at all (e.g. the xpkg-extensions layer `up alpha xpkg
		# append` adds for icons/readme/sbom, which reports platform: null,
		# not an "unknown" platform object).
		mapfile -t platform_digests < <(jq -r '
			[ (.manifests // [])[]
			  | select(.platform != null)
			  | select(.platform.os != "unknown" and .platform.architecture != "unknown")
			  | .digest ]
			| .[]
		' <"${manifest_file}")
		;;
	*)
		platform_digests=("${ref##*@}")
		;;
	esac

	if [[ "${#platform_digests[@]}" -eq 0 ]]; then
		echo "::error::${ref} has no platform manifests to check"
		failed=1
		continue
	fi

	for pd in "${platform_digests[@]}"; do
		echo "    checking platform manifest ${pd}"

		layer_digest="$(crane manifest "${ref%%@*}@${pd}" | jq -r '
			[ .layers[] | select(.annotations["io.crossplane.xpkg"] == "base") | .digest ] | .[0] // ""
		')"

		if [[ -z "${layer_digest}" || "${layer_digest}" == "null" ]]; then
			echo "::error::${ref%%@*}@${pd} has no layer annotated io.crossplane.xpkg=base -- is this really a Crossplane package image?"
			failed=1
			continue
		fi

		package_yaml="$(fetch_blob_package_yaml "${ref%%@*}" "${layer_digest}")"
		doc="$(provider_meta_doc <<<"${package_yaml}")"

		if [[ -z "${doc}" ]]; then
			echo "::error::${ref%%@*}@${pd}: could not find a 'kind: Provider' document in package.yaml (base layer ${layer_digest})"
			failed=1
			continue
		fi

		if ! doc_has_capability "${doc}" "${want_capability}"; then
			echo "::error::${ref%%@*}@${pd}: the published package.yaml's Provider meta does NOT declare capability '${want_capability}' (base layer ${layer_digest}). The source file may say otherwise -- this checks the real built artifact, not the source."
			failed=1
			continue
		fi

		echo "    OK: capability '${want_capability}' present in the real published package"
	done
done

if [[ "${failed}" -ne 0 ]]; then
	exit 1
fi

echo "All references declare capability: ${want_capability}"
