#!/usr/bin/env nu

use std/log

# Arch Linux ARM Package Builder - Nushell version
# Reads configuration from update.jsonc and builds/copies packages.
#
# Incremental mode: the published Pages site carries manifest.json
# ({pkgname: content-hash of packages/<name>/}). Only packages whose
# directory hash changed, that are listed in FORCE_PACKAGES, or that are
# missing from the published repo database are rebuilt. plan.json records
# the delta for the deploy job, which merges everything into the site.

const PACKAGER = "Umar Alfarouk <medrivia@gmail.com>"
const OUTPUT_DIR = "/work"
const PACKAGES_DIR = "/home/builder/packages"
const PREBUILT_DIR = "/work/prebuilt"
mut ARCH_DIR = $env.TARGET_ARCH? | default "aarch64"
$ARCH_DIR = $"/work/($ARCH_DIR)"

log info "Starting Arch Linux ARM Package Builder"

# Get host UID/GID for proper file ownership
let host_uid = ($env.HOST_UID? | default "1001")
let host_gid = ($env.HOST_GID? | default "1001")

log info $"Host UID: ($host_uid), Host GID: ($host_gid)"

# Disable pacman sandbox (Landlock not supported in container)
log info "Configuring pacman..."
try {
	^sed -i 's|^#\?DisableSandbox.*|DisableSandbox|' /etc/pacman.conf
} catch {
	echo "DisableSandbox" | save -af /etc/pacman.conf
}

# Create builder user with same UID as host to avoid permission issues
log info "Setting up builder user..."
try {
	^useradd -m -u $host_uid builder
} catch {}

# Configure sudo: allow builder to run pacman without password
log info "Configuring sudo for builder..."
"builder ALL=(ALL) NOPASSWD: /usr/bin/pacman" | save -f /etc/sudoers.d/builder
^chmod 440 /etc/sudoers.d/builder

# Import keyring (Arch Linux ARM or standard Arch depending on target)
let target_arch = ($env.TARGET_ARCH? | default "aarch64")
if $target_arch == "aarch64" {
	log info "Importing Arch Linux ARM keyring..."
	^pacman-key --init
	^pacman-key --populate archlinuxarm
} else {
	log info "Importing Arch Linux keyring..."
	^pacman-key --init
	^pacman-key --populate archlinux
}

# Upgrade system packages
log info "Upgrading system packages..."
^pacman -Syu --noconfirm

# Configure makepkg
log info "Configuring makepkg..."
$"\nPACKAGER=\"($PACKAGER)\"" | save -a /etc/makepkg.conf

# Prepare directories
log info "Preparing directories..."
mkdir $ARCH_DIR
^chown -R builder:builder $OUTPUT_DIR
^cp -r $"($OUTPUT_DIR)/packages" /home/builder/packages
^chown -R builder:builder /home/builder/packages

# Load package configuration from update.jsonc
log info "Loading package configuration from update.jsonc..."

let update_jsonc = $"($OUTPUT_DIR)/update.jsonc"

if not ($update_jsonc | path exists) {
	log error $"update.jsonc not found at ($update_jsonc)"
	exit 1
}

let packages = (
	open --raw $update_jsonc
	| from json
	| sort-by priority
)

# Filter packages by target architecture (arch is array of supported arches)
let packages = (
	$packages
	| where { |pkg|
		let pkg_arch = ($pkg.arch? | default ["aarch64", "x86_64"])
		$target_arch in $pkg_arch
	}
)

log info $"Found ($packages | length) package\(s)"
log info $"Packages: ($packages | get pkgname | str join ', ')"

# Separate into build and prebuilt lists
let build_packages = ($packages | where build == true)

# Entries whose package directory does not exist (yet) are skipped with a
# warning instead of crashing the whole pipeline — a package can be announced
# in update.jsonc before its PKGBUILD lands in packages/.
let missing_dirs = ($build_packages | where {|pkg| not (($PACKAGES_DIR + '/' + $pkg.pkgname) | path exists) })
let build_packages = ($build_packages | where {|pkg| (($PACKAGES_DIR + '/' + $pkg.pkgname) | path exists) })
$missing_dirs | each {|pkg| log warning $"Package dir not found, skipping build: ($pkg.pkgname)" }
let prebuilt_packages = ($packages | where build == false)

log info $"Prebuilt packages: ($prebuilt_packages | length)"
log info $"Packages to build: ($build_packages | length)"

# ---------------------------------------------------------------------------
# Incremental plan phase
# ---------------------------------------------------------------------------

