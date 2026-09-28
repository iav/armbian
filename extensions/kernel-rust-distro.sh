# @description Enables Rust in the Linux kernel (`CONFIG_RUST`) with the target release's own rustc, so out-of-tree Rust modules (DKMS) build on the target with the same compiler. The kernel is built for one release: `RELEASE` goes into the kernel version and the packages' Provides, and linux-headers depend on the exact rustc package.

# Enable Rust in the kernel with the target release's rustc.
#
# A Rust module built on the target must use exactly the rustc that built the
# kernel, down to the distribution build. So the kernel is built with the
# rustc, rustfmt, bindgen and rust-src packages of RELEASE, installed in the
# build container, and linux-headers depend on that rustc package version.
#
# Requirement: the build container runs RELEASE.
#
# The Rust crate metadata of the kernel pins proc-macros built for the build
# host, so a cross build cannot ship ready Rust artifacts for the target. The
# kernel version carries the headers kind, so package names tell them apart:
# - rustbin: native build, linux-headers carry the Rust artifacts and
#   provide linux-headers-BRANCH-LINUXFAMILY-RELEASE-rustbin;
# - rustsrc: cross build, linux-headers carry the rust/ sources and the rustc
#   commands of the kernel build, a header_postinst.d hook rebuilds the Rust
#   crates on the target before DKMS; they provide
#   linux-headers-BRANCH-LINUXFAMILY-RELEASE-rustsrc.
#
# Usage:  ./compile.sh kernel BOARD=... BRANCH=... RELEASE=trixie ENABLE_EXTENSIONS="kernel-rust-distro"
# Do not combine with kernel-rust.

# Supported releases and their exact rustc package version.
declare -g -A KERNEL_RUST_DISTRO_RUSTC=(
	["trixie"]="1.85.1+dfsg1-1+deb13u1"
)

# Set to "yes" to build rust_minimal, rust_print, rust_driver_faux as modules.
RUST_KERNEL_SAMPLES="${RUST_KERNEL_SAMPLES:-no}"

# Resolved by host_dependencies_ready, used by custom_kernel_make_params.
declare -g KERNEL_RUST_DISTRO_SYSROOT=""

# rustbin or rustsrc, see the header.
function _kernel_rust_distro_headers_kind() {
	if [[ "${HOSTARCH:-$(dpkg --print-architecture)}" == "${ARCH}" ]]; then
		echo "rustbin"
	else
		echo "rustsrc"
	fi
}

function extension_prepare_config__kernel_rust_distro() {
	if declare -F add_host_dependencies__add_rust_compiler > /dev/null; then
		exit_with_error "${EXTENSION}: do not enable together with kernel-rust"
	fi
	if [[ -z "${RELEASE}" ]]; then
		exit_with_error "${EXTENSION}: RELEASE must be set, the kernel is built for one release"
	fi
	if [[ -z "${KERNEL_RUST_DISTRO_RUSTC[${RELEASE}]:-}" ]]; then
		exit_with_error "${EXTENSION}: release not supported" "${RELEASE}; supported: ${!KERNEL_RUST_DISTRO_RUSTC[*]}"
	fi

	declare -g KERNEL_IMAGE_EXTRA_PROVIDES="${KERNEL_IMAGE_EXTRA_PROVIDES:+${KERNEL_IMAGE_EXTRA_PROVIDES}, }linux-image-${BRANCH}-${LINUXFAMILY}-${RELEASE}"
	declare -g KERNEL_DTB_EXTRA_PROVIDES="${KERNEL_DTB_EXTRA_PROVIDES:+${KERNEL_DTB_EXTRA_PROVIDES}, }linux-dtb-${BRANCH}-${LINUXFAMILY}-${RELEASE}"
	declare -g KERNEL_HEADERS_EXTRA_PROVIDES="${KERNEL_HEADERS_EXTRA_PROVIDES:+${KERNEL_HEADERS_EXTRA_PROVIDES}, }linux-headers-${BRANCH}-${LINUXFAMILY}-${RELEASE}"
	local kind rustc_version="${KERNEL_RUST_DISTRO_RUSTC[${RELEASE}]}"
	kind="$(_kernel_rust_distro_headers_kind)"
	KERNEL_HEADERS_EXTRA_PROVIDES+=", linux-headers-${BRANCH}-${LINUXFAMILY}-${RELEASE}-${kind}"
	declare -g KERNEL_HEADERS_EXTRA_DEPENDS="${KERNEL_HEADERS_EXTRA_DEPENDS:+${KERNEL_HEADERS_EXTRA_DEPENDS}, }rustc (= ${rustc_version})"
	if [[ "${kind}" == "rustsrc" ]]; then
		KERNEL_HEADERS_EXTRA_DEPENDS+=", rust-src (= ${rustc_version})"
	fi
}

function add_host_dependencies__kernel_rust_distro() {
	display_alert "Adding Rust kernel build dependencies from the distribution" "${EXTENSION}" "info"
	EXTRA_BUILD_DEPS+=("rust::rustc" "rust::rustfmt" "rust::rust-src" "rust::bindgen" "clang::libclang-dev")
}

