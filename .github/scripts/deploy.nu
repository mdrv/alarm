#!/usr/bin/env nu

use std/log

# Deploy-side merge for the incremental package repo.
# Runs inside an archlinux:base-devel container with the repository checkout
# mounted at /work (see the deploy job in .github/workflows/build.yml).
#
# 1. Fetch the published baseline (per-arch repo db) from Pages.
# 2. Overlay freshly built artifacts and committed prebuilt/ files.
# 3. Garbage-collect removed packages and superseded versions by
#    construction: only baseline entries that survive the keep-set and are
#    not shadowed by a fresh copy are re-published.
# 4. Regenerate each arch database from scratch with repo-add (this also
#    drops stale entries such as orphaned -debug splits).
# 5. Merge the incremental manifest: a package's hash advances only when it
#    built successfully on every arch that publishes it, so a failed arch
#    causes an automatic rebuild-and-retry on the next run.

const DEFAULT_SITE = "https://mdrv.github.io/alarm"

let site_base = ($env.SITE_BASE? | default $DEFAULT_SITE)
let cache_bust = $"($env.GITHUB_RUN_ID? | default 'local')-($env.GITHUB_RUN_ATTEMPT? | default '1')"
let host_uid = ($env.HOST_UID? | default "1001")
let host_gid = ($env.HOST_GID? | default "1001")
let work = "/work"

log info $"Merging repository at ($work) — baseline ($site_base)"

# --- helpers -------------------------------------------------------------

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

# pkgbase name from a package filename (pkgname-ver-rel-arch.pkg.tar.*).
def pkgbase_of [fname: string] {
	let base = ($fname | str replace -r '\.pkg\.tar\.(zst|xz)$' '')
	let parts = ($base | split row '-')
	let n = ($parts | length)
	if $n < 4 {
		return $base
	}
	$parts | slice 0..($n - 4) | str join '-'
}

# version-release part of a package filename, suitable for vercmp.
# pkgname-ver-rel-arch.pkg.tar.* -> ver-rel (arch excluded, else vercmp would
# compare the arch segment when versions tie).
def vr_of [fname: string] {
	let base = ($fname | str replace -r '\.pkg\.tar\.(zst|xz)$' '')
	let parts = ($base | split row '-')
	let n = ($parts | length)
	if $n < 4 {
		return ""
	}
	$parts | slice ($n - 3)..($n - 2) | str join '-'
}

# --- config + plans ------------------------------------------------------

let cfg = (open --raw $"($work)/update.jsonc" | from json)

log info "Fetching published manifest..."
let fetched_manifest = (try { http get $"($site_base)/manifest.json?v=($cache_bust)" } catch { {} })
let old_manifest = (if (($fetched_manifest | describe) | str starts-with "record") { $fetched_manifest } else { {} })

mut plans = {}
for arch in ["aarch64" "x86_64"] {
	let plan_path = $"($work)/artifacts/($arch)-packages/plan.json"
	let plan = (try { open $plan_path } catch { null })
	if ($plan != null) and ((($plan | describe) | str starts-with "record")) {
		$plans = ($plans | insert $arch $plan)
	} else {
		log warning $"No usable plan.json for ($arch) — treating all its packages as not-changed"
	}
}

# --- per-arch merge ------------------------------------------------------

let pkg_re = '\.pkg\.tar\.(zst|xz)$'