let site_base = ($env.SITE_BASE? | default "https://mdrv.github.io/alarm")
let cache_bust = $"($env.GITHUB_RUN_ID? | default 'local')-($env.GITHUB_RUN_ATTEMPT? | default '1')"

# Recursively list every regular file (and symlink) under a directory.
def walk_files [dir: string] {
	mut out = []
	for entry in (ls -a $dir) {
		if $entry.type == "file" or $entry.type == "symlink" {
			$out = ($out | append $entry.name)
		} else if $entry.type == "dir" {
			$out = ($out | append (walk_files $entry.name))
		}
	}
	$out
}

# Deterministic content hash of a package directory: sorted relative paths
# plus per-file sha256, hashed again. File modes and mtimes are ignored so
# regenerated checkouts hash identically.
def dir_hash [dir: string] {
	let dir = ($dir | str trim -r -c '/')
	let files = (walk_files $dir | sort)
	$files
	| each {|f|
		let rel = ($f | str replace $"($dir)/" "")
		$"($rel):(open --raw $f | hash sha256)"
	}
	| str join (char newline)
	| hash sha256
}

# Read one %FIELD% value from a pacman db desc file.
def desc_field [path: string, field: string] {
	let lines = (open --raw $path | lines)
	let hits = ($lines | enumerate | where {|r| $r.item == $field})
	if ($hits | is-empty) {
		null
	} else {
		let idx = ($hits | first | get index)
		if ($idx + 1 < ($lines | length)) {
			$lines | get ($idx + 1)
		} else {
			null
		}
	}
}

# Parse a pacman repo database tarball into entry records.
def db_entries [db_path: string] {
	let tmp = (mktemp -d)
	tar -xzf $db_path -C $tmp
	let entries = (
		ls $"($tmp)/*/"
		| each {|d|
			let desc = $"($d.name)/desc"
			if not ($desc | path exists) {
				{ name: null, filename: null, sha256: null, version: null }
			} else {
				{
					name: (desc_field $desc "%NAME%"),
					filename: (desc_field $desc "%FILENAME%"),
					sha256: (desc_field $desc "%SHA256SUM%"),
					version: (desc_field $desc "%VERSION%"),
				}
			}
		}
		| where {|e| $e.name != null and $e.filename != null}
	)
	rm -rf $tmp
	$entries
}

# The published manifest maps pkgname -> packages/<name>/ content hash.
log info "Fetching published manifest..."
let fetched_manifest = (try { http get $"($site_base)/manifest.json?v=($cache_bust)" } catch { {} })
let manifest = (if (($fetched_manifest | describe) | str starts-with "record") { $fetched_manifest } else { {} })

# The published repo database tells us which packages are already live for
# this arch (guards against the manifest being ahead of the actual site).
log info "Fetching published repo database..."
let published = (
	try {
		let tmpdb = (mktemp)
		http get $"($site_base)/($target_arch)/mdrv.db.tar.gz?v=($cache_bust)" | save -f $tmpdb
		let entries = (db_entries $tmpdb)
		rm -f $tmpdb
		$entries
	} catch {|err|
		if ($err.msg | str contains "404") {
			log warning "No published database yet (fresh site) — building everything"
			[]
		} else {
			log error $"Failed to fetch published database: ($err.msg)"
			exit 1
		}
	}
)
let published_names = (if ($published | is-empty) { [] } else { $published | get name })

# Parse force list from dispatch inputs
let force_list = (
	$env.FORCE_PACKAGES? | default "" | split row "," | str trim | where {|s| $s != ""} | uniq
)
# Hard-fail only names that don't exist in update.jsonc at all. A valid
# pkgbase built for the *other* arch is simply a no-op here (its job will
# honor it), so it must not kill this arch's run.
let every_cfg_name = (open --raw $update_jsonc | from json | get pkgname)
let unknown_force = ($force_list | where {|f| not ($f in $every_cfg_name)})
if ($unknown_force | is-not-empty) {
	log error $"FORCE_PACKAGES contains names that are not buildable packages: ($unknown_force | str join ', ')"
	exit 1
}
let build_all_on = (($env.BUILD_ALL? | default "") | str lowercase) == "true"

# Decide what to build. A package is skipped only when its hash matches the
# manifest AND it is present in the published database for this arch.
log info "Planning incremental build..."
mut to_build = []
mut skipped = []
for pkg in $build_packages {
	let name = $pkg.pkgname
	let dir = $"($PACKAGES_DIR)/($name)"
	let hash = (dir_hash $dir)
	let manifest_hash = ($manifest | get -o $name)
	let forced = ($name in $force_list)
	let changed = ($manifest_hash == null) or ($manifest_hash != $hash)
	let in_db = ($name in $published_names)
	if $build_all_on or $forced or $changed or (not $in_db) {
		log info $"Will build: ($name) [forced=($forced) changed=($changed) missing-from-db=(not $in_db)]"
		$to_build = ($to_build | append { name: $name, hash: $hash, prio: $pkg.priority })
	} else {
		$skipped = ($skipped | append $name)
	}
}
let to_build_names = ($to_build | get name)

