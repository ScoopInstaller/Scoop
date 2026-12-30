function manifest_path($app, $bucket) {
    (Get-BucketManifestFiles $bucket "$(sanitary_path $app).json").FullName
}

function parse_json($path) {
    if ($null -eq $path -or !(Test-Path $path)) { return $null }
    try {
        Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    } catch {
        warn "Error parsing JSON at '$path'."
    }
}

function url_manifest($url) {
    $str = $null
    try {
        $wc = New-Object Net.Webclient
        $wc.Headers.Add('User-Agent', (Get-UserAgent))
        $data = $wc.DownloadData($url)
        $str = (Get-Encoding($wc)).GetString($data)
    } catch [System.Management.Automation.MethodInvocationException] {
        error $_.Exception.InnerException.Message
    } catch {
        throw
    }
    if (!$str) { return $null }
    try {
        $str | ConvertFrom-Json -ErrorAction Stop
    } catch {
        warn "Error parsing JSON at '$url'."
    }
}

function Get-Manifest($app, $route = @(), [switch]$IgnoreInstalled) {
    $app = $app.TrimStart('/')
    $bucket, $manifest, $url, $deprecated_dir = $null
    $allow_migration = $true

    if ($app -match '^(ht|f)tps?://|\\\\') {
        $url = $app
        $app = appname_from_url $url
        $manifest = url_manifest $url
    } else {
        # 'bucket/app' form is an explicit bucket request; honor it instead of
        # reading install.json (which may carry a stale pin from a prior install)
        if (!$IgnoreInstalled -and $app -notmatch '^[^/]+/' -and (installed $app)) {
            $global = installed $app $true
            $ver = Select-CurrentVersion -AppName $app -Global:$global
            if (!$ver) {
                $app, $bucket, $ver = parse_app $app
                $ver = Select-CurrentVersion -AppName $app -Global:$global
            }
            $install_info = install_info $app $ver $global
            if ($install_info) {
                $bucket = $install_info.bucket
                if (!$bucket) {
                    $url = $install_info.url
                    if ($url -match '^(ht|f)tps?://|\\\\') {
                        $manifest = url_manifest $url
                    }
                    if (!$manifest) {
                        if (Test-Path $url) {
                            $manifest = parse_json $url
                        } else {
                            # Fallback to installed manifest
                            $manifest = installed_manifest $app $ver $global
                        }
                    }
                } else {
                    $manifest = manifest $app $bucket
                    if (!$manifest) {
                        $deprecated_dir = (Find-BucketDirectory -Name $bucket -Root) + '\deprecated'
                    }
                }
            }
            # Without a recorded bucket the app must not be redirected at all.
            $allow_migration = [bool]$bucket
        } else {
            $app, $bucket, $version = parse_app $app
            if ($bucket) {
                $manifest = manifest $app $bucket
            } else {
                $manifest, $bucket = Find-AppBucket $app
            }

            if (!$manifest -and !$bucket) {
                if (Test-Path $app) {
                    $url = Convert-Path $app
                    $app = appname_from_url $url
                    $manifest = parse_json $url
                } else {
                    if (($app -match '\\/') -or $app.EndsWith('.json')) { $url = $app }
                    $app = appname_from_url $app
                }
            }
        }

        if ($allow_migration -and !$manifest -and !$url) {
            $migration = Find-AppMigration $app $bucket
            if ($migration) {
                $from = "$bucket/$app"
                if ($from -in $route) {
                    error "App '$app' is migrated in a circle."
                    return $app, $null, $null, $null
                }
                $target = "$($migration.Bucket)/$($migration.App)"
                $resolved = @(Get-Manifest $target (@($route) + $from) -IgnoreInstalled:$IgnoreInstalled)
                if (!$resolved[1] -and $resolved[2] -and $resolved[2] -notin @(Get-LocalBucket)) {
                    error "App '$app' was moved to '$target'. $(Get-BucketAddHint $resolved[2])"
                }
                return $resolved
            }
        }

        if (!$manifest -and $deprecated_dir) {
            $manifest = parse_json (Get-ChildItem $deprecated_dir -Filter "$(sanitary_path $app).json" -Recurse -ErrorAction Ignore).FullName
        }
    }

    return $app, $manifest, $bucket, $url
}

