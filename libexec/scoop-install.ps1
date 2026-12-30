# Usage: scoop install <app> [options]
# Summary: Install apps
# Help: e.g. The usual way to install an app (uses your local 'buckets'):
#      scoop install git
#
# To install a different version of the app
# (will search sqlite cache if enabled, then git history (if use_git_history is $true), then auto-generate manifest as fallback):
#      scoop install gh@2.7.0
#
# To install an app from a manifest at a URL:
#      scoop install https://raw.githubusercontent.com/ScoopInstaller/Main/master/bucket/runat.json
#
# To install a different version of the app from a URL:
#       scoop install https://raw.githubusercontent.com/ScoopInstaller/Main/master/bucket/neovim.json@0.9.0
#
# To install an app from a manifest on your computer
#      scoop install \path\to\app.json
#
# To install an app from a manifest on your computer
#      scoop install \path\to\app.json@version
#
# Options:
#   -g, --global                    Install the app globally
#   -i, --independent               Don't install dependencies automatically
#   -k, --no-cache                  Don't use the download cache
#   -s, --skip-hash-check           Skip hash validation (use with caution!)
#   -u, --no-update-scoop           Don't update Scoop before installing if it's outdated
#   -a, --arch <32bit|64bit|arm64>  Use the specified architecture, if the app supports it

. "$PSScriptRoot\..\lib\getopt.ps1"
. "$PSScriptRoot\..\lib\json.ps1" # 'autoupdate.ps1' 'manifest.ps1' (indirectly)
. "$PSScriptRoot\..\lib\autoupdate.ps1" # 'Resolve-VersionedManifest' (indirectly)
. "$PSScriptRoot\..\lib\manifest.ps1" # 'Resolve-VersionedManifest' 'Get-Manifest' 'Select-CurrentVersion' (indirectly)
. "$PSScriptRoot\..\lib\system.ps1"
. "$PSScriptRoot\..\lib\shim.ps1"
. "$PSScriptRoot\..\lib\install.ps1"
. "$PSScriptRoot\..\lib\download.ps1"
. "$PSScriptRoot\..\lib\decompress.ps1"
. "$PSScriptRoot\..\lib\shortcuts.ps1"
. "$PSScriptRoot\..\lib\psmodules.ps1"
. "$PSScriptRoot\..\lib\versions.ps1"
. "$PSScriptRoot\..\lib\depends.ps1"
. "$PSScriptRoot\..\lib\update.ps1"
if (get_config USE_SQLITE_CACHE) {
    . "$PSScriptRoot\..\lib\database.ps1"
}

$opt, $apps, $err = getopt $args 'giksua:' 'global', 'independent', 'no-cache', 'skip-hash-check', 'no-update-scoop', 'arch='
if ($err) { error "scoop install: $err"; exit 1 }

$global = $opt.g -or $opt.global
$check_hash = !($opt.s -or $opt.'skip-hash-check')
$independent = $opt.i -or $opt.independent
$use_cache = !($opt.k -or $opt.'no-cache')
$architecture = Get-DefaultArchitecture
try {
    $architecture = Format-ArchitectureString ($opt.a + $opt.arch)
} catch {
    abort "ERROR: $_"
}

if (!$apps) { error '<app> missing'; my_usage; exit 1 }

if ($global -and !(is_admin)) {
    abort 'ERROR: you need admin rights to install global apps'
}

if (is_scoop_outdated) {
    if ($opt.u -or $opt.'no-update-scoop') {
        warn "Scoop is out of date."
    } else {
        & "$PSScriptRoot\scoop-update.ps1"
    }
}

ensure_none_failed $apps

if ($apps.length -eq 1) {
    $app, $null, $version = parse_app $apps
    if ($app.EndsWith('.json')) {
        $app = [System.IO.Path]::GetFileNameWithoutExtension($app)
    }
    $curVersion = Select-CurrentVersion -AppName $app -Global:$global
    if ($null -eq $version -and $curVersion) {
        warn "'$app' ($curVersion) is already installed.`nUse 'scoop update $app$(if ($global) { ' --global' })' to install a new version."
        exit 0
    }
}

# get any specific versions that we need to handle first
$specific_versions = $apps | Where-Object {
    $null, $null, $version = parse_app $_
    return $null -ne $version
}

# compare object does not like nulls
if ($specific_versions.Count -gt 0) {
    $difference = Compare-Object -ReferenceObject $apps -DifferenceObject $specific_versions -PassThru
} else {
    $difference = $apps
}