log info $"Plan: build=($to_build | length) skip=($skipped | length)"
if ($skipped | is-not-empty) {
	log info $"Skipping unchanged: ($skipped | str join ', ')"
}

# Copy prebuilt packages from prebuilt directory (deploy shadows/keeps them
# against the baseline; x86_64 matches none of them).
mut build_failed = false

if ($PREBUILT_DIR | path exists) {
	log info $"Copying prebuilt packages from ($PREBUILT_DIR)..."

	let arch_pattern = (['(' $target_arch '|any)\.pkg\.tar\.(zst|xz)$'] | str join)

	let prebuilt_files = (
		ls $PREBUILT_DIR
		| where name =~ $arch_pattern
	)

	if ($prebuilt_files | length) > 0 {
		for file in $prebuilt_files {
			log info $"  Copying: ($file.name)"
			cp $file.name $ARCH_DIR
		}
	} else {
		log warning $"No prebuilt files found in ($PREBUILT_DIR)"
	}
} else {
	log warning $"Prebuilt directory not found: ($PREBUILT_DIR)"
}

# Resolve internal dependencies declared in each PKGBUILD and topologically
# sort the build order: a package builds only after the repo packages it
# depends on (priority breaks ties within a dependency wave).
log info "Resolving internal dependencies..."

let pkg_names = ($packages | get pkgname)

# Full dependency map over every buildable package — needed both for the
# build order and for the transitive baseline-install closure below.
let dep_map = (
	$build_packages
	| each {|pkg|
		let pkgdir = $"($PACKAGES_DIR)/($pkg.pkgname)"
		let declared = (
			do { cd $pkgdir; bash -c 'source ./PKGBUILD >/dev/null 2>&1; echo "${depends[*]} ${makedepends[*]}"' | complete }
			| get stdout
			| str trim
			| split row ' '
			| uniq
			| where {|d| $d in $pkg_names }
		)
		{ name: $pkg.pkgname, deps: $declared, prio: $pkg.priority }
	}
)

mut build_order = []
mut remaining = ($dep_map | where {|e| $e.name in $to_build_names })
mut satisfied = (
	$prebuilt_packages | get pkgname | append $skipped | append ($missing_dirs | get pkgname)
)
while ($remaining | is-not-empty) {
	let sat = $satisfied
	let ready = (
		$remaining
		| each {|e| { name: $e.name, prio: $e.prio, pending: ($e.deps | where {|d| not ($d in $sat) }) } }
		| where {|e| ($e.pending | is-empty) }
	)
	if ($ready | is-empty) {
		log error $"Unresolvable internal dependencies among: ($remaining | get name | str join ', ')"
		exit 1
	}
	let wave = ($ready | sort-by prio | get name)
	$build_order = ($build_order | append $wave)
	$satisfied = ($satisfied | append $wave)
	$remaining = ($remaining | where {|e| not ($e.name in $wave) })
}

log info $"Build order: ($build_order | flatten | str join ' -> ')"

# Pre-install baseline copies of every skipped/external repo dependency the
# packages being built need (transitive through the full dependency map).
# Built-in-run dependencies are installed by the build loop itself.
mut to_install = []
mut stack = $to_build_names
while ($stack | is-not-empty) {
	let name = ($stack | first)
	$stack = ($stack | skip 1)
	let entry = ($dep_map | where {|e| $e.name == $name} | first)
	for d in $entry.deps {
		if (not ($d in $to_build_names)) and (not ($d in $to_install)) {
			$to_install = ($to_install | append $d)
		}
	}
}