function Get-BucketAddHint($bucket) {
    $repo = known_bucket_repo $bucket
    "Add the bucket with 'scoop bucket add $bucket $(if ($repo) { $repo } else { '<repo>' })', then retry."
}

function Get-ManifestFiles($dir, $filter = '*.json') {
    if (!(Test-Path -LiteralPath $dir)) { return @() }
    Get-ChildItem -LiteralPath $dir -Filter $filter -Recurse |
        Where-Object { $_.Name -ne '.scoop-migrations.json' }
}

function Get-BucketManifestFiles($bucket, $filter = '*.json') {
    Get-ManifestFiles (Find-BucketDirectory $bucket) $filter
}

function Get-BucketMigrations($bucket) {
    $path = Join-Path (Find-BucketDirectory -Name $bucket -Root) '.scoop-migrations.json'
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $migrations = parse_json $path
    if ($migrations -isnot [System.Management.Automation.PSCustomObject]) {
        if ($null -ne $migrations) { warn "The migration map at '$path' must be a JSON object." }
        return $null
    }
    return $migrations
}

function Get-MigrationTarget($app, $target, $bucket) {
    if ($target -isnot [string]) {
        warn "The migration of '$app' in bucket '$bucket' must point to a 'bucket/app' or 'app' string."
        return $null
    }
    $target_app, $target_bucket, $target_version = parse_app $target
    if (!$target_bucket) { $target_bucket = $bucket }
    if ($target_version -or
        $target_app -notmatch '^[a-zA-Z0-9-_.]+$' -or $target_app -in '.', '..' -or $target_app -match '\.json$' -or
        $target_bucket -in '.', '..') {
        warn "The migration of '$app' in bucket '$bucket' has an invalid target '$target'; expected 'bucket/app' or 'app'."
        return $null
    }
    # The record names the bucket: a bucket that only has the same app name is not the same repository.
    return [pscustomobject]@{ App = $target_app; Bucket = $target_bucket }
}

function Find-AppBucket($app) {
    $matched_buckets = @()
    $manifest = $null
    foreach ($tekcub in Get-LocalBucket) {
        $current_manifest = parse_json (manifest_path $app $tekcub)
        if (!$current_manifest) { continue }
        $matched_buckets += $tekcub
        if (!$manifest) { $manifest = $current_manifest }
    }
    if ($matched_buckets.Length -gt 1) {
        warn "Multiple buckets contain manifest '$app', the current selection is '$($matched_buckets[0])/$app'."
    }
    return $manifest, $matched_buckets[0]
}

function Find-AppMigration($app, $source) {
    # Only the install source bucket may redirect; a fresh install may be claimed by any.
    $buckets = if ($source) { @($source) } else { @(Get-LocalBucket) }
    $found = @()
    foreach ($bucket in $buckets) {
        $map = Get-BucketMigrations $bucket
        if (!$map) { continue }
        $entry = @($map.PSObject.Properties | Where-Object { $_.Name -ieq $app })
        if ($entry.Count -eq 0) { continue }
        $target = Get-MigrationTarget $app $entry[0].Value $bucket
        if ($target) { $found += $target }
    }
    if (@($found | Group-Object { "$($_.Bucket)/$($_.App)" }).Count -gt 1) {
        $sources = if ($source) { $source } else { (Get-LocalBucket) -join ', ' }
        error "App '$app' is migrated differently in buckets ($sources). Specify a bucket."
        return $null
    }
    return $found[0]
}
function manifest($app, $bucket, $url) {
    # bucket HEAD wins; url is only the source for URL/pinned installs
    if ($bucket) { return parse_json (manifest_path $app $bucket) }
    $manifest = if ($url -match '^(ht|f)tps?://|\\\\') { url_manifest $url }
    if (!$manifest -and $url) { $manifest = parse_json $url } # local path or failed remote
    $manifest
}

