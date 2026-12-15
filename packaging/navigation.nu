# Package navigation: find/clone packages and inspect their ownership.

use ../completions.nu [pkg-completions]
use ../formatting.nu [with-spinner, fmt-mib]
use cache.nu *
use build.nu [tarme]
use source-packages.nu [is-known-source-package]
use http.nu [static-reports-get]

const TEAM_MAPPING_PATH = "package-team-mapping.json"

# Make a directory and immediately enter it.
def --env mkcd [path: string]: nothing -> nothing {
    mkdir $path
    cd $path
}

# Get or go to a package
# If the package exists locally, cd into it. Otherwise, fetch it with git-ubuntu.
# Use -r to force-remove and refetch the package.
export def --env pkg [
    package: string@pkg-completions # the name of the package to fetch or go to
    --refetch (-r) # Force-remove and refetch the package
]: nothing -> nothing {
    let pkgs_root = ($env.NUBUNTU_PKGS_DIR | path expand)
    let pkg_dir = ($pkgs_root | path join $package $package)
    let pkg_parent_dir = ($pkgs_root | path join $package)

    if ($pkg_parent_dir | path exists) and $refetch {
        gum confirm $"This will delete ($pkg_parent_dir) and discard any local changes. Continue?"
        cd ~
        rm -rf $pkg_parent_dir
    }

    if ($pkg_dir | path exists) {
        cd $pkg_dir
    } else {
        match (with-spinner $"Validating ($package)..." { is-known-source-package $package }) {
            false => { error make { msg: "($package) is not a known source package in any supported Ubuntu release or Debian." } }
            null => { print -e $"(ansi yellow)Could not verify ($package) \(offline?\); proceeding anyway.(ansi reset)" }
            true => {}
        }

        mkcd ($pkgs_root | path join $package)
        gum spin --title $"Cloning ($package)..." -- git ubuntu clone $package
        cd $package
        git ubuntu remote add $env.LAUNCHPAD_NAME
        try { git branch debian/sid pkg/debian/sid }
        tarme
    }
}

# Newest file mtime in a package dir, ignoring .git — syncs rewrite .git
# internals on every fetch, which would keep every synced repo forever
# "active" and defeat the age check. Falls back to the dir's own mtime
# when the tree has no files (e.g. a failed clone left an empty dir).
def pkg-last-activity [dir: string, fallback: datetime]: nothing -> datetime {
    let res = (do { ^find $dir -type f -not -path '*/.git/*' -printf '%T@\n' } | complete)
    let stamps = ($res.stdout | lines)
    if ($stamps | is-empty) { return $fallback }
    # %T@ is epoch seconds; into datetime reads ints as nanoseconds.
    ($stamps | each {|s| $s | into float } | math max | $in * 1_000_000_000 | into int | into datetime)
}

# Total apparent size of a package dir's files, ignoring .git.
def pkg-size [dir: string]: nothing -> int {
    let res = (do { ^find $dir -type f -not -path '*/.git/*' -printf '%s\n' } | complete)
    let sizes = ($res.stdout | lines)
    if ($sizes | is-empty) { return 0 }
    ($sizes | each {|s| $s | into int } | math sum)
}

# Remove downloaded package checkouts that have been idle for a while
export def cleanpkg [
    age: duration # idle threshold, e.g. 90day
]: nothing -> table {
    let root = ($env.NUBUNTU_PKGS_DIR | path expand)
    if not ($root | path exists) {
        print -e $"(ansi yellow)($env.NUBUNTU_PKGS_DIR) does not exist; nothing to clean(ansi reset)"
        return []
    }
    let cutoff = ((date now) - $age)
    let rows = (with-spinner $"Scanning ($env.NUBUNTU_PKGS_DIR) for packages idle over ($age)..." {
        ls $root | where type == dir | par-each --threads 8 {|d|
            { package: ($d.name | path basename), last_activity: (pkg-last-activity $d.name $d.modified) }
        }
    })
    let stale_all = ($rows | where last_activity < $cutoff)
    # Never rm -rf the checkout the caller is sitting in.
    let stale = ($stale_all | where {|p|
        let dir = ($root | path join $p.package)
        not ($env.PWD == $dir or ($env.PWD | str starts-with $"($dir)/"))
    })
    if ($stale_all | length) > ($stale | length) {
        print -e $"(ansi yellow)Skipping the package containing the current directory.(ansi reset)"
    }
    if ($stale | is-empty) {
        print -e $"(ansi green)No packages idle for over ($age) — nothing to clean.(ansi reset)"
        return []
    }
    let sized = ($stale | par-each --threads 8 {|p|
        $p | insert size (fmt-mib ((pkg-size ($root | path join $p.package)) // 1048576))
    })
    print -e ($sized | sort-by last_activity)
    gum confirm $"You are about to clean ($sized | length) packages! Are you sure?"
    with-spinner $"Removing ($sized | length) packages..." {
        $sized | each {|p| rm -rf ($root | path join $p.package) }
    }
    $sized | sort-by last_activity
}

# True when the mapping has the expected shape
def is-team-mapping [data]: nothing -> bool {
    ($data | describe | str starts-with "record")
}

def fetch-team-mapping []: nothing -> any {
    static-reports-get $TEAM_MAPPING_PATH {|d| if (is-team-mapping $d) { $d } else { null } }
}

# Package Ownership Check
# Check who a package belongs to, returning all owners as a list.
# Caches the team mapping JSON for one day to avoid repeated downloads.
export def poc [
  package: string # The package to check
]: nothing -> list<string> {
  let cache_file = (cache-file-flat "package-team-mapping.nuon")
  let cached = (cache-load $cache_file 1day)
  let data = if (is-team-mapping $cached) { $cached } else {
      let json = with-spinner "Fetching package-team mapping..." { fetch-team-mapping }
      if (is-team-mapping $json) { cache-save $cache_file $json }
      $json
  }

  if not (is-team-mapping $data) {
    error make { msg: "No valid package-team mapping available: tried static-reports.ubuntu.com and static-reports.staging.ubuntu.com" }
  }

  $data | columns | where {|k| $package in ($data | get $k) }
}
