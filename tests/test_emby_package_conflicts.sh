#!/usr/bin/env bash

# Regression test for the emby-server pacman transaction in build/root/install.sh.
#
# The 4.10.2.0-2-01 image build failed in pacman with:
#   error: failed to commit transaction (conflicting files)
#   /usr/lib/libSkiaSharp.so exists in both 'skia-sharp' and 'skia-sharp2'
# because install.sh requested legacy skia-sharp while emby-server now depends
# on skia-sharp2.
#
# install.sh installs to absolute root paths, so it cannot run unprivileged on
# the host. This test evaluates the real pacman_packages assignments from
# install.sh, resolves the requested packages plus their repository dependencies
# using the Arch package metadata snapshot in tests/fixtures/arch-packages.json,
# and performs the same file ownership conflict check pacman does before
# committing a transaction.
#
# Prerequisites: bash, jq.
# Run with: bash tests/test_emby_package_conflicts.sh
#
# Refreshing the fixture snapshot: query the Arch package API for metadata,
#   curl -G --data-urlencode 'name=<pkg>' https://archlinux.org/packages/search/json/
# and the file list endpoint,
#   curl https://archlinux.org/packages/<repo>/<arch>/<pkg>/files/json/
# then update depends/files for the packages install.sh requests and their deps.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly INSTALL_SH="${REPO_ROOT}/build/root/install.sh"
readonly FIXTURE="${REPO_ROOT}/tests/fixtures/arch-packages.json"

# fail loudly instead of silently skipping dependency and file lookups
if ! command -v jq >/dev/null 2>&1; then
	echo "FAIL: jq is required to run this test" >&2
	exit 2
fi
if ! jq -e . "${FIXTURE}" >/dev/null 2>&1; then
	echo "FAIL: fixture ${FIXTURE} is not valid JSON" >&2
	exit 2
fi

# evaluate the pacman_packages assignments from install.sh (including += lines)
function extract_pacman_packages() {

	local install_sh="${1}"
	local assignment_block
	assignment_block="$(grep -E '^[[:space:]]*pacman_packages(\+)?=' "${install_sh}" || true)"
	if [[ -z "${assignment_block}" ]]; then
		echo "FAIL: no pacman_packages assignment found in ${install_sh}" >&2
		return 1
	fi
	if grep -qE '^[[:space:]]*pacman_packages\+?=\(' <<<"${assignment_block}" ||
		grep -qE '\\$' <<<"${assignment_block}"; then
		echo "FAIL: unsupported pacman_packages assignment form (array or continuation) in ${install_sh}" >&2
		return 1
	fi
	local script="${assignment_block}"$'\nprintf "%s\\n" "${pacman_packages}"\n'

	bash -c "${script}"
}

function assert_packages_in_fixture() {

	local pkg
	for pkg in "${@}"; do
		if ! jq -e --arg p "${pkg}" 'has($p)' "${FIXTURE}" >/dev/null; then
			echo "FAIL: package '${pkg}' requested by ${INSTALL_SH} is missing from ${FIXTURE}" >&2
			return 1
		fi
	done
}

