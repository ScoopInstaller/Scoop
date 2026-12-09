BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\buckets.ps1"
    . "$PSScriptRoot\..\lib\system.ps1"
    . "$PSScriptRoot\..\lib\manifest.ps1"
    . "$PSScriptRoot\..\lib\versions.ps1" # 'Select-CurrentVersion'
    . "$PSScriptRoot\..\lib\shortcuts.ps1"
    . "$PSScriptRoot\..\lib\psmodules.ps1"
    . "$PSScriptRoot\..\lib\shim.ps1"
    . "$PSScriptRoot\..\lib\install.ps1"
    . "$PSScriptRoot\..\lib\update.ps1"
    . "$PSScriptRoot\..\lib\download.ps1" # 'Invoke-ScoopDownload'
    . "$PSScriptRoot\..\lib\decompress.ps1" # 'Invoke-Extraction'
    . "$PSScriptRoot\..\lib\json.ps1" # 'ConvertToPrettyJson'
}

Describe 'appname_from_url' -Tag 'Scoop' {
    It 'should extract the correct name' {
        appname_from_url 'https://example.org/directory/foobar.json' | Should-Be 'foobar'
    }
}

Describe 'install_app' -Tag 'Scoop' {
    BeforeEach {
        $script:appdir = Join-Path $TestDrive ([guid]::NewGuid())
        Mock versiondir { "$script:appdir\$version" }
        Mock Get-Manifest { 'foo', [PSCustomObject]@{ version = '1.0' }, 'main', $null }
        Mock Get-SupportedArchitecture { '64bit' }
        Mock error {}
        Mock manifest_path { $null }
    }

    It 'should report the failure without aborting the batch' {
        Mock Get-SupportedArchitecture { $null }
        $failed = @{}

        install_app 'foo' '64bit' $false @{} $failed

        Should-Invoke error -Times 1 -ParameterFilter { $msg -like "*doesn't support current architecture*" }
        $failed.Keys | Should-BeCollection -Count 1
        $failed['foo'] | Should-Be 'unsupported architecture'
    }

    It 'should report the failure and keep installing the other apps when a hook aborts' {
        Mock Get-Manifest {
            if ($app -eq 'foo') {
                'foo', [PSCustomObject]@{ version = '1.0'; pre_install = 'abort "hook failed"' }, 'main', $null
            } else {
                'bar', [PSCustomObject]@{ version = '1.0' }, 'main', $null
            }
        }
        Mock Get-SupportedArchitecture { '64bit' }
        Mock Invoke-ScoopDownload { @('foo.zip') }
        Mock Invoke-Extraction {}
        Mock Invoke-Installer { $true }
        Mock ensure_install_dir_not_in_path {}
        Mock link_current { 'C:\fake\current' }
        Mock link_app {}
        Mock save_installed_manifest {}
        Mock save_install_info {}
        Mock show_notes {}
        Mock success {}
        Mock error {}
        Mock Write-Host {}
        $failed = @{}

        install_app 'foo' '64bit' $false @{} $failed
        install_app 'bar' '64bit' $false @{} $failed

        $failed.Keys | Should-BeCollection @('foo')
        $failed['foo'] | Should-Be 'hook failed'
        Should-Invoke Invoke-Installer -Times 1 -ParameterFilter { $AppName -eq 'bar' }
        show_failed_apps $failed 'install' | Should-Be 1
    }

    It 'should record a failed extraction under the app name' {
        Mock Get-Manifest { 'foo', [PSCustomObject]@{ version = '1.0' }, 'main', $null }
        Mock Get-SupportedArchitecture { '64bit' }
        Mock Invoke-ScoopDownload { @('foo.zip') }
        Mock Invoke-Extraction { throw 'archive is broken' }
        Mock error {}
        $failed = @{}

        install_app 'foo' '64bit' $false @{} $failed

        $failed['foo'] | Should-Be 'archive is broken'
        failed_deps ([PSCustomObject]@{ depends = @('foo') }) $failed | Should-BeCollection @('foo')
        Test-Path "$script:appdir\1.0\.scoop-extracted" | Should-BeFalse
    }

    It 'should skip an app whose dependency failed' {
        Mock Get-Manifest { 'bar', [PSCustomObject]@{ version = '1.0'; depends = @('foo') }, 'main', $null }
        Mock Get-SupportedArchitecture { '64bit' }
        Mock error {}
        $failed = @{ 'foo' = 'download failed' }

        install_app 'bar' '64bit' $false @{} $failed

        Should-Invoke error -Times 1 -ParameterFilter { $msg -like '*depends on foo*' }
        $failed['bar'] | Should-Be 'dependency failed: foo'
    }



    It 'should ignore a dependency that was only skipped or blocked' {
        $manifest = [PSCustomObject]@{ depends = @('foo', 'baz', 'extras/bar') }
        $failed = @{ 'foo' = 'skipped: held to version 1.0'; 'baz' = 'blocked: running process'; 'bar (global)' = 'download failed' }

        $deps = failed_deps $manifest $failed

        $deps | Should-BeCollection -Count 1
        @($deps)[0] | Should-Be 'bar'
    }

    It 'should find the failure of a dependency listed under its old name' {
        $manifest = [PSCustomObject]@{ depends = @('old-name') }
        $failed = @{ 'new-name' = 'download failed' }
        Mock Get-Manifest { 'new-name', $null, 'main', $null }

        failed_deps $manifest $failed | Should-BeCollection @('new-name')
    }

    It 'should not ask for the manifest when the update flow installs a dependency' {
        Mock get_config { if ($name -eq 'SHOW_MANIFEST') { $true } else { $default } }
        Mock Write-Host {}
        Mock ConvertToPrettyJson { '{}' }
        Mock Invoke-ScoopDownload { throw 'stopped' }
        $asked = [ref]0
        Mock Read-Host { $asked.Value = $asked.Value + 1; 'y' }
        # the guard looks at the file the call comes from, so the second call runs from 'update.ps1'
        $caller = Join-Path $TestDrive 'update.ps1'
        [IO.File]::WriteAllText($caller, "`$script:appdir = '$($script:appdir.Replace("'", "''"))'`r`ninstall_app `$args[0] '64bit' `$false `$args[1] `$args[2]")

        install_app 'foo' '64bit' $false @{} @{}
        $asked.Value | Should-Be 1
        $asked.Value = 0

        & $caller 'foo' @{} @{}

        $asked.Value | Should-Be 0
    }
}

Describe 'prepare_app' -Tag 'Scoop' {
    BeforeEach {
        Mock Invoke-ScoopDownload { @('foo.zip') }
        Mock Invoke-Extraction {}
    }

    It 'should reuse an extraction while the archive and the layout did not change' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid())
        $manifest = [PSCustomObject]@{ version = '1.0'; hash = 'sha256:abc'; url = 'https://example.org/foo.zip' }

        $prepared = prepare_app 'foo' '64bit' $false $manifest 'main' '1.0' $true $true $dir
        prepare_app 'foo' '64bit' $false $manifest 'main' '1.0' $true $true $dir | Out-Null
        Should-Invoke Invoke-Extraction -Times 1
        Should-Invoke Invoke-ScoopDownload -Times 1

        prepare_app 'foo' '64bit' $false $manifest 'main' '1.0' $false $true $dir | Out-Null
        Should-Invoke Invoke-ScoopDownload -Times 2

        Mock Invoke-HookScript {}
        Mock Invoke-Installer { $true }
        Mock ensure_install_dir_not_in_path {}
        Mock link_current { $dir }
        Mock link_app { $result.env_installed = [PSCustomObject]@{ APP_SETTING = [PSCustomObject]@{ Value = 'x'; SessionValue = 'x' } } }
        Mock save_installed_manifest {}
        Mock save_install_info {}
        Mock show_notes {}
        Mock success {}
        install_version 'foo' $manifest '1.0' '64bit' $false 'main' $null @{} @{} $prepared.dir $prepared.fname

        Should-Invoke save_install_info -Times 1 -ParameterFilter { $info.env_installed.APP_SETTING.Value -eq 'x' }
        Test-Path "$dir\.scoop-extracted" | Should-BeFalse
        prepare_app 'foo' '64bit' $false $manifest 'main' '1.0' $true $true $dir | Out-Null
        Should-Invoke Invoke-Extraction -Times 3
    }
}