function save_installed_manifest($app, $bucket, $dir, $url, $manifest_path = $null) {
    if ($url) {
        $wc = New-Object Net.Webclient
        $wc.Headers.Add('User-Agent', (Get-UserAgent))
        $data = $wc.DownloadData($url)
        (Get-Encoding($wc)).GetString($data) | Out-UTF8File "$dir\scoop-manifest.json"
    } elseif ($manifest_path) {
        Copy-Item -LiteralPath $manifest_path -Destination "$dir\scoop-manifest.json" -Force -ErrorAction Stop
    } else {
        Copy-Item (manifest_path $app $bucket) "$dir\scoop-manifest.json"
    }
}

function installed_manifest($app, $version, $global) {
    $dir = versiondir $app $version $global
    $json = "$dir\scoop-manifest.json"
    if (Test-Path $json) { return parse_json $json }
    parse_json "$dir\manifest.json"
}

function save_install_info($info, $dir) {
    # version order is the record's write time, so a rewrite has to keep it
    $record = "$dir\scoop-install.json"
    $stamp = if (Test-Path -LiteralPath $record) { (Get-Item -LiteralPath $record).LastWriteTimeUtc }
    elseif (Test-Path -LiteralPath "$dir\install.json") { (Get-Item -LiteralPath "$dir\install.json").LastWriteTimeUtc }
    else { (Get-Item -LiteralPath $dir).LastWriteTimeUtc }

    $nulls = $info.keys | Where-Object { $null -eq $info[$_] }
    $nulls | ForEach-Object { $info.remove($_) } # strip null-valued

    $file_content = $info | ConvertToPrettyJson # in 'json.ps1'
    [System.IO.File]::WriteAllLines($record, $file_content)
    (Get-Item -LiteralPath $record).LastWriteTimeUtc = $stamp
}

function install_info($app, $version, $global) {
    $dir = versiondir $app $version $global
    $json = "$dir\scoop-install.json"
    if (Test-Path $json) { return parse_json $json }
    parse_json "$dir\install.json"
}

function arch_specific($prop, $manifest, $architecture) {
    if ($manifest.architecture) {
        $val = $manifest.architecture.$architecture.$prop
        if ($val) { return $val } # else fallback to generic prop
    }

    if ($manifest.$prop) { return $manifest.$prop }
}

function Get-SupportedArchitecture($manifest, $architecture) {
    if ($architecture -eq 'arm64' -and ($manifest | ConvertToPrettyJson) -notmatch '[''"]arm64["'']') {
        # Windows 10 enables existing unmodified x86 apps to run on Arm devices.
        # Windows 11 adds the ability to run unmodified x64 Windows apps on Arm devices!
        # Ref: https://learn.microsoft.com/en-us/windows/arm/overview
        if ($WindowsBuild -ge 22000) {
            # Windows 11
            $architecture = '64bit'
        } else {
            # Windows 10
            $architecture = '32bit'
        }
    }
    if (![String]::IsNullOrEmpty((arch_specific 'url' $manifest $architecture))) {
        return $architecture
    }
}

