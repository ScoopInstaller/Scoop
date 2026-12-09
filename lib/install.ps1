function nightly_version($quiet = $false) {
    if (!$quiet) {
        warn "This is a nightly version. Downloaded files won't be verified."
    }
    return "nightly-$(Get-Date -Format 'yyyyMMdd')"
}

function failed_deps($manifest, $failed) {
    @(foreach ($spec in @($manifest.depends | Where-Object { $_ })) {
            $dep, $dep_bucket, $null = parse_app $spec
            $lookup = if ($dep_bucket) { "$dep_bucket/$dep" } else { $dep }
            $names = @($dep, (Get-Manifest $lookup)[0] | Select-Object -Unique)
            foreach ($name in $names) {
                $reason = @($failed[$name], $failed["$name (global)"]) |
                    Where-Object { $_ -and $_ -notmatch '^(skipped|blocked): ' } | Select-Object -First 1
                if ($reason) {
                    $name
                    break
                }
            }
        })
}

function test_version_chars($version) {
    # keep the regex semantically synced with the one in schema.json
    if ($version -match '^[A-Za-z0-9_.+\-]+\z') {
        return $true
    }
    error "Manifest version has unsupported character '$version'."
    return $false
}

function report_failed_deps($manifest, $app, $app_key, $failed) {
    $failed_deps = failed_deps $manifest $failed
    if ($failed_deps.Count -eq 0) { return $false }
    error "'$app' depends on $($failed_deps -join ', '), which failed."
    $failed[$app_key] = "dependency failed: $($failed_deps -join ', ')"
    return $true
}

function prepare_app($app, $architecture, $global, $manifest, $bucket, $version, $use_cache = $true, $check_hash = $true, $dir) {
    if (!$dir) { $dir = versiondir $app $version $global }
    ensure $dir | Out-Null
    $fname = @((url $manifest $architecture) | ForEach-Object { url_filename $_ })
    $hashes = @((hash $manifest $architecture)) | Where-Object { $_ }
    $key = if ($check_hash -and $hashes.Count) {
        ConvertTo-Json -Compress @($hashes, $fname, (extract_dir $manifest $architecture), (extract_to $manifest $architecture), [bool]$manifest.innosetup)
    } else { '' }
    $marker = "$dir\.scoop-extracted"
    $extracted = (Get-Content -LiteralPath $marker -Raw -ErrorAction SilentlyContinue) -join ''
    if ($use_cache -and $key -and $extracted.Trim() -eq $key) {
        return [PSCustomObject]@{ dir = $dir; fname = $fname }
    }
    # a junction is deleted with its target, so the persisted data is unlinked first
    unlink_persist_data $manifest $dir
    Remove-Item -LiteralPath $dir -Recurse -Force
    ensure $dir | Out-Null
    $download = Invoke-ScoopDownload $app $version $manifest $bucket $architecture $dir $use_cache $check_hash
    if ($null -eq $download) { return $null }
    Invoke-Extraction -Path $dir -Name $download -Manifest $manifest -ProcessorArchitecture $architecture
    if ($key) { [IO.File]::WriteAllText($marker, $key) }
    return [PSCustomObject]@{ dir = $dir; fname = $download }
}