Describe 'prepare_app over a persisted directory' -Tag 'Scoop', 'Windows' {
    It 'should keep the persisted data when the version is unpacked again' {
        $dir = Join-Path $TestDrive 'apps\foo\1.0'
        $persist = Join-Path $TestDrive 'persist\foo\data'
        New-Item -ItemType Directory -Path $persist -Force | Out-Null
        [IO.File]::WriteAllText("$persist\inner.txt", 'USER DATA')
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        cmd /c mklink /J "$dir\data" $persist | Out-Null
        New-Item -ItemType Directory -Path "$TestDrive\src\data" -Force | Out-Null
        [IO.File]::WriteAllText("$TestDrive\src\data\inner.txt", 'ARCHIVE DATA')
        Compress-Archive -Path "$TestDrive\src\*" -DestinationPath "$TestDrive\foo.zip" -Force

        Mock Invoke-ScoopDownload { Copy-Item "$TestDrive\foo.zip" -Destination (Join-Path $dir 'foo.zip'); @('foo.zip') }
        $manifest = [PSCustomObject]@{ version = '1.0'; url = 'https://example.org/foo.zip'; persist = 'data' }

        prepare_app 'foo' '64bit' $false $manifest 'main' '1.0' $false $true $dir | Out-Null

        [IO.File]::ReadAllText("$persist\inner.txt") | Should-Be 'USER DATA'
        [IO.File]::ReadAllText("$dir\data\inner.txt") | Should-Be 'ARCHIVE DATA'
    }
}


Describe 'link_app' -Tag 'Scoop' {
    BeforeAll {
        $current = '/fake/app/current'
        $version = '/fake/app/1.0'
        Mock New-ShimFromManifest {}
        Mock create_startmenu_shortcuts {}
        Mock install_psmodule {}
        Mock env_add_path {}
        Mock env_set {}
        Mock unlink_persist_data {}
        Mock persist_data {}
        Mock persist_permission {}
    }

    It 'warns when a shortcut bypasses a shim that resolves dp0' {
        Mock warn {}
        $manifest = [PSCustomObject]@{
            shortcuts = @(, @('app.exe', 'App'))
            env_set = [PSCustomObject]@{ 'APP_HOME' = '%~dp0config' }
        }

        link_app $manifest $current $version '/fake/persist' $false '64bit'

        Should-Invoke warn -Times 1 -ParameterFilter { $msg -like "*shortcut*%~dp0*`$dir*" }
    }

    It 'should link through current and persist the version' {
        Mock env_set { [PSCustomObject]@{ APP_SETTING = [PSCustomObject]@{ Value = 'x'; SessionValue = 'x' } } }
        $linkInfo = [PSCustomObject]@{ env_installed = [PSCustomObject]@{} }
        link_app ([PSCustomObject]@{}) $current $version '/fake/persist' $false '64bit' $linkInfo

        Should-Invoke New-ShimFromManifest -Times 1 -ParameterFilter { $dir -eq $current -and $Version -eq '1.0' }
        Should-Invoke create_startmenu_shortcuts -Times 1 -ParameterFilter { $dir -eq $current }
        Should-Invoke install_psmodule -Times 1 -ParameterFilter { $dir -eq $current }
        Should-Invoke env_add_path -Times 1 -ParameterFilter { $dir -eq $current -and $version -eq '1.0' }
        Should-Invoke env_set -Times 1 -ParameterFilter { $dir -eq $current -and $version -eq '1.0' }
        Should-Invoke unlink_persist_data -Times 1 -ParameterFilter { $dir -eq $version }
        Should-Invoke persist_data -Times 1 -ParameterFilter { $original_dir -eq $version }
        $linkInfo.env_installed.APP_SETTING.Value | Should-Be 'x'
    }

    It 'does not remove a matching environment value when the shim carries it' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Get-EnvVar { "$current\bin" }
        Mock Set-EnvVar {}
        Mock warn {}
        $manifest = [PSCustomObject]@{
            bin = @('env-host.exe')
            env_set = [PSCustomObject]@{ 'env?:SCOOP_SHIM_DIR' = '$dir\bin' }
        }

        link_app $manifest $current $version '/fake/persist' $false '64bit'

        Should-Invoke Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_SHIM_DIR' }
    }
}

Describe 'link_current' -Tag 'Scoop' {
    It 'should record the version as current when junctions are disabled' {
        Mock get_config { $true }
        $dir = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $record = Join-Path $dir 'scoop-install.json'
        [IO.File]::WriteAllText($record, '{}')
        (Get-Item $record).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-1)

        link_current $dir | Should-Be $dir

        ((Get-Item $record).LastWriteTimeUtc -gt [datetime]::UtcNow.AddMinutes(-1)) | Should-BeTrue
    }
}
Describe 'save_env_installed' -Tag 'Scoop' {
    It 'persists empty and written values without dropping install info' {
        $dir = Join-Path $TestDrive 'foo\1.0'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [IO.File]::WriteAllText("$dir\scoop-install.json", '{"architecture":"64bit","bucket":"main"}')
        Mock versiondir { $dir }

        save_env_installed 'foo' '1.0' $false ([PSCustomObject]@{})
        $info = install_info 'foo' '1.0' $false

        $info.architecture | Should-Be '64bit'
        $info.bucket | Should-Be 'main'
        $info.env_installed.PSObject.Properties.Name | Should-BeNull

        save_env_installed 'foo' '1.0' $false ([PSCustomObject]@{ APP_SETTING = [PSCustomObject]@{ Value = 'x'; SessionValue = 'x' } })
        $info = install_info 'foo' '1.0' $false

        $info.env_installed.APP_SETTING.Value | Should-Be 'x'
    }

    It 'round-trips multiline environment values' {
        $dir = Join-Path $TestDrive 'foo\1.0-multiline'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [IO.File]::WriteAllText("$dir\scoop-install.json", '{}')
        Mock versiondir { $dir }
        $value = "first`nsecond`tthird"
        $written = [PSCustomObject]@{ APP_SETTING = [PSCustomObject]@{ Value = $value; SessionValue = $value } }

        save_env_installed 'foo' '1.0-multiline' $false $written
        $json = Get-Content -LiteralPath "$dir\scoop-install.json" -Raw -Encoding UTF8
        [regex]::IsMatch($json, '"Value"\s*:\s*"first\\nsecond\\tthird"') | Should-BeTrue
        [regex]::IsMatch($json, '"SessionValue"\s*:\s*"first\\nsecond\\tthird"') | Should-BeTrue
        $info = install_info 'foo' '1.0-multiline' $false

        $info.env_installed.APP_SETTING.Value | Should-Be $value
        $info.env_installed.APP_SETTING.SessionValue | Should-Be $value
    }
}

Describe 'unlink_app' -Tag 'Scoop' {
    BeforeAll {
        $current = '/fake/app/current'
        $version = '/fake/app/1.0'
        Mock Remove-ShimFromManifest {}
        Mock rm_startmenu_shortcuts {}
        Mock unlink_current { '/fake/app/current' }
        Mock uninstall_psmodule {}
        Mock env_rm_path {}
        Mock env_rm {}
        Mock install_info { [PSCustomObject]@{ env_installed = [PSCustomObject]@{} } }
        Mock unlink_persist_data {}
    }

    It 'should unlink through current and persist the version' {
        unlink_app 'foo' ([PSCustomObject]@{}) $version '/fake/persist' $false '64bit'

        Should-Invoke uninstall_psmodule -Times 1 -ParameterFilter { $dir -eq $current }
        Should-Invoke env_rm_path -Times 1 -ParameterFilter { $dir -eq $current }
        Should-Invoke env_rm -Times 1 -ParameterFilter { $dir -eq $current }
        Should-Invoke unlink_persist_data -Times 1 -ParameterFilter { $dir -eq $version }
    }
}