# build_transaction <explicit packages...>
# Prints the requested packages plus dependencies known to the metadata fixture.
function build_transaction() {

	local pkg dep
	local -a queue=("${@}")
	local -A in_tx=()

	while ((${#queue[@]} > 0)); do
		pkg="${queue[0]}"
		queue=("${queue[@]:1}")
		[[ -z "${in_tx[${pkg}]:-}" ]] || continue
		in_tx["${pkg}"]=1
		while IFS= read -r dep; do
			[[ -n "${dep}" ]] || continue
			[[ -z "${in_tx[${dep}]:-}" ]] && queue+=("${dep}")
		done < <(jq -r --arg p "${pkg}" '.[$p].depends[]? // empty' "${FIXTURE}")
	done

	printf '%s\n' "${!in_tx[@]}" | sort
}

# file_conflicts_for_packages <raw package list>
# Prints pacman-style conflict lines for the transaction; empty when clean.
function file_conflicts_for_packages() {

	local raw_packages="${1}"
	local -a explicit_packages
	read -r -a explicit_packages <<<"${raw_packages//$'\n'/ }"
	if ((${#explicit_packages[@]} == 0)); then
		echo "FAIL: no packages provided to evaluate" >&2
		return 1
	fi
	assert_packages_in_fixture "${explicit_packages[@]}" || return 1

	local -a transaction
	mapfile -t transaction < <(build_transaction "${explicit_packages[@]}")

	local -a file_owners=()
	local pkg file
	for pkg in "${transaction[@]}"; do
		while IFS= read -r file; do
			[[ -n "${file}" ]] || continue
			file_owners+=("${file}"$'\t'"${pkg}")
		done < <(jq -r --arg p "${pkg}" '.[$p].files[]? // empty' "${FIXTURE}")
	done

	if ((${#file_owners[@]} == 0)); then
		return 0
	fi

	printf '%s\n' "${file_owners[@]}" | sort | awk -F'\t' '
    NF == 0 { next }
    $1 == prev_file {
      if (!reported[$1]) {
        printf "%s exists in both '\''%s'\'' and '\''%s'\''\n", $1, prev_pkg, $2
        reported[$1] = 1
      }
    }
    { prev_file = $1; prev_pkg = $2 }
  '
}

function test_pacman_package_transaction_has_no_file_conflicts() {

	local raw_packages conflicts
	if ! raw_packages="$(extract_pacman_packages "${INSTALL_SH}")"; then
		return 1
	fi
	local -a explicit_packages
	read -r -a explicit_packages <<<"${raw_packages//$'\n'/ }"
	if ((${#explicit_packages[@]} == 0)); then
		echo "FAIL: no pacman_packages found in ${INSTALL_SH}" >&2
		return 1
	fi
	assert_packages_in_fixture "${explicit_packages[@]}" || return 1

	local -a transaction
	mapfile -t transaction < <(build_transaction "${explicit_packages[@]}")

	local pkg covered=0 known=0
	for pkg in "${transaction[@]}"; do
		if jq -e --arg p "${pkg}" 'has($p)' "${FIXTURE}" >/dev/null; then
			known=$((known + 1))
			if jq -e --arg p "${pkg}" '(.[$p].files | length) > 0' "${FIXTURE}" >/dev/null; then
				covered=$((covered + 1))
			fi
		fi
	done

	if ((covered == 0)); then
		echo "FAIL: no transaction package has file metadata in ${FIXTURE}" >&2
		return 1
	fi
	if ! conflicts="$(file_conflicts_for_packages "${raw_packages}")"; then
		return 1
	fi
	if [[ -n "${conflicts}" ]]; then
		echo "FAIL: pacman transaction for '${raw_packages}' has conflicting files:" >&2
		printf '%s\n' "${conflicts}" >&2
		return 1
	fi
	echo "PASS: pacman transaction for '${raw_packages}' has no conflicting files (${covered}/${#transaction[@]} transaction packages have file metadata in the snapshot)"
	local absent=$((${#transaction[@]} - known))
	if ((absent > 0)); then
		echo "WARN: ${absent} transaction package(s) absent from the fixture snapshot were not checked"
	fi
}

function test_conflict_detector_reports_legacy_skia_sharp_conflict() {

	local conflicts
	if ! conflicts="$(file_conflicts_for_packages "dotnet-runtime skia-sharp sqlite emby-server")"; then
		return 1
	fi
	local expected="usr/lib/libSkiaSharp.so exists in both 'skia-sharp' and 'skia-sharp2'"
	if [[ "${conflicts}" != *"${expected}"* ]]; then
		echo "FAIL: conflict detector did not report '${expected}' when skia-sharp is requested (got: '${conflicts}')" >&2
		return 1
	fi
	echo "PASS: conflict detector reports the skia-sharp/skia-sharp2 file conflict when skia-sharp is requested"
}

FAILURES=0
test_pacman_package_transaction_has_no_file_conflicts || FAILURES=$((FAILURES + 1))
test_conflict_detector_reports_legacy_skia_sharp_conflict || FAILURES=$((FAILURES + 1))

if ((FAILURES > 0)); then
	echo "${FAILURES} test(s) failed"
	exit 1
fi
echo "all tests passed"
