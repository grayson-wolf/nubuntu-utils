# source-packages — validation covers packages dropped from devel.
source-env ../../../env.nu
use ../../../packaging/source-packages.nu [is-known-source-package, source-package-names]
use ../../../ubuntu-versions.nu [DEVEL_RELEASE, SUPPORTED_RELEASES]
use lib.nu *

let devel_names = (fetch-or-skip source-packages-devel { source-package-names --distro ubuntu $DEVEL_RELEASE })
if ($devel_names | is-empty) {
    print "source-packages SKIP: devel index unavailable — environmental, not a regression"
    exit 0
}

# A devel package must validate.
let devel_probe = ($devel_names | first)
let devel_verdict = (is-known-source-package $devel_probe)
if $devel_verdict != true {
    fail $"source-packages: devel package ($devel_probe) returned ($devel_verdict), expected true"
}

# Derive a dropped-from-devel candidate from the live indices: present in
# an older supported series, absent from devel. Hardcoding one (e.g.
# mysql-8.0) rots when the archive moves on.
let older_series = ($SUPPORTED_RELEASES | where {|s| $s != $DEVEL_RELEASE })
let older_names = (fetch-or-skip source-packages-older {
    $older_series | each {|s| source-package-names --distro ubuntu $s } | flatten | uniq
})
if ($older_names | is-empty) {
    print "source-packages SKIP: no older-series index available — environmental, not a regression"
    exit 0
}

let dropped = ($older_names | where {|n| $n not-in $devel_names })
if ($dropped | is-empty) {
    print "source-packages SKIP: no packages dropped from devel right now"
    exit 0
}
let dropped_probe = ($dropped | first)

# Null means no index would load (offline) — environmental, not a failure.
let dropped_verdict = (is-known-source-package $dropped_probe)
if $dropped_verdict == null {
    print "source-packages SKIP: could not load indices for ($dropped_probe) — environmental"
    exit 0
}
if $dropped_verdict != true {
    fail $"source-packages: dropped-from-devel package ($dropped_probe) returned ($dropped_verdict), expected true"
}

# Unknown names must be rejected, not pass through.
let bogus_verdict = (is-known-source-package "nubuntu-utils-nonexistent-source-package")
if $bogus_verdict != false {
    fail $"source-packages: bogus name returned ($bogus_verdict), expected false"
}

print $"source-packages OK: devel=($devel_probe), dropped=($dropped_probe)"