Describe 'remove_obsolete_wiring' -Tag 'Scoop' {
    BeforeAll {
        $old_path = Get-AbsolutePath '/fake/app/current/old'
        $ctx = [PSCustomObject]@{
            app              = 'foo'
            dir              = '/fake/app/1.0'
            persist_dir      = '/fake/persist'
            global           = $false
            architecture     = '64bit'
            new_architecture = '64bit'
        }
        Mock rm_startmenu_shortcuts {}
        Mock Remove-Path {}
        Mock Set-EnvVar {}
        Mock uninstall_psmodule {}
    }

    It 'should remove the entries the new manifest dropped' {
        $shimdir = Join-Path $TestDrive 'shims'
        New-Item -ItemType Directory -Path $shimdir -Force | Out-Null
        'path = "x"' | Set-Content (Join-Path $shimdir 'old.shim')
        'path = "y"' | Set-Content (Join-Path $shimdir 'kept.shim')
        Mock shimdir { $shimdir }

        $old = [PSCustomObject]@{ bin = @('old.exe', 'kept.exe', 'tool.exe') }
        $new = [PSCustomObject]@{ bin = @('kept.exe', 'tool.cmd') }

        remove_obsolete_wiring $ctx $old $new

        (Test-Path (Join-Path $shimdir 'old.shim')) | Should-BeFalse
        (Test-Path (Join-Path $shimdir 'kept.shim')) | Should-BeTrue
    }

    It 'should compare the new manifest with the new architecture' {
        $shimdir = Join-Path $TestDrive 'shims'
        New-Item -ItemType Directory -Path $shimdir -Force | Out-Null
        'path = "x"' | Set-Content (Join-Path $shimdir 'old.shim')
        Mock shimdir { $shimdir }

        $arm64_ctx = [PSCustomObject]@{
            app              = 'foo'
            dir              = '/fake/app/1.0'
            persist_dir      = '/fake/persist'
            global           = $false
            architecture     = 'arm64'
            new_architecture = '64bit'
        }
        $old = [PSCustomObject]@{ architecture = [PSCustomObject]@{ arm64 = [PSCustomObject]@{ bin = @('old.exe') } } }
        $new = [PSCustomObject]@{ architecture = [PSCustomObject]@{
                '64bit' = [PSCustomObject]@{ bin = @('new.exe') }
                arm64   = [PSCustomObject]@{ bin = @('old.exe') }
            } }

        remove_obsolete_wiring $arm64_ctx $old $new

        (Test-Path (Join-Path $shimdir 'old.shim')) | Should-BeFalse
    }

    It 'should remove the dropped environment entries' {
        $old = [PSCustomObject]@{ env_set = [PSCustomObject]@{ OLD_VAR = 'x' } }
        $new = [PSCustomObject]@{ env_set = [PSCustomObject]@{ KEPT_VAR = 'y' } }
        Mock Get-EnvVar { 'x' } -ParameterFilter { $Name -eq 'OLD_VAR' }
        Mock install_info { [PSCustomObject]@{ env_installed = [PSCustomObject]@{ OLD_VAR = [PSCustomObject]@{ Value = 'x'; SessionValue = 'x' } } } }

        remove_obsolete_wiring $ctx $old $new

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'OLD_VAR' }
        Should-Invoke Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'KEPT_VAR' }
    }

    It 'should clear a scoped value the new manifest declares differently' {
        Mock Get-EnvVar { 'v1' }
        $old = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:FOO' = 'v1' } }
        $new = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:FOO' = 'v2' } }

        remove_obsolete_wiring $ctx $old $new

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'FOO' -and $Value -eq '' }

        # a value someone else put there is not this update's to clear
        Mock Get-EnvVar { 'someone-else' }
        remove_obsolete_wiring $ctx $old $new

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'FOO' -and $Value -eq '' }
    }

    It 'should expand the old values with the directory the old version was linked at' {
        # without junctions the old version was linked at its version directory, not at 'current'
        Mock get_config { $true } -ParameterFilter { $Name -eq 'NO_JUNCTION' }
        Mock Get-EnvVar { '/fake/app/1.0\bin' }
        $old = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:FOO' = '$dir\bin' } }
        $new = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:FOO' = '$dir\bin' } }

        remove_obsolete_wiring $ctx $old $new

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'FOO' -and $Value -eq '' }
    }

    It 'should keep a value the record never wrote, after a rename' {
        Mock Get-EnvVar { 'x' }
        # the rename moved the old directory, so the record has to be the one read before it
        Mock install_info { throw 'the old directory is gone' }
        $renamed = [PSCustomObject]@{
            app = 'bar'; dir = '/fake/app/1.0'; version = '2.0'; persist_dir = '/fake/persist'
            global = $false; architecture = '64bit'; new_architecture = '64bit'; renamed_from = 'foo'
            install = [PSCustomObject]@{ env_installed = [PSCustomObject]@{} }
        }
        $old = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:FOO' = 'x' } }

        remove_obsolete_wiring $renamed $old ([PSCustomObject]@{})

        Should-Invoke Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'FOO' }
    }

    It 'should remove the dropped paths' {
        $old = [PSCustomObject]@{ env_add_path = @('old', 'kept') }
        $new = [PSCustomObject]@{ env_add_path = @('kept') }

        remove_obsolete_wiring $ctx $old $new

        Should-Invoke Remove-Path -ParameterFilter { $old_path -in $Path }
    }

    It 'should remove every old path without junctions' {
        Mock get_config { $true } -ParameterFilter { $Name -eq 'NO_JUNCTION' }
        $old = [PSCustomObject]@{ env_add_path = @('scripts') }
        $new = [PSCustomObject]@{ env_add_path = @('scripts') }

        remove_obsolete_wiring $ctx $old $new

        Should-Invoke Remove-Path -ParameterFilter { (Get-AbsolutePath '/fake/app/1.0/scripts') -in $Path }
    }

    It 'uses the requested version when pruning env_add_path' {
        $version_ctx = [PSCustomObject]@{
            app              = 'foo'
            dir              = '/fake/app/1.0'
            version          = '2.0'
            persist_dir      = '/fake/persist'
            global           = $false
            architecture     = '64bit'
            new_architecture = '64bit'
        }
        $old = [PSCustomObject]@{
            env_add_path = @('%APP_BIN%')
            env_set = [PSCustomObject]@{ APP_BIN = '$dir\$version\scripts' }
        }
        $new = [PSCustomObject]@{
            env_add_path = @('%APP_BIN%')
            env_set = [PSCustomObject]@{ APP_BIN = '$dir\$version\scripts' }
        }

        remove_obsolete_wiring $version_ctx $old $new

        Should-Invoke Remove-Path -ParameterFilter { '\fake\app\current\1.0\scripts' -in $Path }
    }

    It 'should keep the module when the name did not change' {
        $old = [PSCustomObject]@{ psmodule = [PSCustomObject]@{ name = 'mod' } }
        $new = [PSCustomObject]@{ psmodule = [PSCustomObject]@{ name = 'mod' } }

        remove_obsolete_wiring $ctx $old $new

        Should-Invoke uninstall_psmodule -Times 0
    }
}

Describe 'restore_app' -Tag 'Scoop' {
    It 'should not fail when the links cannot be recreated' {
        $ctx = [PSCustomObject]@{
            app          = 'foo'
            dir          = '/fake/app/1.0'
            persist_dir  = '/fake/persist'
            global       = $false
            architecture = '64bit'
            old_manifest = [PSCustomObject]@{ version = '1.0' }
            old_version  = '1.0'
            backup       = $null
        }
        Mock installed_manifest { [PSCustomObject]@{ version = '1.0' } }
        Mock link_current { '/fake/app/current' }
        Mock link_app { throw 'cannot link' }

        restore_app $ctx
    }

    It 'should not fail when the current link cannot be created' {
        $ctx = [PSCustomObject]@{
            app          = 'foo'
            dir          = '/fake/app/1.0'
            persist_dir  = '/fake/persist'
            global       = $false
            architecture = '64bit'
            old_manifest = [PSCustomObject]@{ version = '1.0' }
            old_version  = '1.0'
            backup       = $null
        }
        Mock installed_manifest { [PSCustomObject]@{ version = '1.0' } }
        Mock link_current { throw 'cannot link current' }
        Mock link_app {}
        Mock warn {}

        restore_app $ctx

        Should-Invoke warn -Times 1
    }

    It 'keeps ownership when restore skips a value that survived the failed update' {
        $ctx = [PSCustomObject]@{
            app          = 'foo'
            dir          = '/fake/app/1.0'
            persist_dir  = '/fake/persist'
            global       = $false
            architecture = '64bit'
            old_manifest = [PSCustomObject]@{ version = '1.0' }
            old_version  = '1.0'
            backup       = $null
        }
        $saveDir = Join-Path $TestDrive 'foo\1.0'
        New-Item -ItemType Directory -Path $saveDir -Force | Out-Null
        Mock installed_manifest { [PSCustomObject]@{ version = '1.0' } }
        Mock versiondir { $saveDir }
        Mock install_info {
            [PSCustomObject]@{ env_installed = [PSCustomObject]@{ SCOOP_DEFAULT = [PSCustomObject]@{ Value = '1'; SessionValue = '1' } } }
        }
        Mock Get-EnvVar { '1' }
        Mock link_current { '/fake/app/current' }
        Mock link_app { $result.env_installed = [PSCustomObject]@{} }
        Mock save_install_info { $script:savedInfo = $info }

        restore_app $ctx

        $script:savedInfo.env_installed.SCOOP_DEFAULT.Value | Should-Be '1'
    }
}