function host_dependencies_ready__kernel_rust_distro() {
	if [[ "${HOSTRELEASE}" != "${RELEASE}" ]]; then
		exit_with_error "${EXTENSION}: build container runs '${HOSTRELEASE}', target is '${RELEASE}'" "they must match"
	fi
	if [[ "$(_kernel_rust_distro_headers_kind)" == "rustsrc" ]]; then
		display_alert "${EXTENSION}: cross build ${HOSTARCH:-$(dpkg --print-architecture)} -> ${ARCH}" "linux-headers rebuild the Rust crates on the target" "info"
	fi

	local want="${KERNEL_RUST_DISTRO_RUSTC[${RELEASE}]}" have
	have="$(dpkg-query -W -f='${Version}' rustc 2> /dev/null || true)"
	if [[ "${have}" != "${want}" ]]; then
		exit_with_error "${EXTENSION}: rustc package is '${have:-not installed}', expected '${want}'" "update KERNEL_RUST_DISTRO_RUSTC[${RELEASE}]"
	fi

	local tool
	for tool in rustc rustfmt bindgen; do
		[[ -x "/usr/bin/${tool}" ]] || exit_with_error "${EXTENSION}: /usr/bin/${tool} not found"
	done

	KERNEL_RUST_DISTRO_SYSROOT="$(/usr/bin/rustc --print sysroot)"
	if [[ ! -d "${KERNEL_RUST_DISTRO_SYSROOT}/lib/rustlib/src/rust/library" ]]; then
		exit_with_error "${EXTENSION}: Rust library source not found" "${KERNEL_RUST_DISTRO_SYSROOT}/lib/rustlib/src/rust/library"
	fi

	display_alert "Rust toolchain ready" "$(/usr/bin/rustc --version), $(/usr/bin/bindgen --version 2>&1)" "info"
}

function artifact_kernel_version_parts__kernel_rust_distro() {
	# Readable release in the version and file name; rustc version as a short hash.
	local short
	short="$(echo -n "${KERNEL_RUST_DISTRO_RUSTC[${RELEASE}]:-}" | sha256sum | cut -c1-4)"
	artifact_version_parts["_RREL"]="${RELEASE}"
	artifact_version_parts["_RRUSTC"]="rustc${short}"
	artifact_version_parts["_RHDR"]="$(_kernel_rust_distro_headers_kind)"
	artifact_version_part_order+=("0086-_RREL" "0087-_RRUSTC" "0088-_RHDR")
}

function custom_kernel_config__kernel_rust_distro() {
	# https://docs.kernel.org/rust/quick-start.html
	opts_y+=("RUST")

	# RUST depends on !MODVERSIONS || GENDWARFKSYMS; Debian's Rust kernels drop MODVERSIONS too.
	if [[ -f .config ]] && grep -q '^CONFIG_MODVERSIONS=y' .config; then
		display_alert "${EXTENSION}: disabling MODVERSIONS" "CONFIG_RUST needs it off, or GENDWARFKSYMS" "info"
	fi
	opts_n+=("MODVERSIONS")

	if [[ "${RUST_KERNEL_SAMPLES}" == "yes" ]]; then
		display_alert "Enabling Rust sample modules" "${EXTENSION}" "info"
		opts_y+=("SAMPLES" "SAMPLES_RUST")
		opts_m+=("SAMPLE_RUST_MINIMAL" "SAMPLE_RUST_PRINT" "SAMPLE_RUST_DRIVER_FAUX")
	fi
}

function kernel_config_finalized__kernel_rust_distro() {
	# Kconfig drops RUST silently when a dependency of `config RUST` (init/Kconfig) is unmet.
	# shellcheck disable=SC2154 # kernel_work_dir is defined by the kernel build
	if ! grep -q '^CONFIG_RUST=y' "${kernel_work_dir}/.config"; then
		exit_with_error "${EXTENSION}: CONFIG_RUST is not set in the final kernel config" "see the dependencies of 'config RUST' in init/Kconfig"
	fi
}

function pre_package_kernel_headers__kernel_rust_distro() {
	# shellcheck disable=SC2154 # kernel_work_dir is defined in the calling packaging function
	if ! grep -q "^CONFIG_RUST=y" "${kernel_work_dir}/include/config/auto.conf" 2> /dev/null; then
		exit_with_error "${EXTENSION}: kernel built without CONFIG_RUST"
	fi
	if [[ "$(_kernel_rust_distro_headers_kind)" == "rustbin" ]]; then
		_kernel_rust_distro_add_artifacts
	else
		_kernel_rust_distro_add_sources
	fi
}

# Copy relative paths from the kernel tree into linux-headers.
function _kernel_rust_distro_copy_to_headers() {
	# shellcheck disable=SC2154 # headers_target_dir is defined in the calling packaging function
	tar -c -f - -C "${kernel_work_dir}" "$@" | tar -xf - -C "${headers_target_dir}"
	if [[ "${PIPESTATUS[0]}" -ne 0 || "${PIPESTATUS[1]}" -ne 0 ]]; then
		exit_with_error "${EXTENSION}: failed to copy Rust files into linux-headers"
	fi
}