function Find-HistoricalManifestInCache($app, $bucket, $requestedVersion) {
    if (!(get_config USE_SQLITE_CACHE)) {
        return $null
    }

    if (!$bucket) {
        return $null
    }

    if (!(Get-Command 'Get-ScoopDBItem' -ErrorAction SilentlyContinue)) {
        . "$PSScriptRoot\database.ps1"
    }

    $dbResult = Get-ScoopDBItem -Name $app -Bucket $bucket -Version $requestedVersion

    if ($dbResult.Rows.Count -eq 0) { return $null }

    $manifestText = $dbResult.Rows[0]['manifest']
    if ([string]::IsNullOrWhiteSpace($manifestText)) { return $null }

    $manifestObj = $null
    try { $manifestObj = $manifestText | ConvertFrom-Json -ErrorAction Stop } catch {}
    $manifestVersion = if ($manifestObj -and $manifestObj.version) { $manifestObj.version } else { $requestedVersion }

    return @{ ManifestText = $manifestText; version = $manifestVersion; source = "sqlite_exact_match" }
}

function Find-HistoricalManifestInGit($app, $bucket, $requestedVersion) {
    if (!(get_config USE_GIT_HISTORY $true)) {
        return $null
    }

    if (!$bucket) {
        return $null
    }

    $bucketDir = Find-BucketDirectory $bucket -Root
    if (!(Test-Path "$bucketDir\.git")) {
        warn "Bucket '$bucket' is not a git repository. Cannot search historical versions."
        return $null
    }

    $innerBucketDir = Find-BucketDirectory $bucket
    if (-not (Test-Path $innerBucketDir -PathType Container)) {
        warn "Could not find inner bucket directory for '$bucket' at '$innerBucketDir'."
        return $null
    }
    $relativeManifestPath = (Get-RelativePath $bucketDir (Join-Path $innerBucketDir "$app.json")) -replace '\\', '/'

    try {
        # HEAD fast-path: skip pickaxe if HEAD already has the requested version.
        $headContent = Invoke-Git -Path $bucketDir -ArgumentList @('show', "HEAD`:$relativeManifestPath") 2>$null
        if ($headContent) {
            if ($headContent -is [Array]) { $headContent = $headContent -join "`n" }
            try {
                $headObj = $headContent | ConvertFrom-Json -ErrorAction Stop
                if ($headObj -and $headObj.version -eq $requestedVersion) {
                    return @{ ManifestText = $headContent; version = $requestedVersion; source = "git_manifest:HEAD" }
                }
            } catch {}
        }

        # Pickaxe. Regex avoids literal '"' because Windows command line strips
        # them before git sees the arg; '.' wildcards stand in for the JSON quotes.
        # The trailing class bounds the version: git -G has no lookahead for '5.20' vs '5.20.1'.
        $pattern = 'version.: .' + [regex]::Escape($requestedVersion) + '([^0-9A-Za-z._+-]|$)'
        $commits = @()
        $outG = Invoke-Git -Path $bucketDir -ArgumentList @('log', '--follow', '-n', '5', '--format=%H', '-G', $pattern, '--', $relativeManifestPath)
        if ($outG) { $commits = @($outG | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }

        if ($commits.Count -eq 0) {
            # -S literal fallback (same Windows quoting caveat).
            $searchLiteral = 'version: ' + $requestedVersion
            $outS = Invoke-Git -Path $bucketDir -ArgumentList @('log', '--follow', '-n', '5', '--format=%H', '-S', $searchLiteral, '--', $relativeManifestPath)
            if ($outS) { $commits = @($outS | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
        }

        foreach ($h in $commits) {
            foreach ($spec in @("$h", "$h^")) {
                $content = Invoke-Git -Path $bucketDir -ArgumentList @('show', "$spec`:$relativeManifestPath") 2>$null
                if (-not $content) { continue }
                if ($content -is [Array]) { $content = $content -join "`n" }
                try {
                    $obj = $content | ConvertFrom-Json -ErrorAction Stop
                } catch { continue }
                if ($obj -and $obj.version -eq $requestedVersion) {
                    return @{ ManifestText = $content; version = $requestedVersion; source = "git_manifest:$spec" }
                }
            }
        }
        return $null
    } catch { return $null }
}

function Find-HistoricalManifest($app, $bucket, $version, $workspace) {
    # Orchestrates historical manifest lookup using available providers (DB → Git)
    $result = $null

    if (get_config USE_SQLITE_CACHE) {
        $result = Find-HistoricalManifestInCache $app $bucket $version
        if ($result) {
            if ($result.ManifestText) {
                $path = Write-ManifestToUserCache -App $app -ManifestText $result.ManifestText -Directory $workspace
                return @{ path = $path; version = $result.version; source = $result.source }
            }
            return $result
        }
    }

    if (get_config USE_GIT_HISTORY $true) {
        $result = Find-HistoricalManifestInGit $app $bucket $version
        if ($result) {
            if ($result.ManifestText) {
                $path = Write-ManifestToUserCache -App $app -ManifestText $result.ManifestText -Directory $workspace
                return @{ path = $path; version = $result.version; source = $result.source }
            }
            return $result
        }
    }
    return $null
}


function Resolve-VersionedManifest($app, $bucket, $version, $workspace) {
    $app, $manifest, $bucket, $url = Get-Manifest "$bucket/$app" -IgnoreInstalled:([bool]$workspace)
    if (!$bucket) { $workspace = $null }
    if ($manifest -and "$($manifest.version)" -eq "$version") {
        $path = if ($bucket) { manifest_path $app $bucket } else { $url }
        if ($workspace) {
            ensure $workspace | Out-Null
            $copy = Join-Path $workspace "$app.json"
            Copy-Item -LiteralPath $path -Destination $copy -ErrorAction Stop
            $path = $copy
        }
        return [pscustomobject]@{ Path = $path; Bucket = $bucket; Pinned = $false }
    }

    # Try historical providers via orchestrator
    info "Resolving historical manifest for '$app' ($version)"
    $historicalResult = Find-HistoricalManifest $app $bucket $version $workspace
    if ($historicalResult) {
        return [pscustomobject]@{ Path = $historicalResult.path; Bucket = $bucket; Pinned = $true }
    }

    # No historical manifest; try autoupdate if available
    if (!($manifest.autoupdate)) {
        abort "Could not find manifest for '$app@$version' and no autoupdate is available"
    } else {
        warn "No historical manifest found for '$app@$version'; attempting autoupdate"
    }

    if (!$workspace) { $workspace = usermanifestsdir }
    ensure $workspace | Out-Null
    $manifest_path = Join-Path $workspace "$app.json"

    try {
        Invoke-AutoUpdate $app $manifest_path $manifest $version $(@{ })
        return [pscustomobject]@{ Path = $manifest_path; Bucket = $bucket; Pinned = $true }
    } catch {
        warn "Autoupdate failed for '$app@$version'"
        return $null
    }
}

function generate_user_manifest($app, $bucket, $version) {
    # 'autoupdate.ps1' 'buckets.ps1' 'manifest.ps1'
    $resolved = Resolve-VersionedManifest $app $bucket $version
    if ($resolved) { return $resolved.Path }
}

function url($manifest, $arch) { arch_specific 'url' $manifest $arch }
function installer($manifest, $arch) { arch_specific 'installer' $manifest $arch }
function uninstaller($manifest, $arch) { arch_specific 'uninstaller' $manifest $arch }
function hash($manifest, $arch) { arch_specific 'hash' $manifest $arch }
function extract_dir($manifest, $arch) { arch_specific 'extract_dir' $manifest $arch }
function extract_to($manifest, $arch) { arch_specific 'extract_to' $manifest $arch }

# Writes manifest text to usermanifestsdir
function Write-ManifestToUserCache {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$App,
        [Parameter(Mandatory = $true, Position = 1)][string]$ManifestText,
        [string]$Directory
    )
    if (!$Directory) { $Directory = usermanifestsdir }
    ensure $Directory | Out-Null
    $tempManifestPath = Join-Path $Directory "$App.json"
    $ManifestText | Out-UTF8File -FilePath $tempManifestPath
    return $tempManifestPath
}