Describe 'show_failed_apps' -Tag 'Scoop' {
    It 'should list the failed apps with their reason' {
        Mock error {}

        show_failed_apps @{ 'foo' = 'reason one'; 'bar' = 'reason two' } 'update'

        Should-Invoke error -Times 1 -ParameterFilter { $msg -like '*foo (reason one)*' -and $msg -like '*bar (reason two)*' }
    }

    It 'should report skipped apps separately' {
        Mock error {}
        Mock info {}

        $failed_count = show_failed_apps @{ 'foo' = 'skipped: held to version 1.0'; 'bar' = 'reason' }

        Should-Invoke error -Times 1 -ParameterFilter { $msg -like '*bar (reason)*' }
        Should-Invoke info -Times 1 -ParameterFilter { $msg -like '*foo (held to version 1.0)*' }
        $failed_count | Should-Be 1
    }

    It 'should count blocked apps towards the exit code' {
        Mock error {}
        Mock info {}

        $failed_count = show_failed_apps @{ 'foo' = 'blocked: running process' } 'update'

        Should-Invoke info -Times 1 -ParameterFilter { $msg -like '*foo (running process)*' }
        $failed_count | Should-Be 1
    }

    It 'should not count apps that were skipped on purpose' {
        Mock error {}
        Mock info {}

        $failed_count = show_failed_apps @{ 'foo' = 'skipped: held to version 1.0' } 'update'

        $failed_count | Should-Be 0
    }
}

Describe 'env add and remove path' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        # test data
        $manifest = @{
            'env_add_path' = @('foo', 'bar', '.', '..')
        }
        $testdir = Join-Path $PSScriptRoot 'path-test-directory'
        $global = $false
        $persist_dir = 'D:\persist\app'
    }

    It 'should concat the correct path' {
        Mock Add-Path {}
        Mock Remove-Path {}

        # adding
        env_add_path $manifest $testdir $global
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -like "$testdir\foo" }
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -like "$testdir\bar" }
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -like $testdir }
        Should-Invoke -CommandName Add-Path -Times 0 -ParameterFilter { $Path -like $PSScriptRoot }

        env_rm_path $manifest $testdir $global
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -like "$testdir\foo" }
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -like "$testdir\bar" }
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -like $testdir }
        Should-Invoke -CommandName Remove-Path -Times 0 -ParameterFilter { $Path -like $PSScriptRoot }
    }

    It 'should not evaluate a PowerShell expression in env_add_path' {
        Mock Add-Path {}
        $marker = Join-Path $TestDrive 'env-add-path-expression-ran'
        $manifest = @{ 'env_add_path' = @("`$(Set-Content -LiteralPath '$marker' -Value ran)") }

        env_add_path $manifest $testdir $persist_dir $global

        (Test-Path -LiteralPath $marker) | Should-BeFalse
    }

    It 'should read a value the manifest declares for the path' {
        Mock Add-Path {}
        # a shim-only declaration never reaches the shell, so the path has to come from the manifest
        $manifest = @{
            'env_set'      = [pscustomobject]@{ 'env!:APP_HOME' = '$dir' }
            'env_add_path' = @('$env:APP_HOME\bin')
        }

        env_add_path $manifest $testdir $persist_dir $global

        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -eq "$testdir\bin" }
    }

    It 'should read the value a default leaves in place' {
        Mock Add-Path {}
        Mock Get-EnvVar {}
        Mock Get-EnvVar { "$persist_dir\custom" } -ParameterFilter { $Name -eq 'APP_HOME' }
        $manifest = @{
            'env_set'      = [pscustomobject]@{ 'env?:APP_HOME' = '$dir' }
            'env_add_path' = @('%APP_HOME%')
        }

        env_add_path $manifest $testdir $persist_dir $global

        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -eq "$persist_dir\custom" }
    }

    It 'should expand $persist_dir and $dir in env_add_path' {
        Mock Add-Path {}
        Mock Remove-Path {}

        $manifest = @{ 'env_add_path' = @('$persist_dir\bin', '$dir\lib') }

        env_add_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -like "$persist_dir\bin" }
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -like "$testdir\lib" }

        env_rm_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -like "$persist_dir\bin" }
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -like "$testdir\lib" }
    }

    It 'should expand %VAR% from the variables env_set defines' {
        Mock Add-Path {}
        Mock Remove-Path {}

        $manifest = [PSCustomObject]@{
            env_set      = [PSCustomObject]@{ 'COOP_TEST_DIR' = '$persist_dir\bin'; 'APP-HOME' = '$persist_dir\lib' }
            env_add_path = @('%COOP_TEST_DIR%', '%APP-HOME%', '%SOME_OTHER_VAR%', '%TEMP%\bin')
        }

        env_add_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -contains "$persist_dir\bin" }
        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -contains "$persist_dir\lib" }
        Should-Invoke -CommandName Add-Path -Times 0 -ParameterFilter { $Path -contains '%SOME_OTHER_VAR%' }
        Should-Invoke -CommandName Add-Path -Times 0 -ParameterFilter { $Path -contains '%TEMP%\bin' }

        env_rm_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -contains "$persist_dir\bin" }
        Should-Invoke -CommandName Remove-Path -Times 1 -ParameterFilter { $Path -contains "$persist_dir\lib" }
    }

    It 'should not accept a %VAR% that points outside the app directories' {
        Mock Add-Path {}

        $manifest = [PSCustomObject]@{
            env_set      = [PSCustomObject]@{ 'COOP_TEST_OUT' = 'D:\elsewhere' }
            env_add_path = @('%COOP_TEST_OUT%')
        }

        env_add_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Add-Path -Times 0
    }

    It 'should keep the session %SCOOP_PATH% in sync with the stored value' {
        Mock get_config { $true } -ParameterFilter { $Name -eq 'USE_ISOLATED_PATH' }
        Mock Add-Path {}
        Mock Set-Item {}
        Mock Remove-Item {}

        $manifest = @{ 'env_add_path' = @('$dir\bin') }

        Mock Get-EnvVar { 'D:\apps\a\current' }
        env_add_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Set-Item -Times 1 -ParameterFilter { $Path -eq "env:$scoopPathEnvVar" -and $Value -eq 'D:\apps\a\current' }

        Mock Get-EnvVar { $null }
        env_add_path $manifest $testdir $persist_dir $global
        Should-Invoke -CommandName Remove-Item -Times 1 -ParameterFilter { $Path -eq "env:$scoopPathEnvVar" }
    }
}