for arch in ["aarch64" "x86_64"] {
	log info $"Merging ($arch)..."
	let public_dir = $"($work)/public/($arch)"
	mkdir $public_dir
	let artifact_dir = $"($work)/artifacts/($arch)-packages"

	# Baseline database from Pages (404 = fresh site, empty baseline).
	mut baseline = []
	try {
		let tmpdb = (mktemp)
		http get $"($site_base)/($arch)/mdrv.db.tar.gz?v=($cache_bust)" | save -f $tmpdb
		$baseline = (db_entries $tmpdb)
		rm -f $tmpdb
	} catch {|err|
		if ($err.msg | str contains "404") {
			log warning $"No published database for ($arch) yet — starting fresh"
		} else {
			log error $"Cannot fetch baseline database for ($arch): ($err.msg) — aborting deploy"
			exit 1
		}
	}

	# Fresh copies from build artifacts and prebuilt/
	let new_files = (
		if ($artifact_dir | path exists) {
			try { ls $"($artifact_dir)/*" | where {|f| ($f.name | str lowercase) =~ $pkg_re} } catch { [] }
		} else {
			[]
		}
	)
	let arch_re = (['(' $arch '|any)\.pkg\.tar\.(zst|xz)$'] | str join)
	let prebuilt_dir = $"($work)/prebuilt"
	let prebuilt_files = (
		if ($prebuilt_dir | path exists) {
			try { ls $prebuilt_dir | where {|f| ($f.name | str lowercase) =~ $arch_re} } catch { [] }
		} else {
			[]
		}
	)
	let new_bases = ($new_files | each {|f| pkgbase_of ($f.name | path basename)})
	let prebuilt_bases = ($prebuilt_files | each {|f| pkgbase_of ($f.name | path basename)})

	# Candidate set per pkgbase: baseline entries (rank 0) that survive the
	# keep-set and are not shadowed by a fresh copy, plus prebuilt (rank 1)
	# and artifact (rank 2) files. Everything not kept here is garbage-
	# collected by never being copied.
	let keep_names = (
		$cfg
		| where {|e| $arch in ($e.arch? | default ["aarch64", "x86_64"])}
		| get pkgname
	)
	mut candidates = []
	for b in $baseline {
		# Keep-set: update.jsonc entries for this arch, plus prebuilt-only
		# packages (f3d-git, pinta, ... ship files in prebuilt/ but have no
		# update.jsonc entry) — they survive via their fresh copies below.
		if not ($b.name in $keep_names) and not ($b.name in $prebuilt_bases) {
			log info $"GC ($arch): dropping ($b.name) — not in update.jsonc and no prebuilt copy"
			continue
		}
		# Always keep the baseline as a candidate (if it survives the
		# keep-set): vercmp below must see it, or it could not protect
		# against accidentally publishing an older artifact (downgrade).
		$candidates = ($candidates | append {
			pkgbase: $b.name
			vr: $b.version
			rank: 0
			path: null
			filename: $b.filename
			sha256: ($b.sha256 | default "")
		})
	}
	for f in $prebuilt_files {
		$candidates = ($candidates | append {
			pkgbase: (pkgbase_of ($f.name | path basename))
			vr: (vr_of ($f.name | path basename))
			rank: 1
			path: $f.name
			filename: null
			sha256: ""
		})
	}
	for f in $new_files {
		$candidates = ($candidates | append {
			pkgbase: (pkgbase_of ($f.name | path basename))
			vr: (vr_of ($f.name | path basename))
			rank: 2
			path: $f.name
			filename: null
			sha256: ""
		})
	}

	# Pick the newest candidate per pkgbase: vercmp decides, a fresher
	# source (artifact > prebuilt > baseline) breaks exact ties. This also
	# handles the repo-add hazard where two versions of one pkgname would
	# let the database keep the older entry while deleting the newer file.
	mut winners = {}
	for c in $candidates {
		let cur = ($winners | get -o $c.pkgbase)
		if ($cur == null) {
			$winners = ($winners | insert $c.pkgbase $c)
		} else {
			let cmp = (^vercmp $c.vr $cur.vr | complete)
			let cmpv = (if ($cmp.exit_code == 0) { $cmp.stdout | str trim | into int } else { 0 })
			if ($cmpv > 0) or ($cmpv == 0 and ($c.rank > $cur.rank)) {
				$winners = ($winners | upsert $c.pkgbase $c)
			}
		}
	}

	# Materialize winners. Baseline entries are re-fetched from Pages and
	# sha-verified against the published db — a mismatch means the CDN
	# served a corrupt or regressed database, and we abort before touching
	# the live site.
	for w in ($winners | items {|k, v| $v}) {
		if ($w.rank == 0) {
			let fname = ($w.filename | path basename)
			if ($w.filename | str contains "/") or ($fname | str contains "..") {
				log error $"Suspicious filename in published db for ($w.pkgbase): ($w.filename)"
				exit 1
			}
			let dest = $"($public_dir)/($fname)"
			let fetched = (try {
				http get $"($site_base)/($arch)/($w.filename)?v=($cache_bust)" | save -f $dest
				true
			} catch {|err|
				log warning $"Baseline file for ($w.pkgbase) not fetchable ($err.msg) — dropping it from the site"
				false
			})
			if not $fetched {
				rm -f $dest
				continue
			}
			let got = (open --raw $dest | hash sha256)
			if ($w.sha256 != "") and ($got != $w.sha256) {
				log error $"sha256 mismatch for ($fname): expected ($w.sha256), got ($got) — aborting deploy"
				exit 1
			}
			log info $"Baseline kept: ($fname)"
		} else {
			let src_name = ($w.path | path basename)
			cp $w.path $"($public_dir)/($src_name)"
			log info $"Publishing fresh copy: ($src_name)"
		}
	}

	# Regenerate the repository database from scratch.
	let pkg_files = (
		try { ls $"($public_dir)/*" | where {|f| ($f.name | str lowercase) =~ $pkg_re} | get name } catch { [] }
	)
	if ($pkg_files | is-not-empty) {
		log info $"Regenerating ($arch) database with ($pkg_files | length) packages"
		let r = (^repo-add $"($public_dir)/mdrv.db.tar.gz" ...$pkg_files | complete)
		if $r.exit_code != 0 {
			log error $"repo-add failed for ($arch): ($r.stderr)"
			exit 1
		}
		# repo-add leaves symlinks behind (mdrv.db -> mdrv.db.tar.gz and the
		# .files twins). The Pages artifact rejects symlinks, so materialize
		# them as real copies (matching what upload-artifact used to do).
		for l in (ls $public_dir | where type == symlink) {
			let target = (^readlink $l.name | complete | get stdout | str trim)
			if ($target == "") or ($target | str contains "/") or ($target | str contains "..") {
				log error $"Unexpected symlink in ($public_dir): ($l.name) -> ($target)"
				exit 1
			}
			let real = $"($public_dir)/($target)"
			if not ($real | path exists) {
				log error $"Symlink target missing: ($l.name) -> ($target)"
				exit 1
			}
			rm $l.name
			open --raw $real | save -f $l.name
			log info $"Dereferenced ($l.name | path basename) -> ($target)"
		}
	} else {
		log warning $"No packages to publish for ($arch) — no database written"
	}
}

