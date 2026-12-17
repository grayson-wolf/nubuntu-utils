# Local LXD container/VM build + test commands.
# `buildin` builds the source package inside a clean LXD container
# `testin` runs the package's own autopkgtests (picking a VM when isolation is
# required).

use ../build.nu [cpbd, tarme]
use ../../completions.nu [release-completions, lxd-size-completions, local-test-completions]
use ../../lxd.nu [vm-limit-args]
use ../../ubuntu-versions.nu [DEVEL_RELEASE]
use ../meta.nu [pkg-name, pkg-version]
use ../../formatting.nu [with-spinner]

# Fetch a package's archive debian/tests/control for a series (via
# pull-lp-source) and report whether any test requires isolation-machine.
# Returns false when the control can't be fetched/parsed (fail open to the
# container default; --vm remains the explicit override).
def archive-control-needs-vm [pkg: string, series: string]: nothing -> bool {
    let tmp = (mktemp -d)
    let probe = with-spinner $"Fetching ($pkg) archive test control for ($series)..." {
        # pull-lp-source extracts the tree; we only need the debian tarball's
        # debian/tests/control. Run in $tmp to keep the cwd clean.
        let result = (do { cd $tmp; ^pull-lp-source $pkg $series } | complete)
        if $result.exit_code != 0 { return false }
        let control = (glob $"($tmp)/($pkg)-*/debian/tests/control" | first | default "")
        if ($control | is-empty) { return false }
        (open $control | str contains "isolation-machine")
    }
    rm -rf $tmp
    $probe
}

# Resolve the autopkgtest-build-lxd inputs for a distro: the release name
# used in the published image alias, the source image to build from, and the
# env overrides to build it with.
#
# build-lxd.sh derives both the alias (autopkgtest/<distro>/<release>/<arch>)
# and its old-image cleanup key (the description) from the *container's*
# release, which is identical whether the source image is ubuntu-daily or
# ubuntu-minimal-daily — so a minimal rebuild would repoint the shared alias
# and delete the regular image. Overriding RELEASE gives the minimal image
# its own "<distro>-minimal" alias/description; setup-testbed would then
# rewrite the testbed's apt Suites from that fake release name, so pair the
# override with AUTOPKGTEST_KEEP_APT_SOURCES to keep the image's own sources.
def buildlxd-vars [
    distro: string # e.g. noble, resolute, stonking
    minimal: bool  # build from ubuntu-minimal-daily instead of ubuntu-daily
]: nothing -> record<release: string, source: string, env: list<string>> {
    if $minimal {
        {
            release: $"($distro)-minimal"
            source: $"ubuntu-minimal-daily:($distro)"
            env: [$"RELEASE=($distro)-minimal" "AUTOPKGTEST_KEEP_APT_SOURCES=1"]
        }
    } else {
        { release: $distro, source: $"ubuntu-daily:($distro)", env: [] }
    }
}