Describe 'env_set' -Tag 'Scoop', 'Windows' {
    BeforeEach {
        Mock Set-EnvVar {}
        Mock Set-Content {}
        Mock warn {}
        # this body reads neither env form, so every entry reaches the environment
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.4.0'; Features = @('expand', 'dp0') } }
        $shimdir = Join-Path $TestDrive 'shims'
        Mock shimdir { $shimdir }
        $null = New-Item -ItemType Directory -Path $shimdir -Force
    }

    It 'writes a value the body cannot read into the environment' {
        # the BeforeEach body has neither 'env' for a default nor 'expand' for a marker
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{
                'env?:SCOOP_DEFAULT' = '$dir\bin'
                'env!:SCOOP_VAR'     = '%TEMP%\app'
            } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_DEFAULT' -and $Value -eq "$TestDrive\bin" }
        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_VAR' -and $Value -eq '%TEMP%\app' }
    }

    It 'does not evaluate PowerShell expressions in env_set values' {
        $marker = Join-Path $TestDrive 'env-set-expression-ran'
        $value = "`$(Set-Content -LiteralPath '$marker' -Value ran)"
        $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject]@{ SCOOP_LITERAL = $value } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_LITERAL' -and $Value -eq $value }
        (Test-Path -LiteralPath $marker) | Should-BeFalse
    }

    It 'expands an environment name and keeps the text after it' {
        [Environment]::SetEnvironmentVariable('SCOOP_TEST(ROOT)', $TestDrive, 'Process')
        $env:SCOOP_TEST_USER = 'alice'
        try {
            $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject]@{
                    SCOOP_BRACED = '${env:SCOOP_TEST(ROOT)}\app'
                    SCOOP_SUFFIX = '$env:SCOOP_TEST_USER.config'
                } }
            env_set $manifest $TestDrive $TestDrive $false '64bit'

            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_BRACED' -and $Value -eq "$TestDrive\app" }
            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_SUFFIX' -and $Value -eq 'alice.config' }
        } finally {
            [Environment]::SetEnvironmentVariable('SCOOP_TEST(ROOT)', $null, 'Process')
            Remove-Item 'env:\SCOOP_TEST_USER' -ErrorAction SilentlyContinue
        }
    }

    It 'expands the directory and version forms a manifest names' {
        $dir = Join-Path $TestDrive 'apps\foo\current'
        $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject]@{
                APP_TOOLS   = '$scoopdir\tools'
                APP_PEER    = '$(appdir msys2 $global)\usr\bin'
                APP_USER    = '$(appdir msys2)\usr\bin'
                APP_VERSION = '$version\config'
            } }

        env_set $manifest $dir $TestDrive $false '64bit' '2.0'

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_TOOLS' -and $Value -eq "$scoopdir\tools" }
        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_PEER' -and $Value -eq "$TestDrive\apps\msys2\usr\bin" }
        # without '$global' the manifest asks for the user scope even when this app is global
        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_USER' -and $Value -eq "$(appdir msys2 $false)\usr\bin" }
        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_VERSION' -and $Value -eq '2.0\config' }
    }

    It 'leaves an expression it does not know as written' {
        $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject]@{ APP_CMD = '$(Get-Date)' } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_CMD' -and $Value -eq '$(Get-Date)' }
    }

    It 'keeps a default that is already set anywhere' {
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{ 'env?:SCOOP_DEFAULT' = 'a'; 'env!:SCOOP_FORCED' = 'b' } }
        Mock Get-EnvVar { 'already-there' }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_DEFAULT' }
        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_FORCED' -and $Value -eq 'b' }

        $env:SCOOP_DEFAULT = 'from-shell'
        try {
            Mock Get-EnvVar {}
            env_set $manifest $TestDrive $TestDrive $false '64bit'

            Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_DEFAULT' }
            Should-Invoke -CommandName Set-EnvVar -Times 2 -ParameterFilter { $Name -eq 'SCOOP_FORCED' }
        } finally {
            Remove-Item 'env:\SCOOP_DEFAULT' -ErrorAction SilentlyContinue
        }
    }

    It 'reads the value a default leaves in place' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Get-EnvVar { 'from-user' } -ParameterFilter { $Name -eq 'SCOOP_HOME' -and -not $Global }
        Mock Get-EnvVar { 'from-machine' } -ParameterFilter { $Name -eq 'SCOOP_HOME' -and $Global }
        $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject][ordered]@{
                'env?:SCOOP_HOME' = '$dir'
                'env!:SCOOP_CONF' = '$env:SCOOP_HOME\config'
            } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        # the default yields to what the app will see, which is the user value and not the declaration
        Should-Invoke Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_HOME' }
        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_CONF' -and $Value -eq 'from-user\config' }
    }

    It 'keeps a value whose expansion would lose its quotes out of the shim' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        $env:SCOOP_QUOTED = '"hello world"'
        try {
            $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject][ordered]@{
                    SCOOP_BASE        = '%SCOOP_QUOTED%'
                    'env!:SCOOP_COPY' = '%SCOOP_BASE%'
                } }

            env_set $manifest $TestDrive $TestDrive $false '64bit'

            # the body would strip the quotes the registry keeps, so the copy cannot live in a shim
            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_COPY' }
        } finally {
            Remove-Item 'env:\SCOOP_QUOTED' -ErrorAction SilentlyContinue
        }
    }

    It 'writes a global default even when the installer has one of their own' {
        Mock Get-EnvVar {}
        Mock Get-EnvVar { 'admin-only' } -ParameterFilter { -not $Global }
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{ 'env?:SCOOP_DEFAULT' = 'a' } }

        env_set $manifest $TestDrive $TestDrive $true '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_DEFAULT' -and $Global }
    }

    It 'names the missing feature when a %~dp0 value has to fall back' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.4.0'; Features = @('env', 'env-force', 'expand') } }
        Mock warn {}
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{ 'env!:SCOOP_MARKS' = '%~dp0lib' } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        # nothing but a shim can resolve it, so it is named rather than written as dead text
        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_MARKS' }
        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*SCOOP_MARKS*dp0*" }
    }

    It 'names a %~dp0 value that has no shim to live in' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock warn {}
        $manifest = @{ env_set = [pscustomobject]@{ 'env!:SCOOP_MARKS' = '%~dp0lib' } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_MARKS' }
        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*SCOOP_MARKS*shim*" }
    }

    It 'leaves an entry that reads itself where it is' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{ 'env!:SCOOP_PATH' = '$env:SCOOP_PATH;$dir\bin' } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'

        # a value that extends its own variable belongs in the shim, not in the environment of every program
        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_PATH' }
    }

    It 'rejects environment self-references that cannot be removed safely' {
        Mock abort { throw $msg }
        $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject]@{ 'env!:PATH' = '$env:PATH;$dir\bin' } }

        { env_set $manifest $TestDrive $TestDrive $false '64bit' } | Should-Throw '*cannot reference itself*'

        $manifest.env_set.'env!:PATH' = '%PATH%;$dir\bin'
        { env_set $manifest $TestDrive $TestDrive $false '64bit' } | Should-Throw '*cannot reference itself*'
    }

    It 'keeps values dependent on env_set declarations in the environment' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Set-EnvVar { Set-Item "env:\$Name" $Value }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        $manifest = @{ version = 'nightly'; bin = @('env-host.exe'); env_set = [pscustomobject][ordered]@{
            'env!:APP_SOURCE' = '"quoted value"'
            'env!:APP_COPY' = '$env:APP_SOURCE'
            'env!:APP_VERSION' = '$version'
        } }
        try {
            env_set $manifest $TestDrive $TestDrive $false '64bit' 'nightly-20261201'
            New-ShimFromManifest $manifest $TestDrive $false '64bit' $TestDrive 'nightly-20261201'

            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_SOURCE' -and $Value -eq '"quoted value"' }
            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_COPY' -and $Value -eq '"quoted value"' }
            @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
                "path = `"$TestDrive\env-host.exe`"",
                'env!:APP_VERSION = nightly-20261201'
            )
        } finally {
            Remove-Item 'env:\APP_SOURCE','env:\APP_COPY' -ErrorAction SilentlyContinue
        }
    }

    It 'writes a multi-level dependency chain in order' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.4.0'; Features = @('expand', 'dp0') } }
        Mock Set-EnvVar { Set-Item "env:\$Name" $Value }
        # alphabetical key order is opposite to the dependency order
        $manifest = @{
            bin     = @('env-host.exe')
            env_set = [pscustomobject][ordered]@{
                'SCOOP_ROOT' = $TestDrive
                'APP_HOME' = '$env:SCOOP_ROOT\home'
                'APP_CONFIG' = '$env:APP_HOME\config'
            }
        }
        try {
            env_set $manifest $TestDrive $TestDrive $false '64bit'

            Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_HOME' -and $Value -eq "$TestDrive\home" }
            Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_CONFIG' -and $Value -eq "$TestDrive\home\config" }
        } finally {
            Remove-Item 'env:\SCOOP_ROOT','env:\APP_HOME' -ErrorAction SilentlyContinue
        }
    }

    It 'rejects a shim value that depends on another shim-only dp0 value' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock abort { throw $msg }
        $manifest = @{
            bin     = @('env-host.exe')
            env_set = [pscustomobject][ordered]@{
                'env!:SCOOP_DP0A' = '%~dp0data'
                'env!:SCOOP_DP0B' = '%SCOOP_DP0A%\more'
            }
        }

        { Get-ShimEnvSplit $manifest '64bit' $TestDrive $TestDrive } | Should-Throw '*cannot reference a shim-only*'
    }

    It 'keeps values changed by shim parsing in the environment' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{
            'env!:APP_QUOTED' = '"-Dgreeting=hello world"'
            'env!:APP_SPACED' = ' leading and trailing '
        } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'
        New-ShimFromManifest $manifest $TestDrive $false '64bit' $TestDrive

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_QUOTED' -and $Value -eq '"-Dgreeting=hello world"' }
        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_SPACED' -and $Value -eq ' leading and trailing ' }
        @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
            "path = `"$TestDrive\env-host.exe`""
        )
    }

    It 'keeps multiline values out of the shim file' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        $value = "first`nsecond"
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{ 'env!:APP_CONFIG' = $value } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'
        New-ShimFromManifest $manifest $TestDrive $false '64bit' $TestDrive

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_CONFIG' -and $Value -eq $value }
        @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
            "path = `"$TestDrive\env-host.exe`""
        )
    }

    It 'keeps a %~dp0 value in the shim' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        $manifest = @{ bin = @('env-host.exe'); env_set = [pscustomobject]@{ 'env!:SCOOP_DP0' = '%~dp0data' } }

        env_set $manifest $TestDrive $TestDrive $false '64bit'
        New-ShimFromManifest $manifest $TestDrive $false '64bit' $TestDrive

        # a value only a shim can resolve has nowhere else to go
        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_DP0' }
        @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
            "path = `"$TestDrive\env-host.exe`"",
            'env!:SCOOP_DP0 = %~dp0data'
        )
    }

    It 'keeps the fallback when one bin is not run through a shim' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        $env_set = [pscustomobject]@{ 'env?:SCOOP_SHIM_DIR' = '$dir\bin' }

        # a script wrapper reads no .shim
        env_set @{ bin = @('helper.ps1', 'env-host.exe'); env_set = $env_set } $TestDrive $TestDrive $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_SHIM_DIR' -and $Value -eq "$TestDrive\bin" }
    }

    It 'keeps a value in the shim when a shortcut starts the app without it' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        $env_set = [pscustomobject]@{ 'env?:SCOOP_SHIM_DIR' = '$dir\bin' }

        env_set @{ bin = @('env-host.exe'); shortcuts = @(, @('env-host.exe', 'Env Host')); env_set = $env_set } $TestDrive $TestDrive $false '64bit'

        # 'env?:' is a default, so a launch path that skips the shim sees the user's own value, not a new global one
        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_SHIM_DIR' }
    }

    It 'keeps a value another entry names in the environment, so a shim line can read it' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Mock Set-EnvVar { Set-Item "env:\$Name" $Value }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        # the second entry names the first, the third keeps the reference for Windows to expand
        $manifest = @{
            bin     = @('env-host.exe')
            env_set = [pscustomobject][ordered]@{
                'env!:SCOOP_LINK_A' = $TestDrive
                'env!:SCOOP_LINK_B' = '$env:SCOOP_LINK_A\data'
                'env!:SCOOP_LINK_C' = '%SCOOP_LINK_A%\pct'
            }
        }
        try {
            env_set $manifest $TestDrive $TestDrive $false '64bit'
            New-ShimFromManifest $manifest $TestDrive $false '64bit' $TestDrive

            Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_LINK_A' }
            @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
                "path = `"$TestDrive\env-host.exe`"",
                "env!:SCOOP_LINK_B = $TestDrive\data",
                'env!:SCOOP_LINK_C = %SCOOP_LINK_A%\pct'
            )
        } finally {
            Remove-Item 'env:\SCOOP_LINK_A' -ErrorAction SilentlyContinue
        }
    }

    It 'gives each entry the value an earlier one sets' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force') } }
        Mock Set-EnvVar { Set-Item "env:\$Name" $Value }
        Mock Add-Path {}
        [IO.File]::WriteAllText("$TestDrive\env-host.exe", 'not a real binary')
        $manifest = @{
            bin     = @('env-host.exe')
            env_set = [pscustomobject][ordered]@{
                'SCOOP_CHAIN_A'       = $TestDrive
                'SCOOP_CHAIN_ENV'     = '$env:SCOOP_CHAIN_A\bin'
                'env!:SCOOP_CHAIN_FI' = '$env:SCOOP_CHAIN_A\lib'
            }
        }
        try {
            env_set $manifest $TestDrive $TestDrive $false '64bit'
            New-ShimFromManifest $manifest $TestDrive $false '64bit' $TestDrive

            Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_CHAIN_ENV' -and $Value -eq "$TestDrive\bin" }
            @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
                "path = `"$TestDrive\env-host.exe`"",
                "env!:SCOOP_CHAIN_FI = $TestDrive\lib"
            )
        } finally {
            Remove-Item 'env:\SCOOP_CHAIN_A' -ErrorAction SilentlyContinue
        }
    }
}