# --- manifest merge ------------------------------------------------------

mut new_manifest = {}
for e in $cfg {
	if not ($e.build? | default true) {
		continue
	}
	let name = $e.pkgname
	let arches = ($e.arch? | default ["aarch64", "x86_64"])
	mut all_changed = true
	for arch in $arches {
		let plan = ($plans | get -o $arch)
		if ($plan == null) {
			$all_changed = false
		} else {
			let hits = ($plan | get -o "changed" | default [] | where {|c| $c.pkgname == $name})
			if ($hits | is-empty) {
				$all_changed = false
			}
		}
	}
	if $all_changed {
		# Both arches built from the same checkout — any recorded hash works.
		let first_arch = ($arches | first)
		let hash = (
			$plans | get $first_arch | get -o "changed" | default []
			| where {|c| $c.pkgname == $name} | first | get hash
		)
		$new_manifest = ($new_manifest | insert $name $hash)
		log info $"Manifest advance: ($name)"
	} else if (($old_manifest | get -o $name) != null) {
		$new_manifest = ($new_manifest | insert $name ($old_manifest | get $name))
	}
}

mkdir $"($work)/public"
$new_manifest | to json | save -f $"($work)/public/manifest.json"
log info $"Manifest written with ($new_manifest | columns | length) entries"

^chown -R $"($host_uid):($host_gid)" $"($work)/public"

log info "Merge complete"