function install_app($app, $architecture, $global, $suggested, $failed, $use_cache = $true, $check_hash = $true) {
    $app, $manifest, $bucket, $url = Get-Manifest $app
    $app_key = app_key $app $global

    if (!$manifest) {
        error "Couldn't find manifest for '$app'$(if ($bucket) { " from '$bucket' bucket" } elseif ($url) { " at '$url'" })."
        $failed[$app_key] = 'no manifest'
        return
    }

    $version = $manifest.version
    if (!$version) {
        error "Manifest doesn't specify a version."
        $failed[$app_key] = 'invalid manifest'
        return
    }
    if (!(test_version_chars $version)) {
        $failed[$app_key] = 'invalid manifest'
        return
    }

    if ($version -eq 'nightly') {
        $version = nightly_version
        $check_hash = $false
    }

    $architecture = Get-SupportedArchitecture $manifest $architecture
    if ($null -eq $architecture) {
        error "'$app' doesn't support current architecture!"
        $failed[$app_key] = 'unsupported architecture'
        return
    }
    if (report_failed_deps $manifest $app $app_key $failed) { return }

    # the update flow lives in 'lib/update.ps1' as well as in 'scoop-update.ps1'
    if ((get_config SHOW_MANIFEST $false) -and ($MyInvocation.ScriptName -notlike '*update.ps1')) {
        Write-Host "Manifest: $app.json"
        $style = get_config CAT_STYLE
        if ($style) {
            $manifest | ConvertToPrettyJson | bat --no-paging --style $style --language json
        } else {
            $manifest | ConvertToPrettyJson
        }
        $answer = Read-Host -Prompt 'Continue installation? [Y/n]'
        if (($answer -eq 'n') -or ($answer -eq 'N')) {
            # so that an update restores the version it replaced
            $failed[$app_key] = 'skipped: installation cancelled'
            return
        }
    }
    Write-Output "Installing '$app' ($version) [$architecture]$(if ($bucket) { " from '$bucket' bucket" } elseif ($url -like (usermanifestsdir) + '\*') { ' from generated manifest' } else { " from '$url'" })"

    $prepared = $null
    try {
        $prepared = prepare_app $app $architecture $global $manifest $bucket $version $use_cache $check_hash
    } catch {
        # the failure belongs to this app, not to the name it was requested with
        $failed[$app_key] = $_.Exception.Message
        error $_.Exception.Message
        return
    }
    if (!$prepared) {
        $failed[$app_key] = 'download failed'
        return
    }
    install_version $app $manifest $version $architecture $global $bucket $url $suggested $failed $prepared.dir $prepared.fname
}

function uninstall_version($app, $manifest, $version, $architecture, $global, $failed, $dir, $action, $reason = 'running process') {
    $app_key = app_key $app $global
    Invoke-HookScript -HookType 'pre_uninstall' -Manifest $manifest -Arch $architecture
    if (block_running_app $app $global $app_key $failed $action $reason) { return }
    try {
        Test-Path $dir -ErrorAction Stop | Out-Null
    } catch [UnauthorizedAccessException] {
        error "Access denied: $dir. You might need to restart."
        $failed[$app_key] = 'access denied'
        return
    }
    Write-Host "Uninstalling '$app' ($version)"
    if (!(Invoke-Installer -Path $dir -Manifest $manifest -ProcessorArchitecture $architecture -Global:$global -Uninstall)) {
        $failed[$app_key] = 'uninstaller failed'
    }
}

function install_version($app, $manifest, $version, $architecture, $global, $bucket, $url, $suggested, $failed, $dir, $fname) {
    $app_key = app_key $app $global
    $linked = $false
    # the installation modifies the extracted files, so they cannot be reused afterwards
    Remove-Item -LiteralPath "$dir\.scoop-extracted" -Force -ErrorAction SilentlyContinue
    try {
        $original_dir = $dir # keep reference to real (not linked) directory
        $persist_dir = persistdir $app $global

        Invoke-HookScript -HookType 'pre_install' -Manifest $manifest -ProcessorArchitecture $architecture

        if (!(Invoke-Installer -Path $dir -Name $fname -Manifest $manifest -ProcessorArchitecture $architecture -AppName $app -Global:$global)) {
            $failed[$app_key] = 'installer failed'
            return
        }
        ensure_install_dir_not_in_path $dir $global
        $dir = link_current $dir
        $linked = $true
        $linkInfo = [PSCustomObject]@{ env_installed = [PSCustomObject]@{} }
        link_app $manifest $dir $original_dir $persist_dir $global $architecture $linkInfo

        Invoke-HookScript -HookType 'post_install' -Manifest $manifest -ProcessorArchitecture $architecture

        # save info for uninstall
        save_installed_manifest $app $bucket $dir $url
        save_install_info @{ 'architecture' = $architecture; 'url' = $url; 'bucket' = $bucket; 'env_installed' = $linkInfo.env_installed } $dir

        if ($manifest.suggest) {
            $suggested[$app] = $manifest.suggest
        }

        success "'$app' ($version) was installed successfully!"
        if ($app -eq (get_config SHIM)) { Update-ShimInstance }

        show_notes $manifest $dir $original_dir $persist_dir
    } catch {
        $failed[$app_key] = $_.Exception.Message
        error $_.Exception.Message
        if ($linked) {
            # the failed version may have added shims or settings of its own
            try {
                unlink_app $app $manifest $original_dir $persist_dir $global $architecture $linkInfo
            } catch {
                warn "Failed to clean up the failed installation: $($_.Exception.Message)"
            }
        }
        return
    }
}