Describe 'env_set with a %VAR% reference' -Tag 'Scoop', 'Windows' {
    BeforeEach {
        Mock Set-EnvVar {}
        Mock Set-Content {}
        Mock warn {}
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        $manifest = @{ bin = @('helper.ps1'); env_set = [pscustomobject]@{ 'env!:APP_OPTS' = '%APP_BASE% --config $dir\config' } }
    }

    It 'leaves a cross-variable reference for Windows to expand' {
        $env:APP_BASE = '--fast'
        try {
            env_set $manifest 'C:\app' 'C:\persist' $false '64bit'

            # the registry keeps the chain, while this shell gets today's expanded value
            Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_OPTS' -and $Value -eq '%APP_BASE% --config C:\app\config' }
            Should-Invoke -CommandName Set-Content -Times 1 -ParameterFilter { $Value -eq '--fast --config C:\app\config' }
        } finally {
            Remove-Item 'env:\APP_BASE' -ErrorAction SilentlyContinue
        }
    }
}

Describe 'env_rm' -Tag 'Scoop', 'Windows' {
    BeforeEach {
        Mock Set-EnvVar {}
        Mock Set-Content {}
    }

    It 'removes dependent variables before the values they expand' {
        $env:APP_ROOT = "$TestDrive\app"
        $env:ZZ_CONFIG = "$TestDrive\app\bin"
        Mock Get-EnvVar { "$TestDrive\app" } -ParameterFilter { $Name -eq 'APP_ROOT' }
        Mock Get-EnvVar { '%APP_ROOT%\bin' } -ParameterFilter { $Name -eq 'ZZ_CONFIG' }
        Mock Set-EnvVar { if (!$Value) { Remove-Item "env:\$Name" -ErrorAction SilentlyContinue } }
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject][ordered]@{
            APP_ROOT = '$dir\app'
            ZZ_CONFIG = '%APP_ROOT%\bin'
        } }
        try {
            env_rm $manifest $TestDrive $TestDrive $false '64bit'

            (Test-Path env:\APP_ROOT) | Should-BeFalse
            (Test-Path env:\ZZ_CONFIG) | Should-BeFalse
            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_ROOT' }
            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'ZZ_CONFIG' }
        } finally {
            Remove-Item 'env:\APP_ROOT','env:\ZZ_CONFIG' -ErrorAction SilentlyContinue
        }
    }

    It 'takes back a value it wrote and leaves one it did not' {
        # a plain entry is held to the same rule as a shim-scoped one
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env!:APP_OPTS' = '--config $dir\config'; 'SCOOP_PLAIN' = 'x' } }
        Mock Get-EnvVar { '--config C:\app\config' } -ParameterFilter { $Name -eq 'APP_OPTS' }
        Mock Get-EnvVar { 'x' } -ParameterFilter { $Name -eq 'SCOOP_PLAIN' }

        env_rm $manifest 'C:\app' 'C:\persist' $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_OPTS' -and !$Value }
        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_PLAIN' -and !$Value }

        Mock Get-EnvVar { 'someone-else' }
        env_rm $manifest 'C:\app' 'C:\persist' $false '64bit'

        Should-Invoke -CommandName Set-EnvVar -Times 2
    }

    It 'leaves a value alone when it changed only by case' {
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject]@{ SCOOP_CASE = 'value' } }
        $env:SCOOP_CASE = 'VALUE'
        try {
            # the registry holds another case, so it is not this entry's value
            Mock Get-EnvVar { 'VALUE' }
            env_rm $manifest 'C:\app' 'C:\persist' $false '64bit'

            Should-Invoke Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_CASE' }
            $env:SCOOP_CASE | Should-Be 'VALUE'

            # the registry does match, but the shell already holds another case, so the shell copy stays
            Mock Get-EnvVar { 'value' }
            env_rm $manifest 'C:\app' 'C:\persist' $false '64bit'

            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_CASE' -and !$Value }
            $env:SCOOP_CASE | Should-Be 'VALUE'
        } finally {
            Remove-Item env:\SCOOP_CASE -ErrorAction SilentlyContinue
        }
    }

    It 'keeps a pre-existing default absent from the write record' {
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:SCOOP_DEFAULT' = '1' } }
        $installInfo = [PSCustomObject]@{ env_installed = [PSCustomObject]@{} }
        Mock Get-EnvVar { '1' }

        env_rm $manifest 'C:\app' 'C:\persist' $false '64bit' $null $installInfo

        Should-Invoke Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_DEFAULT' }

        $installInfo.env_installed = [PSCustomObject]@{ SCOOP_DEFAULT = [PSCustomObject]@{ Value = '1'; SessionValue = '1' } }
        env_rm $manifest 'C:\app' 'C:\persist' $false '64bit' $null $installInfo

        Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_DEFAULT' -and !$Value }
    }

    It 'cleans a global value using the installing account value' {
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject]@{ APP_CONFIG = '$env:USERPROFILE\app.cfg' } }
        $installInfo = [PSCustomObject]@{
            env_installed = [PSCustomObject]@{
                APP_CONFIG = [PSCustomObject]@{ Value = 'C:\Users\installer\app.cfg'; SessionValue = 'C:\Users\installer\app.cfg' }
            }
        }
        $oldUserProfile = $env:USERPROFILE
        $env:USERPROFILE = 'C:\Users\uninstaller'
        $env:APP_CONFIG = 'C:\Users\installer\app.cfg'
        Mock Get-EnvVar { 'C:\Users\installer\app.cfg' }
        try {
            env_rm $manifest 'C:\app' 'C:\persist' $true '64bit' $null $installInfo

            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_CONFIG' -and !$Value }
            Test-Path env:\APP_CONFIG | Should-BeFalse
        } finally {
            $env:USERPROFILE = $oldUserProfile
            Remove-Item env:\APP_CONFIG -ErrorAction SilentlyContinue
        }
    }

    It 'uses the saved session value for percent-variable entries' {
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject]@{ APP_TEMP = '%TEMP%\app' } }
        $installInfo = [PSCustomObject]@{
            env_installed = [PSCustomObject]@{
                APP_TEMP = [PSCustomObject]@{ Value = '%TEMP%\app'; SessionValue = 'C:\Users\installer\Temp\app' }
            }
        }
        $oldTemp = $env:TEMP
        $oldAppTemp = $env:APP_TEMP
        $env:TEMP = 'C:\Users\uninstaller\Temp'
        $env:APP_TEMP = 'C:\Users\installer\Temp\app'
        Mock Get-EnvVar { '%TEMP%\app' }
        try {
            env_rm $manifest 'C:\app' 'C:\persist' $true '64bit' $null $installInfo

            Should-Invoke Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'APP_TEMP' -and !$Value }
            Test-Path env:\APP_TEMP | Should-BeFalse
        } finally {
            $env:TEMP = $oldTemp
            if ($null -eq $oldAppTemp) { Remove-Item env:\APP_TEMP -ErrorAction SilentlyContinue } else { $env:APP_TEMP = $oldAppTemp }
        }
    }
}

