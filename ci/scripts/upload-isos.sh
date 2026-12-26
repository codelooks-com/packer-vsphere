#!/usr/bin/env bash
# Download, checksum-verify, and upload OS install ISOs to the datastore
# locations the Packer builds read from. Idempotent: an ISO already present
# at its datastore path is skipped, so running with "all" is always safe.
# Driven by ci/matrix.json; the iso_url basename must equal the iso_file in
# the line's ci/config var-file (consistency check, fail-fast).
#
# Every ISO must match the publisher's SUMS file (sums_url). A matrix entry
# may also record the ISO's hash in an optional "sha256" field; the ISO must
# then match both. check_iso_updates.py writes the field on a version bump.
#
# Usage: upload-isos.sh <key|all>
# Requires: govc env (GOVC_URL/USERNAME/PASSWORD/INSECURE), jq, curl.
# ISOs are staged in RUNNER_TEMP (the runner work volume) one at a time —
# peak disk use is a single ISO (largest line ~11 GB EL dvd vs 25 Gi volume).
# Disabled matrix entries are processed too: staging an ISO ahead of enabling a line is harmless and idempotent.
set -euo pipefail

selected="${1:?usage: upload-isos.sh <key|all>}"
tmpdir="${RUNNER_TEMP:-/tmp}"
datastore="$(grep -E '^common_iso_datastore ' ci/config/common.pkrvars.hcl | awk -F '"' '{print $2}')"

# Fail closed: a malformed matrix or an empty matrix must fail the run,
# not silently upload nothing (process substitution discards jq's exit
# status). Also catches an empty datastore extraction.
jq -e 'type=="array" and length > 0' ci/matrix.json >/dev/null
test -n "$datastore"

matched=0
while IFS= read -r entry; do
	key="$(jq -r '.key' <<<"$entry")"
	if [ "$selected" != "all" ] && [ "$selected" != "$key" ]; then
		continue
	fi
	matched=$((matched + 1))
	if [ "$(jq -r 'has("iso_url")' <<<"$entry")" != "true" ]; then
		echo "MANUAL-ISO ${key}: licensed media staged by hand — skipping"
		continue
	fi
	iso_url="$(jq -r '.iso_url' <<<"$entry")"
	sums_url="$(jq -r '.sums_url' <<<"$entry")"
	ds_path="$(jq -r '.iso_datastore_path' <<<"$entry")"
	cfg="$(jq -r '.config' <<<"$entry")"
	file="$(basename "$iso_url")"

	# Optional recorded hash. Test for the key, not the value: an empty or
	# malformed sha256 must stop the run, not count as "none recorded".
	recorded=""
	if [ "$(jq -r 'has("sha256")' <<<"$entry")" = "true" ]; then
		recorded="$(jq -r '.sha256' <<<"$entry")"
		if ! [[ "$recorded" =~ ^[0-9a-fA-F]{64}$ ]]; then
			echo "ERROR: ${key}: sha256 in ci/matrix.json is not a 64-digit hex value" >&2
			exit 1
		fi
	fi

	if ! grep -q "\"${file}\"" "ci/config/${cfg}"; then
		echo "ERROR: ${file} (matrix iso_url) not found in ci/config/${cfg} — bump both together" >&2
		exit 1
	fi

	if [ -n "$(govc datastore.ls -ds "$datastore" "${ds_path}/${file}" 2>/dev/null)" ]; then
		echo "SKIP ${key}: [${datastore}] ${ds_path}/${file} already present"
		continue
	fi

	echo "DOWNLOAD ${key}: ${iso_url}"
	curl -fL --retry 3 -o "${tmpdir}/${file}" "$iso_url"

	# SUMS formats: coreutils "<hash>  <file>" (ubuntu/debian, file may be
	# *-prefixed) and BSD "SHA256 (<file>) = <hash>" (rocky/alma CHECKSUM —
	# algorithm-anchored: EL CHECKSUM files may list several algorithms).
	expected="$(curl -fL --retry 3 "$sums_url" | awk -v f="$file" \
		'($1 == "SHA256" && $2 == "(" f ")") {print $4} ($2 == f || $2 == "*" f) {print $1}' | head -n 1)"
	if [ -z "$expected" ]; then
		echo "ERROR: ${file} not found in ${sums_url}" >&2
		exit 1
	fi
	echo "${expected}  ${tmpdir}/${file}" | sha256sum -c -

	# After the SUMS check, so that a failure here means one thing: the
	# publisher now lists another hash for this file name than the recorded one.
	if [ -n "$recorded" ] && ! echo "${recorded}  ${tmpdir}/${file}" | sha256sum -c -; then
		echo "ERROR: ${key}: ${file} matches ${sums_url} but not the sha256 recorded in ci/matrix.json — not uploaded" >&2
		echo "  recorded:  ${recorded}" >&2
		echo "  published: ${expected}" >&2
		echo "  If the publisher re-issued this file, update sha256 in ci/matrix.json; otherwise do not use it." >&2
		exit 1
	fi

	# Upload to a temp name, then rename into place (a same-datastore mv is a
	# metadata operation): an interrupted upload can only ever leave a
	# .partial object, which the existence check above ignores — the final
	# path never holds a truncated ISO.
	echo "UPLOAD ${key}: [${datastore}] ${ds_path}/${file}"
	govc datastore.upload -ds "$datastore" "${tmpdir}/${file}" "${ds_path}/.${file}.partial"
	govc datastore.mv -ds "$datastore" "${ds_path}/.${file}.partial" "${ds_path}/${file}"
	rm -f "${tmpdir}/${file}"
done < <(jq -c '.[]' ci/matrix.json)

if [ "$matched" -eq 0 ]; then
	echo "ERROR: no matrix entry matched key '${selected}'" >&2
	exit 1
fi