function Invoke-Installer {
    [CmdletBinding()]
    param (
        [string]
        $Path,
        [string[]]
        $Name,
        [psobject]
        $Manifest,
        [Alias('Arch', 'Architecture')]
        [ValidateSet('32bit', '64bit', 'arm64')]
        [string]
        $ProcessorArchitecture,
        [string]
        $AppName,
        [switch]
        $Global,
        [switch]
        $Uninstall
    )
    $type = if ($Uninstall) { 'uninstaller' } else { 'installer' }
    $installer = arch_specific $type $Manifest $ProcessorArchitecture
    if ($installer.file -or $installer.args) {
        # Installer filename is either explicit defined ('installer.file') or file name in the first URL
        if (!$Name) {
            $Name = url_filename @(url $manifest $architecture)
        }
        $progName = "$Path\$(coalesce $installer.file $Name[0])"
        if (!(is_in_dir $Path $progName)) {
            error "Error in manifest: $((Get-Culture).TextInfo.ToTitleCase($type)) $progName is outside the app directory."
            return $false
        } elseif (!(Test-Path $progName)) {
            error "$((Get-Culture).TextInfo.ToTitleCase($type)) $progName is missing."
            return $false
        }
        $substitutions = @{
            '$dir'     = $Path
            '$global'  = $Global
            '$version' = $Manifest.version
        }
        $fnArgs = substitute $installer.args $substitutions
        if ($progName.EndsWith('.ps1')) {
            & $progName @fnArgs
        } else {
            $status = Invoke-ExternalCommand $progName -ArgumentList $fnArgs -Activity "Running $type ..."
            if (!$status) {
                if ($Uninstall) {
                    error 'Uninstallation failed.'
                } else {
                    error "Installation failed. You might need to run 'scoop uninstall $AppName' before trying again."
                }
                return $false
            }
            # Don't remove installer if "keep" flag is set to true
            if (!$installer.keep) {
                Remove-Item $progName
            }
        }
    }
    Invoke-HookScript -HookType $type -Manifest $Manifest -ProcessorArchitecture $ProcessorArchitecture
    return $true
}

function Invoke-HookScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('installer', 'pre_install', 'post_install', 'uninstaller', 'pre_uninstall', 'post_uninstall')]
        [String] $HookType,
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [PSCustomObject] $Manifest,
        [Parameter(Mandatory = $true)]
        [Alias('Arch', 'Architecture')]
        [ValidateSet('32bit', '64bit', 'arm64')]
        [string]
        $ProcessorArchitecture
    )

    $script = arch_specific $HookType $Manifest $ProcessorArchitecture
    if ($HookType -in @('installer', 'uninstaller')) {
        $script = $script.script
    }
    if ($script) {
        Write-Host "Running $HookType script... " -NoNewline
        $script:deprecatedWarned = @{}
        try {
            $hookCompleted = $false
            # A stray 'break'/'continue' unwinds to the nearest loop; this one absorbs it, leaving the flag unset.
            foreach ($once in @(1)) {
                Invoke-Command ([scriptblock]::Create($script -join "`r`n"))
                $hookCompleted = $true
            }
            if (!$hookCompleted) {
                throw "Hook script '$HookType' aborted."
            }
        } catch {
            Write-Host 'Error.' -ForegroundColor DarkRed
            throw
        }
        Write-Host 'Done.' -ForegroundColor Green
    }
}