function _kernel_rust_distro_add_artifacts() {
	# Out-of-tree Rust modules need the crate metadata (rust/*.rmeta), proc-macro
	# dylibs (rust/*.so) and, with CONFIG_RUST_INLINE_HELPERS, rust/helpers/*.bc.
	# The set varies per kernel version and config, so copy by glob.
	declare -a rust_artifacts=()
	local f
	for f in "${kernel_work_dir}/rust/"*.rmeta "${kernel_work_dir}/rust/"*.so "${kernel_work_dir}/rust/helpers/"*.bc; do
		if [[ -f "${f}" ]]; then
			rust_artifacts+=("${f#"${kernel_work_dir}/"}")
		fi
	done
	if [[ ${#rust_artifacts[@]} -eq 0 ]]; then
		exit_with_error "${EXTENSION}: CONFIG_RUST=y but no rust/*.rmeta artifacts in the kernel tree"
	fi

	display_alert "Adding Rust artifacts to linux-headers" "${EXTENSION}: ${#rust_artifacts[@]} files" "info"
	_kernel_rust_distro_copy_to_headers "${rust_artifacts[@]}"
}

function _kernel_rust_distro_add_sources() {
	# rust/ without build outputs, keeping the bindgen output and rust/helpers/*.bc,
	# which do not depend on the build host.
	declare -a rust_sources=()
	mapfile -t rust_sources < <(cd "${kernel_work_dir}" && find rust -type f \
		! -name '.*' ! -name '*.o' ! -name '*.rmeta' ! -name '*.so' ! -name '*.rlib' ! -name '*.a' ! -name '*.d')
	if [[ ${#rust_sources[@]} -eq 0 ]]; then
		exit_with_error "${EXTENSION}: no rust/ sources in the kernel tree"
	fi

	# The rustc commands of the kernel build, from kbuild's .cmd files, in build order:
	# make starts a crate after its dependencies are written, so the output mtimes order
	# them; nanoseconds, because parallel jobs finish within one second.
	# The target replays them in the headers directory, where @OBJTREE@ points.
	local cmd_file target
	declare -a rust_targets=()
	for cmd_file in "${kernel_work_dir}/rust/".*.cmd; do
		target="${cmd_file%.cmd}"
		target="${target%/*}/${target##*/.}"
		if [[ "${target}" =~ \.(o|so|rlib)$ && -f "${target}" ]] && grep -q '/rustc ' "${cmd_file}"; then
			rust_targets+=("$(stat -c '%.9Y' "${target}") ${cmd_file}")
		fi
	done
	if [[ ${#rust_targets[@]} -eq 0 ]]; then
		exit_with_error "${EXTENSION}: no rustc commands in rust/.*.cmd"
	fi
	display_alert "Adding Rust sources to linux-headers" "${EXTENSION}: ${#rust_sources[@]} files, ${#rust_targets[@]} rustc commands" "info"
	_kernel_rust_distro_copy_to_headers "${rust_sources[@]}"
	while read -r _ cmd_file; do
		sed -n "1{s/^savedcmd_[^:]*:= *//;s/;.*\$//;s|${kernel_work_dir}|@OBJTREE@|g;p}" "${cmd_file}"
	done < <(printf '%s\n' "${rust_targets[@]}" | sort -n) > "${headers_target_dir}/rust/armbian-rustc.cmds"

	# Runs from the linux-headers postinst, before the dkms hook (run-parts order).
	# shellcheck disable=SC2154 # package_directory is defined in the calling packaging function
	local hook="${package_directory}/etc/kernel/header_postinst.d/armbian-rust-crates"
	mkdir -p "${hook%/*}"
	cat <<- 'RUST_CRATES_HOOK' > "${hook}"
		#!/bin/sh
		# Build the Rust crates of linux-headers for out-of-tree Rust modules.
		# Installed by the Armbian kernel-rust-distro extension.
		set -e
		hdr="/usr/src/linux-headers-$1"
		[ -f "${hdr}/rust/armbian-rustc.cmds" ] || exit 0
		cd "${hdr}"
		echo "Building the Rust crates of linux-headers-$1 - please wait ..."
		sed "s|@OBJTREE@|${hdr}|g" rust/armbian-rustc.cmds | while IFS= read -r cmd; do
			RUSTC_BOOTSTRAP=1 sh -c "${cmd}"
		done
		rm -f rust/*.o rust/.*.d
		echo "Done building the Rust crates of linux-headers-$1."
	RUST_CRATES_HOOK
	chmod 0755 "${hook}"
}

function custom_kernel_make_params__kernel_rust_distro() {
	# Kernel make runs under env -i, so pass the tools as make parameters.
	common_make_params_quoted+=("RUSTC=/usr/bin/rustc" "RUSTFMT=/usr/bin/rustfmt" "BINDGEN=/usr/bin/bindgen")
	common_make_envs+=("RUST_LIB_SRC='${KERNEL_RUST_DISTRO_SYSROOT}/lib/rustlib/src/rust/library'")
}