Describe 'env_rm with a shim-scoped entry' -Tag 'Scoop', 'Windows' {
    BeforeEach {
        Mock Set-EnvVar {}
        Mock Set-Content {}
    }

    It 'removes only the variables it put into the environment' {
        $manifest = [PSCustomObject]@{ env_set = [PSCustomObject]@{ 'env?:SCOOP_SHIM_ONLY' = '$dir\bin'; 'SCOOP_PLAIN' = 'b' } }
        $installInfo = [PSCustomObject]@{
            env_installed = [PSCustomObject]@{
                SCOOP_SHIM_ONLY = [PSCustomObject]@{ Value = "$TestDrive\bin"; SessionValue = "$TestDrive\bin" }
                SCOOP_PLAIN = [PSCustomObject]@{ Value = 'b'; SessionValue = 'b' }
            }
        }
        Mock Get-EnvVar { 'someone-else' } -ParameterFilter { $Name -eq 'SCOOP_SHIM_ONLY' }
        Mock Get-EnvVar { 'b' } -ParameterFilter { $Name -eq 'SCOOP_PLAIN' }

        env_rm $manifest $TestDrive $TestDrive $false '64bit' $null $installInfo

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_PLAIN' }
        Should-Invoke -CommandName Set-EnvVar -Times 0 -ParameterFilter { $Name -eq 'SCOOP_SHIM_ONLY' }

        Mock Get-EnvVar { "$TestDrive\bin" } -ParameterFilter { $Name -eq 'SCOOP_SHIM_ONLY' }
        env_rm $manifest $TestDrive $TestDrive $false '64bit' $null $installInfo

        Should-Invoke -CommandName Set-EnvVar -Times 1 -ParameterFilter { $Name -eq 'SCOOP_SHIM_ONLY' }
    }
}

Describe 'persist_def' -Tag 'Scoop' {
    It 'parses string correctly' {
        $source, $target = persist_def 'test'
        $source | Should-Be 'test'
        $target | Should-Be 'test'
    }

    It 'should handle sub-folder' {
        $source, $target = persist_def 'foo/bar'
        $source | Should-Be 'foo/bar'
        $target | Should-Be 'foo/bar'
    }

    It 'should handle arrays' {
        # both specified
        $source, $target = persist_def @('foo', 'bar')
        $source | Should-Be 'foo'
        $target | Should-Be 'bar'

        # only first specified
        $source, $target = persist_def @('foo')
        $source | Should-Be 'foo'
        $target | Should-Be 'foo'

        # null value specified
        $source, $target = persist_def @('foo', $null)
        $source | Should-Be 'foo'
        $target | Should-Be 'foo'
    }
}