# Creates or updates the directory junction for [app]/current,
# pointing to the specified version directory for the app.
#
# Returns the 'current' junction directory if in use, otherwise
# the version directory.
function link_current($versiondir) {
    if (get_config NO_JUNCTION) {
        # without a junction the version with the newest install record is the current one
        Get-ChildItem -LiteralPath $versiondir -Filter '*install.json' -ErrorAction SilentlyContinue |
            ForEach-Object { $_.LastWriteTimeUtc = [datetime]::UtcNow }
        return $versiondir.ToString()
    }

    $currentdir = "$(Split-Path $versiondir)\current"

    Write-Host "Linking $(friendly_path $currentdir) => $(friendly_path $versiondir)"

    if ($currentdir -eq $versiondir) {
        abort "Error: Version 'current' is not allowed!"
    }

    if (Test-Path $currentdir) {
        # remove the junction
        attrib -R /L $currentdir
        Remove-Item $currentdir -Recurse -Force -ErrorAction Stop
    }

    New-DirectoryJunction $currentdir $versiondir | Out-Null
    attrib $currentdir +R /L
    return $currentdir
}

# Removes the directory junction for [app]/current which
# points to the current version directory for the app.
#
# Returns the 'current' junction directory (if it exists),
# otherwise the normal version directory.
function unlink_current($versiondir) {
    if (get_config NO_JUNCTION) { return $versiondir.ToString() }
    $currentdir = "$(Split-Path $versiondir)\current"

    if (Test-Path $currentdir) {
        Write-Host "Unlinking $(friendly_path $currentdir)"

        # remove read-only attribute on link
        attrib $currentdir -R /L

        # remove the junction
        Remove-Item $currentdir -Recurse -Force -ErrorAction Stop
        return $currentdir
    }
    return $versiondir
}

# The caller links 'current' first, so $dir is the linked directory.
function link_app($manifest, $dir, $original_dir, $persist_dir, $global, $architecture, $result = $null) {
    $version = Split-Path $original_dir -Leaf
    $env_set = arch_specific 'env_set' $manifest $architecture
    if ($env_set -and (arch_specific 'shortcuts' $manifest $architecture)) {
        $dp0 = $env_set | Get-Member -MemberType NoteProperty | Where-Object { $env_set.$($_.Name) -match '%~dp0' }
        if ($dp0) {
            warn "Start-menu shortcuts launch the executable directly and do not receive shim-only '%~dp0' environment values; use '`$dir' for a value needed by shortcuts."
        }
    }
    $env_installed = env_set $manifest $dir $persist_dir $global $architecture $version $result
    if ($result) { $result.env_installed = $env_installed }
    New-ShimFromManifest $manifest $dir $global $architecture $persist_dir $version
    create_startmenu_shortcuts $manifest $dir $global $architecture
    install_psmodule $manifest $dir $global
    env_add_path $manifest $dir $persist_dir $global $architecture $version
    # unlink all potential old link before re-persisting
    unlink_persist_data $manifest $original_dir
    # persist data
    persist_data $manifest $original_dir $persist_dir
    persist_permission $manifest $global
}

function unlink_app($app, $manifest, $dir, $persist_dir, $global, $architecture, $installInfo = $null) {
    $version = Split-Path $dir -Leaf
    if ($null -eq $installInfo) { $installInfo = install_info $app $version $global }
    Remove-ShimFromManifest $app $manifest $global $architecture
    rm_startmenu_shortcuts $manifest $global $architecture
    # If a junction was used during install, that will have been used
    # as the reference directory. Otherwise it will just be the version
    # directory.
    $refdir = unlink_current $dir
    uninstall_psmodule $manifest $refdir $global
    env_rm_path $manifest $refdir $persist_dir $global $architecture $version
    env_rm $manifest $refdir $persist_dir $global $architecture $version $installInfo
    # unlink all potential old link before doing recursive Remove-Item
    unlink_persist_data $manifest $dir
}

