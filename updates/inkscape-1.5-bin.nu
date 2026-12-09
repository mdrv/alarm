#!/usr/bin/env nu
# Version/source updater for inkscape-1.5-bin (invoked by update.nu inside the
# package directory). Scrapes the Inkscape 1.5 preview platforms page, patches
# the PKGBUILD's per-arch source URL and sha256 (from the upstream-published
# .sha256 sidecar), and prints a dotted-integer version (1.5.YYYYMMDD, taken
# from the snapshot's exe build date) for update.nu to write into pkgver.
#
# stdout must contain ONLY the version string: update.nu uses it verbatim.

const PAGE = "https://inkscape.org/en/release/inkscape-1.5alpha/platforms/"
const ICON_URL = "https://media.inkscape.org/static/images/inkscape-logo.svg"

def main [pkgname: string] {
    let html = (http get $PAGE)
    let html = (if ($html | describe) == "binary" { $html | decode utf-8 } else { $html })
    let text = (if ($html | describe | str starts-with "list") { $html | str join "\n" } else { $html })

    let appimg = (
        $text
        | parse -r '/gallery/item/(?<id>\d+)/(?<file>[A-Za-z0-9._-]+\.AppImage)'
        | where {|r| ($r.file | str lowercase) !~ '(aarch64|arm64|arm)'}
        | first
    )
    let exe = ($text | parse -r '(?<file>[A-Za-z0-9._-]+-x64\.exe)' | first)
    let date = ($exe.file | parse -r '(?<y>\d{4})-(?<m>\d{2})-(?<d>\d{2})' | first)
    let commit = ($appimg.file | parse -r 'Inkscape-(?<c>[0-9a-f]+)\.AppImage' | get 0.c)
    let url = $"https://inkscape.org/gallery/item/($appimg.id)/($appimg.file)"
    let sha_raw = (http get $"https://media.inkscape.org/media/resources/sigs/($appimg.file).sha256")
    let sha_text = (if ($sha_raw | describe) == "binary" { $sha_raw | decode utf-8 } else { $sha_raw })
    let sha = (
        $sha_text
        | str trim
        | split row ' '
        | first
    )

    let content = (
        open --raw PKGBUILD
        | lines
        | each {|line|
            let new = (
                if ($line | str starts-with "source_x86_64=(") {
                    $"source_x86_64=\('inkscape-1.5.AppImage::($url)'\)"
                } else if ($line | str starts-with "source_aarch64=(") {
                    $"source_aarch64=\('inkscape-logo.svg::($ICON_URL)'\)"
                } else if ($line | str starts-with "sha256sums_x86_64=(") {
                    $"sha256sums_x86_64=\('($sha)'\)"
                } else {
                    $line
                }
            )
            # No-op guard: update.nu skips updpkgsums/.SRCINFO on the
            # "already up to date" path, so never touch unchanged lines.
            if $new == $line { $line } else { $new }
        }
        | str join "\n"
    )
    $"($content)\n" | save -f PKGBUILD

    print -e $"($pkgname): Inkscape snapshot ($commit) — ($appimg.file), sha256 ($sha)"
    print $"1.5.($date.y)($date.m)($date.d)"
}