for name in $to_install {
	# Prefer a prebuilt file when the repo ships one for this package.
	if ($PREBUILT_DIR | path exists) {
		let pre_files = (
			ls $PREBUILT_DIR
			# single-quoted concat: bare (zst|xz) parens must not be
			# parsed as a command call inside an interpolated string;
			# the leading "/" anchors the pkgbase at the basename start
			| where name =~ ("/" + $name + "-[0-9].*[.]pkg[.]tar[.](zst|xz)$")
		)
		if ($pre_files | is-not-empty) {
			let file = ($pre_files | first | get name)
			log info $"Installing prebuilt dependency ($name) from prebuilt/"
			cp $file $ARCH_DIR
			let result = (^pacman -U --noconfirm $file | complete)
			if $result.exit_code != 0 {
				log warning $"Failed to install prebuilt dependency ($name): ($result.stderr)"
			}
			continue
		}
	}
	let hits = ($published | where {|e| $e.name == $name})
	if ($hits | is-empty) {
		log warning $"No baseline package found for skipped dependency ($name)"
		continue
	}
	let entry = ($hits | first)
	let filename = ($entry.filename | path basename)
	if ($entry.filename | str contains "/") or ($filename | str contains "..") {
		log error $"Suspicious filename in published db for ($name): ($entry.filename)"
		exit 1
	}
	let dest = (mktemp)
	let ok = (try {
		http get $"($site_base)/($target_arch)/($entry.filename)?v=($cache_bust)" | save -f $dest
		true
	} catch { false })
	if not $ok {
		rm -f $dest
		log warning $"Baseline file for ($name) not fetchable — continuing without pre-install"
		continue
	}
	let got = (open --raw $dest | hash sha256)
	let want = ($entry.sha256 | default "")
	if ($want != "") and ($got != $want) {
		log error $"sha256 mismatch for baseline ($filename): expected ($want), got ($got)"
		exit 1
	}
	log info $"Installing baseline dependency ($name) -> ($filename)"
	let result = (^pacman -U --noconfirm $dest | complete)
	if $result.exit_code != 0 {
		log warning $"Failed to install baseline dependency ($name): ($result.stderr)"
	}
	rm -f $dest
}

# Build loop
mut changed_entries = []
mut failed_names = []

for pkgname in ($build_order | flatten) {
	let pkgdir = $"($PACKAGES_DIR)/($pkgname)"

	log info $"Building: ($pkgname)"

	if not ($pkgdir | path exists) {
		log warning $"Package directory not found: ($pkgdir)"
		continue
	}

	cd $pkgdir

	# Build using makepkg as builder user
	let result = (
		^sudo -u builder bash -c $"PKGDEST='($ARCH_DIR)' makepkg --needed --syncdeps --noconfirm -f"
		| complete
	)

	if $result.exit_code != 0 {
		log warning $"Failed to build ($pkgname)"
		# Dump makepkg output so the failure cause is visible in CI logs
		print $"--- makepkg stdout for ($pkgname) ---(char newline)($result.stdout)"
		print $"--- makepkg stderr for ($pkgname) ---(char newline)($result.stderr)"
		$build_failed = true
		$failed_names = ($failed_names | append $pkgname)
		cd $PACKAGES_DIR
		continue
	}

	# Collect every produced package file (includes -debug style splits).
	let pattern = $pkgname + '-.*\.pkg\.tar\.(zst|xz)$'
	let pkg_files = (
		ls $ARCH_DIR
		| where name =~ $pattern
		| get name
	)

	if ($pkg_files | is-empty) {
		log error $"Built package file for ($pkgname) not found in ($ARCH_DIR)"
		$build_failed = true
		$failed_names = ($failed_names | append $pkgname)
		cd $PACKAGES_DIR
		continue
	}

	# Install the freshly built package so packages that declare it as a
	# dependency (in their PKGBUILD) can build later in this run.
	log info $"Installing ($pkg_files)..."
	let install_result = (^pacman -U --noconfirm ...$pkg_files | complete)
	if $install_result.exit_code != 0 {
		log error $"Failed to install ($pkg_files): ($install_result.stderr)"
		$build_failed = true
	}

	let entry_hash = ($to_build | where {|e| $e.name == $pkgname} | first | get hash)
	$changed_entries = ($changed_entries | append {
		pkgname: $pkgname
		hash: $entry_hash
		files: ($pkg_files | each {|f|
			{ name: ($f | path basename), sha256: (open --raw $f | hash sha256) }
		})
	})

	cd $PACKAGES_DIR
}

# Check if packages are in the arch directory
log info "Build results:"
^ls -la $ARCH_DIR

# Record the plan for the deploy job BEFORE any exit — a missing plan.json is
# treated by deploy as "nothing changed on this arch".
let plan = {
	arch: $target_arch
	changed: $changed_entries
	failed: $failed_names
	skipped: $skipped
}
$plan | to json | save -f $"($ARCH_DIR)/plan.json"
log info $"Plan written: changed=($changed_entries | length) failed=($failed_names | length) skipped=($skipped | length)"

# Fix permissions
log info $"Fixing permissions to host user ($host_uid):($host_gid)..."
^chown -R $"($host_uid):($host_gid)" $ARCH_DIR

# Exit with error if any build failed
if $build_failed {
	log error "One or more packages failed to build"
	exit 1
}

log info "Build complete!"