# Each generated bucket manifest belongs to this invocation and a single request.
$versioned_workspace = Join-Path (usermanifestsdir) ([guid]::NewGuid().ToString('N'))
try {
    $resolved = @()
    $specific_manifest_sources = @{}
    $versioned_targets = @{}
    $specific_versions_paths = $specific_versions | ForEach-Object {
        $spec = $_
        $app, $bucket, $version = parse_app $spec
        if (installed_manifest $app $version $global) {
            warn "'$app' ($version) is already installed.`nUse 'scoop update $app$(if ($global) { ' --global' })' to install a new version."
            $resolved += $spec
            return
        }

        # Keep the manifest filename so dependency resolution can still recover the app name.
        $manifest_workspace = Join-Path $versioned_workspace ([IO.Path]::GetRandomFileName())
        $resolved_manifest = Resolve-VersionedManifest $app $bucket $version $manifest_workspace
        $path = if ($resolved_manifest) { $resolved_manifest.Path } else { $null }
        if (!$path) {
            warn "Could not find manifest for '$spec'"
            return
        }
        # a migration may have answered with another app's manifest
        $target_app = [System.IO.Path]::GetFileNameWithoutExtension($path)
        if ($target_app -ne $app -and (installed_manifest $target_app $version $global)) {
            warn "'$target_app' ($version) is already installed.`nUse 'scoop update $target_app$(if ($global) { ' --global' })' to install a new version."
            $resolved += $spec
            return
        }
        $resolved += $spec
        if ($resolved_manifest.Bucket) {
            $target = "$target_app@$version"
            if ($versioned_targets.ContainsKey($target)) {
                $previous_bucket = $versioned_targets[$target]
                if ($previous_bucket -ne $resolved_manifest.Bucket) {
                    abort "Cannot install '$target' from both '$previous_bucket' and '$($resolved_manifest.Bucket)' in the same command."
                }
                return
            }
            $versioned_targets[$target] = $resolved_manifest.Bucket
            $path = Get-AbsolutePath $path
            $specific_manifest_sources[$path] = [pscustomobject]@{
                Bucket       = $resolved_manifest.Bucket
                ManifestPath = $path
                Pinned       = $resolved_manifest.Pinned
            }
        }
        $path
    }
    if ($resolved.Count -lt $specific_versions.Count) {
        $missing = $specific_versions | Where-Object { $_ -notin $resolved }
        abort "Could not install: $($missing -join ', ')"
    }
    $apps = @((@($specific_versions_paths) + $difference) | Where-Object { $_ } | Select-Object -Unique)

    # remember which were explicitly requested so that we can
    # differentiate after dependencies are added
    $explicit_apps = $apps

    if (!$independent) {
        $apps = $apps | Get-Dependency -Architecture $architecture | Select-Object -Unique # adds dependencies
    }
    ensure_none_failed $apps

    # a request may already be here under the name its bucket migrated it to
    $names = @{}
    $apps | Where-Object { $_ -notin $specific_versions_paths -and $_ -notmatch '^(ht|f)tps?://|\\\\|^[a-zA-Z]:[\\/]|\.json$' } | ForEach-Object {
        $names[$_] = (Get-Manifest $_)[0]
    }
    $suggested = @{ }
    $failed = @{}
    $apps = @(move_installed_apps $apps $global $independent $suggested $failed $use_cache $check_hash)
    # a URL never shows up in $names, so a move may have installed it already
    $apps = @($apps | Where-Object {
            $_ -in $explicit_apps -or !($_ -match '^(ht|f)tps?://|\\\\|^[a-zA-Z]:[\\/]|\.json$') -or
            !(installed ((Get-Manifest $_)[0]) $global)
        })
    # a dependency follows the name its manifest has now; only a request keeps the name it was made with
    $skip = @($apps | Where-Object {
            $names[$_] -and ((installed $names[$_] $global) -or
                ($_ -in $explicit_apps -and (installed (parse_app $_)[0] $global)))
        })
    # a Group-Object would sort the names; the order decides which helper installs first
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $apps = @($apps | Where-Object { $_ -notin $skip } | Where-Object {
            $seen.Add($(if ($names[$_]) { $names[$_] } else { $_ })) })

    $skip | Where-Object { $_ -in $explicit_apps } | ForEach-Object {
        $name = (parse_app $_)[0]
        if (!(installed $name $global)) { $name = $names[$_] }
        $version = Select-CurrentVersion -AppName $name -Global:$global
        warn "'$name' ($version) is already installed. Skipping."
    }

    if ((Test-Aria2Enabled) -and (get_config 'aria2-warning-enabled' $true)) {
        warn "Scoop uses 'aria2c' for multi-connection downloads."
        warn "Should it cause issues, run 'scoop config aria2-enabled false' to disable it."
        warn "To disable this warning, run 'scoop config aria2-warning-enabled false'."
    }
    $apps | ForEach-Object {
        $current = $_
        try {
            install_app $current $architecture $global $suggested $failed $use_cache $check_hash $specific_manifest_sources[$current]
        } catch {
            $key = if ($global) { "$current (global)" } else { $current }
            $failed[$key] = $_.Exception.Message
            error $_.Exception.Message
        }
    }

    show_suggestions $suggested
    $failed_count = show_failed_apps $failed
} finally {
    if (Test-Path -LiteralPath $versioned_workspace) {
        Remove-Item -LiteralPath $versioned_workspace -Recurse -Force -ErrorAction SilentlyContinue
    }
}

exit [int]($failed_count -gt 0)