# Build a package in a clean LXD container for a given distro.
export def buildin [
    distro: string@release-completions # The distro to build in (e.g., noble, resolute, stonking)
    --binary (-b)                      # Also build binary packages
    --minimal                          # Build the image from ubuntu-minimal-daily instead of ubuntu-daily
    --proposed (-p)                    # Build against the distro's -proposed pocket
]: nothing -> nothing {
    let pkg = (pkg-name)
    let ver = (pkg-version)
    let container = $"($pkg)-buildin-($distro)"
    let parent = (pwd | path dirname)

    # Clean any previous container with the same name
    let existing = (lxc list --format json | from json | where name == $container)
    if ($existing | is-not-empty) {
        print $"Removing stale container ($container)..."
        lxc stop $container --force | ignore
        lxc delete $container | ignore
    }

    # Ensure the LXD image exists
    let img_vars = (buildlxd-vars $distro $minimal)
    let image = $"autopkgtest/ubuntu/($img_vars.release)/amd64"
    let img_exists = (lxc image list --format json | from json | where { $in.aliases | any { $in.name == $image } })
    if ($img_exists | is-empty) {
        sudo -v
        gum spin --show-error --title $"Building LXD image for ($distro)..." -- sudo env ...$img_vars.env autopkgtest-build-lxd $img_vars.source
    }

    # Launch container
    gum spin --show-error --title $"Launching ($container)..." -- lxc launch $image $container

    # Wait for network
    with-spinner "Waiting for container network..." {
        mut ready = false
        while not $ready {
            let result = (^lxc exec $container -- ip -4 addr show scope global | complete)
            $ready = ($result.exit_code == 0) and ($result.stdout | str contains "inet")
            if not $ready { sleep 1sec }
        }
    }

    # Refresh apt lists first — autopkgtest LXD images are baked at a point
    # in time and their package lists go stale (old .debs 404 once superseded
    # in the archive).
    gum spin --show-error --title "Updating apt lists in container..." -- lxc exec $container -- apt-get update -qq

    # Enable -proposed (mirrors autopkgtest --apt-pocket=proposed): derive a
    # <distro>-proposed stanza from the container's own deb822 ubuntu.sources,
    # and pin it to 500 to neutralize NotAutomatic so build-dep resolution
    # pulls from proposed. The pre-image refresh above keeps apt-get update
    # here quick.
    if $proposed {
        with-spinner $"Enabling ($distro)-proposed in container..." {
            let result = (^lxc exec $container -- bash -c $"
                sed -e 's/^Types: .*/Types: deb deb-src/' \\
                    -e 's/^Suites: .*/Suites: ($distro)-proposed/' \\
                    /etc/apt/sources.list.d/ubuntu.sources > /etc/apt/sources.list.d/buildin-proposed.sources
                printf 'Package: *\\nPin: release ($distro)-proposed\\nPin-Priority: 500\\n' > /etc/apt/preferences.d/buildin-proposed.pref
                apt-get update -qq
            " | complete)
            if $result.exit_code != 0 {
                error make { msg: $"Failed to enable ($distro)-proposed: ($result.stderr)" }
            }
        }
    }

    # Install build tooling
    gum spin --show-error --title "Installing build tools in container..." -- lxc exec $container -- env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq build-essential debhelper devscripts equivs

    # Copy source tree into container (tar pipe). Exclude VCS internals and
    # gitignored/untracked artifacts
    with-spinner $"Copying ($pkg) source into container..." {
        let result = (^tar czf - -C $parent --exclude-vcs --exclude-vcs-ignores --exclude='.pc' $pkg | ^lxc exec $container -- tar xzf - -C /root/ | complete)
        if $result.exit_code != 0 {
            error make { msg: $"Failed to copy source into container: ($result.stderr)" }
        }
    }

    # Install build dependencies
    gum spin --show-error --title "Installing build dependencies..." -- lxc exec $container -- bash -c $"cd /root/($pkg) && DEBIAN_FRONTEND=noninteractive apt-get build-dep -y -qq ."

    # Fetch orig tarball
    gum spin --show-error --title "Fetching orig tarball..." -- lxc exec $container -- bash -c $"cd /root/($pkg) && origtargz"

    # Remove any stale build-deps meta-package artifacts that would break dpkg-source
    lxc exec $container -- bash -c $"rm -f /root/($pkg)/($pkg)-build-deps_*" | ignore

    # Build package (unsigned — we sign locally after pulling artifacts).
    let build_cmd = if $binary {
        $"cd /root/($pkg) && debuild -d -us -uc"
    } else {
        $"cd /root/($pkg) && debuild -S -sa -d -us -uc"
    }
    gum spin --show-error --title $"Building ($pkg) for ($distro)..." -- lxc exec $container -- bash -c $build_cmd

    # The .changes/.buildinfo suffix differs by mode: source-only emits
    # <ver>_source.*; a full (binary) build emits <ver>_<arch>.*.
    let changes = if $binary { $"($pkg)_($ver)_amd64.changes" } else { $"($pkg)_($ver)_source.changes" }
    let buildinfo = if $binary { $"($pkg)_($ver)_amd64.buildinfo" } else { $"($pkg)_($ver)_source.buildinfo" }

    # Pull artifacts back (all land in /root/ — the parent of /root/$pkg)
    let upstream_ver = ($ver | str replace -r '^[0-9]+:' '' | str replace -r '-[^-]+$' '')
    let artifacts = [
        $"($pkg)_($ver).dsc"
        $"($pkg)_($ver).debian.tar.xz"
        $buildinfo
        $changes
    ]

    with-spinner "Pulling build artifacts..." {
        for f in $artifacts {
            ^lxc file pull $"($container)/root/($f)" $"($parent)/" | complete | ignore
        }

        # Binary build outputs (--binary): pull every artifact the .changes
        # references
        if $binary {
            let names = (
                open $"($parent)/($changes)"
                | lines
                | skip until { $in =~ '^Checksums-Sha256:' }
                | skip 1
                | take while { $in =~ '^ ' }
                | each { split row --regex '\s+' | last }
            )
            for f in $names {
                let result = (^lxc file pull $"($container)/root/($f)" $"($parent)/" | complete)
                if $result.exit_code != 0 {
                    error make { msg: $"Failed to pull binary artifact ($f): ($result.stderr)" }
                }
            }
        }

        # orig tarball: may be .tar.gz or .tar.xz, placed alongside the .dsc in /root/
        for ext in [gz xz bz2 lzma] {
            let f = $"/root/($pkg)_($upstream_ver).orig.tar.($ext)"
            let exists = (^lxc exec $container -- test -f $f | complete).exit_code == 0
            if $exists {
                ^lxc file pull $"($container)($f)" $"($parent)/" | complete | ignore
            }
        }
    }

    # Sign locally
    let key = ($env.DEBSIGN_KEYID? | default "")
    if ($key | is-empty) {
        print $"(ansi yellow)DEBSIGN_KEYID not set — skipping signing.(ansi reset)"
        print $"Artifacts in ($parent):"
        print $"  ($pkg)_($ver).dsc"
        print $"  ($changes)"
        print $"  ($buildinfo)"
        print $"  ($pkg)_($ver).debian.tar.xz"
    } else {
        # Signing must NOT run inside a spinner: debsign prompts on the real
        # terminal for the GPG pin (a YubiKey tap/PIN here), and a spinner
        # job writing \r frames to /dev/tty corrupts that prompt. (Same class
        # as the sudo and autopkgtest --shell-fail no-spinner exceptions.)
        print $"Signing package with key ($key)..."
        cd $parent
        let dsc_result = (^debsign $"-k($key)" $"($pkg)_($ver).dsc" | complete)
        if $dsc_result.exit_code != 0 {
            error make { msg: $"debsign failed on .dsc: ($dsc_result.stderr)" }
        }
        let changes_result = (^debsign $"-k($key)" $changes | complete)
        if $changes_result.exit_code != 0 {
            error make { msg: $"debsign failed on .changes: ($changes_result.stderr)" }
        }
        print $"Signed artifacts in ($parent):"
        print $"  ($pkg)_($ver).dsc"
        print $"  ($changes)"
        print $"  ($buildinfo)"
        print $"  ($pkg)_($ver).debian.tar.xz"
        if $binary {
            # Same manifest as the pull step: every file the .rchanges lists.
            # A name glob ($pkg)_*.deb misses dbgsym .ddebs and any binary
            # whose name differs from the source package's.
            let names = (
                open $"($parent)/($changes)"
                | lines
                | skip until { $in =~ '^Checksums-Sha256:' }
                | skip 1
                | take while { $in =~ '^ ' }
                | each { split row --regex '\s+' | last }
            )
            for f in $names { print $"  ($f)" }
        }
    }

    # Cleanup container
    with-spinner $"Reaping ($container)..." {
        ^lxc stop $container --force | complete | ignore
        ^lxc delete $container | complete | ignore
    }
}

# Remove leftover testin scratch dirs.
export def testin-reap [
    --package: string                                    # Only remove dirs for this source package
    --distro: string                                     # Only remove dirs for this distro
]: nothing -> nothing {
    let cache = ($env.NUBUNTU_CACHE_DIR? | default $"($env.HOME)/.cache/nubuntu-utils")
    let adt_dir = $"($cache)/autopkgtest"
    if not ($adt_dir | path exists) {
        print $"No scratch dir at ($adt_dir) — nothing to remove."
        return
    }
    let targets = (glob $"($adt_dir)/*"
        | where {|d| ($package | is-empty) or (($d | path basename) | str starts-with $"($package)-") }
        | where {|d| ($distro | is-empty) or (($d | path basename) | str contains $"-($distro)-") })
    if ($targets | is-empty) {
        print "No leftover scratch dirs to remove."
        return
    }
    for d in $targets {
        let size = (^du -sh $d | complete | get stdout | split row "\t" | first | str trim)
        print $"  ($size)\t($d)"
    }
    for d in $targets {
        # dirs kept from failed testin runs contain root-owned files
        # (autopkgtest runs under sudo), so escalate per-dir only if needed
        let removed = (try { rm -rf $d; true } catch { false })
        if not $removed {
            sudo rm -rf $d
        }
    }
    print $"Removed ($targets | length) scratch dir\(s\)."
}

# Run autopkgtests in a specific distro's lxd image.
# Defaults to the current development release.
# Automatically uses a VM if any test requires isolation-machine; --vm forces
# the VM backend even when no test demands it.
# VMs get a fixed resource allocation (unlike containers, which share the
# host), so --memory/--cpus/--disk tune the VM to avoid OOM during the build.
export def testin [
    distro: string@release-completions = $DEVEL_RELEASE # The distro to test in
    --proposed (-p)                                      # Enable the proposed pocket in the testbed (apt-pocket=proposed)
    --minimal                                            # Build the testbed image from ubuntu-minimal-daily instead of ubuntu-daily
    --against: string                                    # Run this package's archive test suite against the local build
    --test: string@local-test-completions                # Run only the named test (autopkgtest --test-name)
    --vm                                                 # Force the VM backend (auto-enabled for isolation-machine tests)
    --memory (-m): string@lxd-size-completions = "8GiB"  # VM memory limit (VM backend only)
    --cpus (-c): int = 4                                 # VM CPU count (VM backend only)
    --disk (-d): string@lxd-size-completions = "40GiB"   # VM root disk size (VM backend only)
]: nothing -> nothing {
    sudo -v

    # --against: the test suite is the *archive* source of another package
    # The binaries under test come from a binary build's .changes in the parent dir;
    # if there isn't one yet, build it now
    let test_args = if ($test | is-not-empty) { [$"--test-name=($test)"] } else { [] }
    let pkg_args = if ($against | is-not-empty) {
        let ver = (pkg-version)
        mut found = (glob $"../*_($ver)_amd64.changes" | first | default "")
        if ($found | is-empty) {
            print $"(ansi yellow)No binary build found for ($ver) — building one with buildin --binary first.(ansi reset)"
            # --proposed is forwarded (it changes build-dep resolution and so
            # the built binaries); --minimal is not — it governs only this
            # command's own testbed image.
            buildin $distro --binary --proposed=$proposed
            $found = (glob $"../*_($ver)_amd64.changes" | first | default "")
            if ($found | is-empty) {
                error make { msg: $"buildin --binary did not produce a ../*_($ver)_amd64.changes" }
            }
        }
        # Pass the built .debs as testbinaries
        let changes = ($found | path expand)
        let debs = (open --raw $changes
            | lines
            | skip until {|l| ($l | str trim | str starts-with "Files:") }
            | skip 1
            | take while {|l| ($l | str starts-with " ") }
            | where {|l| $l | str ends-with ".deb" }
            | each {|l| ($changes | path dirname) | path join ($l | split row -r '\s+' | last) })
        [...$debs $against]
    } else { ["."] }

    # VM detection reads the relevant debian/tests/control: the package's own
    # by default, or the --against package's archive control (fetched via
    # pull-lp-source) when --against is set.
    let local_needs_vm = (
        ("debian/tests/control" | path exists)
        and (open debian/tests/control | str contains "isolation-machine")
    )
    let suite_needs_vm = if ($against | is-not-empty) {
        archive-control-needs-vm $against $distro
    } else { $local_needs_vm }
    let needs_vm = ($vm or $suite_needs_vm)
    let vm_flag = if $needs_vm { ["--vm"] } else { [] }
    let image_suffix = if $needs_vm { "/vm" } else { "" }
    let backend = if $needs_vm { "VM" } else { "container" }
    let launch_args = if $needs_vm { (vm-limit-args $memory $cpus $disk) } else { [] }

    if not $needs_vm {
        let tuned = ($memory != "8GiB") or ($cpus != 4) or ($disk != "40GiB")
        if $tuned {
            print $"(ansi yellow)Warning: using the container backend — --memory/--cpus/--disk are ignored here \(they only apply to --vm\). The testbed's disk is bounded by the LXD storage pool, not by any flag.(ansi reset)"
        }
    }

    # give the test a non-/tmp tmpdir to avoid overflow.
    let pkg = (pkg-name)
    let cache = ($env.NUBUNTU_CACHE_DIR? | default $"($env.HOME)/.cache/nubuntu-utils")
    let adt_dir = $"($cache)/autopkgtest"
    if not ($adt_dir | path exists) { mkdir $adt_dir }
    # supersede leftovers from earlier failed runs of this package+distro
    glob $"($adt_dir)/($pkg)-($distro)-*" | each {|d| sudo rm -rf $d }
    let adt_out = (mktemp -d --tmpdir-path $adt_dir $"($pkg)-($distro)-XXXXXX")
    let proposed_args = if $proposed { ["--apt-pocket=proposed"] } else { [] }
    let refresh_args = ["--setup-commands", "apt-get update"]
    let img_vars = (buildlxd-vars $distro $minimal)
    # Skip the image build when one is already published (lxc image delete forces a refresh).
    let image = $"autopkgtest/ubuntu/($img_vars.release)/amd64($image_suffix)"
    let img_exists = (lxc image list --format json | from json | where { $in.aliases | any { $in.name == $image } })
    if ($img_exists | is-empty) {
        # Re-validate sudo right before the build: a --against binary buildin
        # above can outlive the sudo timestamp, and a password prompt raised
        # under gum spin is invisible and hangs forever.
        sudo -v
        gum spin --show-error --title $"Building LXD ($backend) image for ($distro)..." -- sudo env ...$img_vars.env autopkgtest-build-lxd ...$vm_flag $img_vars.source
    }
    sudo autopkgtest ...$pkg_args --output-dir $adt_out --shell-fail ...$test_args ...$proposed_args ...$refresh_args -- lxd $"autopkgtest/ubuntu/($img_vars.release)/amd64($image_suffix)" ...$launch_args
    if $env.LAST_EXIT_CODE == 0 {
        sudo rm -rf $adt_out
    } else {
        print $"(ansi yellow)autopkgtest exited ($env.LAST_EXIT_CODE) — full log, artifacts and trees kept in: ($adt_out)(ansi reset)"
    }
}