Describe 'update_app' -Tag 'Scoop' {
    BeforeAll {
        . "$PSScriptRoot\..\lib\versions.ps1" # 'Select-CurrentVersion'
        . "$PSScriptRoot\..\lib\depends.ps1" # 'Get-Dependency'
        . "$PSScriptRoot\..\lib\json.ps1" # 'ConvertToPrettyJson'
    }
    BeforeEach {
        Mock Select-CurrentVersion { '3.24.0' }
        Mock test_running_process { $app -eq 'foo' }
        Mock get_config { $default }
        $script:depends = $null
        $script:architecture = '64bit'
        $script:bucket_version = '3.24.1'
        Mock Write-Host {}
        Mock warn {}
        Mock install_info { [PSCustomObject]@{ architecture = $script:architecture; url = (usermanifest $app) } }
        Mock installed_manifest { [PSCustomObject]@{ version = '3.24.0' } }
        Mock manifest { [PSCustomObject]@{ version = '3.24.0'; url = 'https://example.org/foo.zip' } }
        Mock Find-AppBucket { [PSCustomObject]@{ version = $script:bucket_version; depends = $script:depends; url = 'https://example.org/foo.zip' }, 'extras' }
        $script:appdir = Join-Path $TestDrive ([guid]::NewGuid())
        Mock versiondir { "$script:appdir\$version" }
        $script:archive_hash = 'sha256:abc'
        Mock Invoke-ScoopDownload { @('foo.zip') }
        Mock Invoke-Extraction {}
        Mock Invoke-Installer { $true }
        Mock remove_obsolete_wiring {}
        Mock restore_app {}
        Mock error {}
        Mock install_version {}
        Mock install_app {}
    }

    It 'keeps the version of an app installed from an auto-generated manifest' {
        $failed = @{}
        update_app 'foo' $false $false $false $false @{} $failed

        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*'foo' (3.24.0) is already installed*" }
        Should-Invoke -CommandName Find-AppBucket -Times 0
        $failed.Count | Should-Be 0
    }

    It 'upgrades an app installed from an auto-generated manifest with -f' {
        $failed = @{}
        update_app 'foo' $false $true $true $false @{} $failed

        Should-Invoke -CommandName Write-Host -Times 1 -ParameterFilter { $Object -like '*3.24.0 -> 3.24.1*' }
        Should-Invoke -CommandName Find-AppBucket -Times 1
    }

    It 'replaces the version of an install already recorded as failed' {
        Mock test_running_process { $false }
        $failed = @{ foo = 'not installed correctly' }
        update_app 'foo' $false $true $true $false @{} $failed

        Should-Invoke -CommandName install_version -Times 1
        $failed['foo'] | Should-Be 'not installed correctly'
    }

    It 'downloads the new version before it skips a running app' {
        # the hook shares the output stream, so its text must not decide the outcome
        Mock Invoke-HookScript { Write-Output 'Stopping app' }
        $failed = @{}
        update_app 'foo' $false $true $true $false @{} $failed

        Should-Invoke -CommandName Invoke-ScoopDownload -Times 1
        Should-Invoke -CommandName install_app -Times 0
        Should-Invoke -CommandName install_version -Times 0
        Should-Invoke -CommandName test_running_process -Times 1
        $failed['foo'] | Should-Be 'blocked: running process, the new version was downloaded'
    }

    It 'should skip a running app before downloading when it is configured' {
        Mock get_config { if ($name -eq 'download_while_running') { $false } else { $default } }
        $failed = @{}
        update_app 'foo' $false $true $true $false @{} $failed

        Should-Invoke -CommandName Invoke-ScoopDownload -Times 0
        $failed['foo'] | Should-Be 'blocked: running process'
    }

    It 'should not install the app when a dependency failed' {
        Mock Get-Dependency { @('dep') }
        Mock installed { $false }
        Mock install_app { $failed['dep'] = 'download failed' }
        Mock test_running_process { $false }
        $script:depends = @('dep')
        $failed = @{}

        update_app 'foo' $false $true $true $false @{} $failed

        Should-Invoke install_version -Times 0
        $failed['foo'] | Should-Be 'dependency failed: dep'
        Should-Invoke restore_app -Times 1
    }

    It 'should install the extraction helper before it unpacks the new version' {
        $script:order = @()
        Mock Get-InstallationHelper { '7zip' }
        Mock Get-Dependency { @('7zip') }
        Mock installed { $false }
        Mock install_app { $script:order += 'helper' }
        Mock Invoke-Extraction { $script:order += 'extract' }
        Mock test_running_process { $false }
        $failed = @{}

        update_app 'foo' $false $true $true $false @{} $failed

        $script:order.IndexOf('helper') | Should-Be 0
        $script:order.IndexOf('extract') | Should-Be 1
    }

    It 'should keep the saved architecture for the old version' {
        Mock installed_manifest { [PSCustomObject]@{ version = '3.24.0' } }
        Mock test_running_process { $false }
        $script:architecture = 'arm64'
        $failed = @{}

        update_app 'foo' $false $true $true $false @{} $failed

        Should-Invoke Invoke-Installer -Times 1 -ParameterFilter { $ProcessorArchitecture -eq 'arm64' }
        Should-Invoke install_version -Times 1 -ParameterFilter { $architecture -ne 'arm64' }
    }

    It 'should download the version before it removes the old one when reinstalling it' {
        $script:order = @()
        Mock installed_manifest { [PSCustomObject]@{ version = '3.24.0' } }
        Mock Invoke-ScoopDownload { $script:order += 'download'; @('foo.zip') }
        Mock Invoke-Installer { $script:order += 'uninstall'; $true }
        Mock Move-Item {}
        Mock Remove-Item {}
        Mock test_running_process { $false }
        $script:bucket_version = '3.24.0'
        $failed = @{}

        update_app 'foo' $false $true $false $false @{} $failed

        $script:order.IndexOf('download') | Should-Be 0
        $script:order.IndexOf('uninstall') | Should-Be 1
        Should-Invoke Invoke-ScoopDownload -Times 1 -ParameterFilter { $dir -like '*_3.24.0.new' }
        Should-Invoke Remove-Item -Times 1 -ParameterFilter { $Path -like '*_3.24.0.new' }
    }


    It 'should switch to a version that is still installed instead of unpacking it' {
        Mock manifest { [PSCustomObject]@{ version = '3.24.1'; url = 'https://example.org/foo.zip' } }
        Mock link_current { $versiondir }
        Mock link_app {}
        Mock remove_obsolete_wiring {}
        Mock Invoke-HookScript {}
        $script:retained = Join-Path $TestDrive ([guid]::NewGuid())
        Mock versiondir { $script:retained }
        New-Item -ItemType Directory -Path $script:retained -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:retained 'scoop-manifest.json'), '{}')
        $failed = @{}

        update_app 'foo' $false $false $false $true @{} $failed

        $failed['foo'] | Should-Be 'blocked: running process'
        Should-Invoke -CommandName link_app -Times 0

        Mock test_running_process { $false }
        $failed = @{}
        update_app 'foo' $false $false $false $true @{} $failed

        Should-Invoke -CommandName Invoke-ScoopDownload -Times 0
        Should-Invoke -CommandName Invoke-Extraction -Times 0
        Should-Invoke -CommandName Invoke-Installer -Times 0
        Should-Invoke -CommandName install_version -Times 0
        Should-Invoke -CommandName link_app -Times 1 -ParameterFilter { $original_dir -eq $script:retained }
        Should-Invoke -CommandName remove_obsolete_wiring -Times 1 -ParameterFilter { $ctx.new_architecture -eq '64bit' }
        $failed.Count | Should-Be 0

        Mock installed_manifest { [PSCustomObject]@{ version = '3.24.0'; depends = @('dep') } }
        Mock Get-Dependency { @('dep') }
        Mock installed { $false }
        Mock install_app {}
        $failed = @{}
        update_app 'foo' $false $false $false $false @{} $failed

        Should-Invoke -CommandName install_app -Times 1 -ParameterFilter { $app -eq 'dep' }

        # a dependency that is already installed keeps its bucket, which may be gone
        Mock installed { $true }
        Mock Get-Dependency { throw 'no manifest' }
        $failed = @{}
        update_app 'foo' $false $false $false $false @{} $failed

        $failed.Count | Should-Be 0

        # the switch can fail after it linked the target version
        Mock installed_manifest { [PSCustomObject]@{ version = $version } }
        Mock link_app { throw 'missing target' }
        $failed = @{}
        update_app 'foo' $false $false $false $false @{} $failed

        $failed['foo'] | Should-Be 'missing target'
        Should-Invoke -CommandName remove_obsolete_wiring -Times 1 -ParameterFilter { $old_manifest.version -eq '3.24.1' -and $new_manifest.version -eq '3.24.0' }
        Should-Invoke -CommandName restore_app -Times 1

        # nothing is downloaded, so the new manifest need not support the architecture
        Mock Get-SupportedArchitecture { $null }
        Mock link_app {}
        $failed = @{}
        update_app 'foo' $false $false $false $false @{} $failed

        $failed.Count | Should-Be 0
        Should-Invoke -CommandName Invoke-ScoopDownload -Times 0

        # without a retained version the architecture has to be supported
        Remove-Item (Join-Path $script:retained 'scoop-manifest.json')
        $failed = @{}
        update_app 'foo' $false $false $false $false @{} $failed

        $failed['foo'] | Should-Be 'unsupported architecture'
    }

    It 'updates the app when its pre_uninstall hook stopped it' {
        $script:hookRan = $false
        Mock Invoke-HookScript { $script:hookRan = $true }
        Mock test_running_process { -not $script:hookRan }
        $failed = @{}

        update_app 'foo' $false $true $false $true @{} $failed

        Should-Invoke -CommandName install_version -Times 1
        $failed.Count | Should-Be 0
    }

    It 'does not remove the old version when the extraction fails' {
        Mock Invoke-Extraction { throw 'archive is broken' }
        $failed = @{}

        { update_app 'foo' $false $true $false $true @{} $failed } | Should-Throw '*archive is broken*'

        Should-Invoke -CommandName Invoke-Installer -Times 0
    }
}

Describe 'update_apps' -Tag 'Scoop' {
    It 'should keep updating the other apps when one of them is blocked' {
        Mock update_app { if ($app -eq 'foo') { $failed['foo'] = 'blocked: running process' } }
        Mock error {}
        Mock info {}
        $failed = @{}

        update_apps @(@('foo', $false), @('bar', $false)) $false $false $false @{} $failed

        Should-Invoke update_app -Times 2
        show_failed_apps $failed 'update' | Should-Be 1
    }

    It 'should keep updating the other apps when one of them aborts' {
        Mock update_app { if ($app -eq 'foo') { abort 'hook failed' } }
        Mock error {}
        $failed = @{}

        update_apps @(@('foo', $false), @('bar', $false)) $false $false $false @{} $failed

        $failed['foo'] | Should-Be 'hook failed'
        Should-Invoke update_app -Times 2
        show_failed_apps $failed 'update' | Should-Be 1
    }
}
Describe 'Invoke-HookScript' -Tag 'Scoop' {
    BeforeEach { Mock Write-Host {} }

    It 'should fail the hook instead of the whole run when it aborts' {
        $manifest = [PSCustomObject]@{ pre_install = 'abort "hook failed"' }

        { Invoke-HookScript -HookType 'pre_install' -Manifest $manifest -ProcessorArchitecture '64bit' } | Should-Throw '*hook failed*'
    }

    It 'should fail the hook instead of aborting the run on a stray <_>' -ForEach @('break', 'continue') {
        $manifest = [PSCustomObject]@{ pre_install = $_ }

        # Without the loop a stray jump escapes Should-Throw and the test passes silently.
        { foreach ($__ in @(1)) { Invoke-HookScript -HookType 'pre_install' -Manifest $manifest -ProcessorArchitecture '64bit' } } |
            Should-Throw "*Hook script 'pre_install' aborted*"
    }

    It 'should accept a <_> that only exits a loop in the hook' -ForEach @('break', 'continue') {
        $manifest = [PSCustomObject]@{ pre_install = "foreach (`$i in 1..2) { if (`$i -eq 1) { $_ } }" }

        Invoke-HookScript -HookType 'pre_install' -Manifest $manifest -ProcessorArchitecture '64bit'
    }
}