# to undo after installers add to path so that scoop manifest can keep track of this instead
function ensure_install_dir_not_in_path($dir, $global) {
    $path = (Get-EnvVar -Name 'PATH' -Global:$global)

    $fixed, $removed = find_dir_or_subdir $path "$dir"
    if ($removed) {
        $removed | ForEach-Object { Write-Output "Installer added '$(friendly_path $_)' to path. Removing." }
        Set-EnvVar -Name 'PATH' -Value $fixed -Global:$global
    }

    if (!$global) {
        $fixed, $removed = find_dir_or_subdir (Get-EnvVar -Name 'PATH' -Global) "$dir"
        if ($removed) {
            $removed | ForEach-Object { warn "Installer added '$_' to system path. You might want to remove this manually (requires admin permission)." }
        }
    }
}

function find_dir_or_subdir($path, $dir) {
    $dir = $dir.trimend('\')
    $fixed = @()
    $removed = @()
    $path.split(';') | ForEach-Object {
        if ($_) {
            if (($_ -eq $dir) -or ($_ -like "$dir\*")) { $removed += $_ }
            else { $fixed += $_ }
        }
    }
    return [string]::join(';', $fixed), $removed
}

function expand_vars($str, $dir, $persist_dir, $version, $known) {
    if ($str -match '^\$') {
        $expanded = Expand-ShimEnvValue $str $version $dir $persist_dir $known
        # an expression outside the known set stayed literal, and a literal is not a path
        if (![System.IO.Path]::IsPathRooted($expanded)) { return }
    }
    elseif ($str -match '^%') { return }
    elseif ([System.IO.Path]::IsPathRooted($str)) { $expanded = $str }
    else { $expanded = Join-Path $dir $str | Get-AbsolutePath }
    if ((is_in_dir $dir $expanded) -or (is_in_dir $persist_dir $expanded)) { $expanded }
}

function env_paths($manifest, $dir, $persist_dir, $arch, $version = $null, $global = $false) {
    $env_add_path = arch_specific 'env_add_path' $manifest $arch
    if (!$env_add_path) { return }
    $dir = $dir.TrimEnd('\')
    $values = @{}
    Get-ShimEnvSet $manifest $arch $dir $persist_dir $version $global | ForEach-Object { $values[$_.Name] = Get-ShimEnvApplied $_ $global }
    $env_add_path.Where({ $_ }).ForEach({
        $item = $_
        if ($item -match '^%(.+)%$') {
            $name = $Matches[1]
            if ($values.ContainsKey($name)) {
                if ((is_in_dir $dir $values[$name]) -or (is_in_dir $persist_dir $values[$name])) { $values[$name] }
            }
        } else {
            expand_vars $item $dir $persist_dir $version $values
        }
    }).Where({ $_ })
}

function env_add_path($manifest, $dir, $persist_dir, $global, $arch, $version = $null) {
    $path = env_paths $manifest $dir $persist_dir $arch $version $global
    if ($path) {
        if (get_config USE_ISOLATED_PATH) {
            # %SCOOP_PATH% is expanded from the process value, keep it in sync with the stored one
            $stored = Get-EnvVar -Name $scoopPathEnvVar -Global:$global
            if ($stored) {
                Set-Item "env:$scoopPathEnvVar" $stored
            } else {
                Remove-Item "env:$scoopPathEnvVar" -ErrorAction SilentlyContinue
            }
            Add-Path -Path ('%' + $scoopPathEnvVar + '%') -Global:$global
        }
        Add-Path -Path $path -TargetEnvVar $scoopPathEnvVar -Global:$global -Force
    }
}

function env_rm_path($manifest, $dir, $persist_dir, $global, $arch, $version = $null) {
    $path = env_paths $manifest $dir $persist_dir $arch $version $global
    if ($path) {
        Remove-Path -Path $path -Global:$global # TODO: Remove after forced isolating Scoop path
        Remove-Path -Path $path -TargetEnvVar $scoopPathEnvVar -Global:$global
    }
}

function env_set($manifest, $dir, $persist_dir, $global, $arch, $version = $null, $result = $null) {
    if ($null -eq $version) { $version = $manifest.version }
    $split = Get-ShimEnvSplit $manifest $arch $dir $persist_dir $version $global
    $scope = if ($global) { 'system' } else { 'user' }
    $written = [PSCustomObject]@{}
    if ($result) { $result.env_installed = $written }
    foreach ($entry in $split.Env) {
        if ($entry.Name -in @(Get-ShimEnvReferences $entry.Raw)) {
            abort "env_set '$($entry.Name)' cannot reference itself when it goes into the environment; use env_add_path for PATH changes."
        }
        if ($entry.ShimScoped -and $entry.Fallback -and (Test-ShimEnvWritable $entry)) { warn "'$($entry.Name)' goes into the $scope environment: $($entry.Fallback)." }
        $record = Set-ShimEnvEntry $entry $global
        if ($record) {
            $written | Add-Member -NotePropertyName $entry.Name -NotePropertyValue $record
            if ($result) { $result.env_installed = $written }
        }
    }
    return $written
}

# dependents go first so their references still resolve during removal
function env_rm($manifest, $dir, $persist_dir, $global, $arch, $version = $null, $installInfo = $null) {
    $entries = @(Get-ShimEnvOrder (Get-ShimEnvSet $manifest $arch $dir $persist_dir $version $global) -DependentsFirst)
    foreach ($entry in $entries) {
        if (!(Remove-ShimEnvEntry $entry $global $installInfo)) { continue }
        Write-Output "Removing $(if ($global) {'system'} else {'user'}) environment variable: $([char]0x1b)[34m$($entry.Name)$([char]0x1b)[0m"
    }
}

function show_notes($manifest, $dir, $original_dir, $persist_dir) {
    if ($manifest.notes) {
        Write-Output 'Notes'
        Write-Output '-----'
        Write-Output (wraptext (substitute $manifest.notes @{ '$dir' = $dir; '$original_dir' = $original_dir; '$persist_dir' = $persist_dir }))
        Write-Output '-----'
    }
}

function ensure_none_failed($apps) {
    foreach ($app in $apps) {
        $app = ($app -split '/|\\')[-1] -replace '\.json$', ''
        foreach ($global in $true, $false) {
            if ($global) {
                $instArgs = @('--global')
            } else {
                $instArgs = @()
            }
            if (failed $app $global) {
                if (installed $app $global) {
                    info "Repair previous failed installation of $app."
                    & "$PSScriptRoot\..\libexec\scoop-reset.ps1" $app @instArgs
                } else {
                    warn "Purging previous failed installation of $app."
                    & "$PSScriptRoot\..\libexec\scoop-uninstall.ps1" $app @instArgs
                }
            }
        }
    }
}

function show_failed_apps($failed, $action = 'install') {
    if (!$failed -or $failed.Count -eq 0) { return 0 }
    $errors = @($failed.Keys | Where-Object { $failed[$_] -notmatch '^(skipped|blocked): ' } | Sort-Object)
    $skipped = @($failed.Keys | Where-Object { $failed[$_] -match '^(skipped|blocked): ' } | Sort-Object)
    $blocked = @($skipped | Where-Object { $failed[$_] -match '^blocked: ' })
    if ($errors.Count -gt 0) {
        error "Failed to $action`: $((@($errors | ForEach-Object { "$_ ($($failed[$_]))" })) -join ', ')"
    }
    if ($skipped.Count -gt 0) {
        info "Skipped $action`: $((@($skipped | ForEach-Object { "$_ ($($failed[$_] -replace '^(skipped|blocked): ', ''))" })) -join ', ')"
    }
    # a blocked app is reported as skipped but still fails the command
    return $errors.Count + $blocked.Count
}

function show_suggestions($suggested) {
    $installed_apps = (installed_apps $true) + (installed_apps $false)

    foreach ($app in $suggested.keys) {
        $features = $suggested[$app] | Get-Member -type noteproperty | ForEach-Object { $_.name }
        foreach ($feature in $features) {
            $feature_suggestions = $suggested[$app].$feature

            $fulfilled = $false
            foreach ($suggestion in $feature_suggestions) {
                $suggested_app, $bucket, $null = parse_app $suggestion

                if ($installed_apps -contains $suggested_app) {
                    $fulfilled = $true
                    break
                }
            }

            if (!$fulfilled) {
                Write-Host "'$app' suggests installing '$([string]::join("' or '", $feature_suggestions))'." -ForegroundColor DarkYellow
            }
        }
    }
}

# Persistent data
function persist_def($persist) {
    if ($persist -is [Array]) {
        $source = $persist[0]
        $target = $persist[1]
    } else {
        $source = $persist
        $target = $null
    }

    if (!$target) {
        $target = $source
    }

    return $source, $target
}

function persist_data($manifest, $original_dir, $persist_dir) {
    $persist = $manifest.persist
    if ($persist) {
        $persist_dir = ensure $persist_dir

        if ($persist -is [String]) {
            $persist = @($persist)
        }

        $persist | ForEach-Object {
            $source, $target = persist_def $_

            Write-Host "Persisting $source"

            $source = $source.TrimEnd('/').TrimEnd('\\')

            $source = "$dir\$source"
            $target = "$persist_dir\$target"

            # if we have had persist data in the store, just create link and go
            if (Test-Path $target) {
                # if there is also a source data, rename it (to keep a original backup)
                if (Test-Path $source) {
                    Move-Item -Force $source "$source.original"
                }
                # we don't have persist data in the store, move the source to target, then create link
            } elseif (Test-Path $source) {
                # ensure target parent folder exist
                ensure (Split-Path -Path $target) | Out-Null
                Move-Item $source $target
                # we don't have neither source nor target data! we need to create an empty target,
                # but we can't make a judgement that the data should be a file or directory...
                # so we create a directory by default. to avoid this, use pre_install
                # to create the source file before persisting (DON'T use post_install)
            } else {
                $target = New-Object System.IO.DirectoryInfo($target)
                ensure $target | Out-Null
            }

            # create link
            if (is_directory $target) {
                # target is a directory, create junction
                New-DirectoryJunction $source $target | Out-Null
                attrib $source +R /L
            } else {
                # target is a file, create hard link
                New-Item -Path $source -ItemType HardLink -Value $target | Out-Null
            }
        }
    }
}

function unlink_persist_data($manifest, $dir) {
    $persist = $manifest.persist
    # unlink all junction / hard link in the directory
    if ($persist) {
        @($persist) | ForEach-Object {
            $source, $null = persist_def $_
            $source = Get-Item "$dir\$source" -ErrorAction SilentlyContinue
            if ($source.LinkType) {
                $source_path = $source.FullName
                # directory (junction)
                if ($source -is [System.IO.DirectoryInfo]) {
                    # remove read-only attribute on the link
                    attrib -R /L $source_path
                    # remove the junction
                    Remove-Item -Path $source_path -Recurse -Force -ErrorAction SilentlyContinue
                } else {
                    # remove the hard link
                    Remove-Item -Path $source_path -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
}

# check whether write permission for Users usergroup is set to global persist dir, if not then set
function persist_permission($manifest, $global) {
    if ($global -and $manifest.persist -and (is_admin)) {
        $path = persistdir $null $global
        $builtinUsersSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
        $target_rule = New-Object System.Security.AccessControl.FileSystemAccessRule($builtinUsersSid, 'Write', 'ObjectInherit', 'none', 'Allow')
        $acl = Get-Acl -Path $path
        $acl.SetAccessRule($target_rule)
        $acl | Set-Acl -Path $path
    }
}

# test if there are running processes
function test_running_process($app, $global) {
    $processdir = appdir $app $global | Convert-Path
    $running_processes = Get-Process | Where-Object { $_.Path -like "$processdir\*" } | Out-String

    if ($running_processes) {
        error "The following instances of `"$app`" are still running. Close them and try again."
        Write-Host $running_processes
        return $true
    }
    return $false
}

function block_running_app($app, $global, $app_key, $failed, $action, $reason = 'running process') {
    if (!(test_running_process $app $global)) { return $false }
    Write-Host "Running process detected, skip $action."
    $failed[$app_key] = "blocked: $reason"
    return $true
}

# wrapper function to create junction links
# Required to handle docker/for-win#12240
function New-DirectoryJunction($source, $target) {
    # test if this script is being executed inside a docker container
    if (Get-Service -Name cexecsvc -ErrorAction Ignore) {
        cmd.exe /d /c "mklink /j `"$source`" `"$target`""
    } else {
        New-Item -Path $source -ItemType Junction -Value $target
    }
}
