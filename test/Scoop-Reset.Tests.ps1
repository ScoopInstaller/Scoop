BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\system.ps1"
    . "$PSScriptRoot\..\lib\manifest.ps1"
    . "$PSScriptRoot\..\lib\versions.ps1"
    . "$PSScriptRoot\..\lib\install.ps1"
    $resetScript = "$PSScriptRoot\..\libexec\scoop-reset.ps1"
}

Describe 'scoop reset' -Tag 'Scoop' {
    BeforeEach {
        New-Item -ItemType Directory "$TestDrive/apps/foo/1.0", "$TestDrive/apps/bar/1.0" -Force | Out-Null
        Mock installed { $Global -ne $true }
        Mock Select-CurrentVersion { '1.0' }
        # the manifest names its app, so the calls are told apart without comparing paths
        Mock installed_manifest { [PSCustomObject]@{ version = '1.0'; description = $app } }
        Mock versiondir { "$TestDrive/apps/$app/$version" }
        Mock persistdir { "$TestDrive/persist/$app" }
        Mock block_running_app { $false }
        Mock install_info { @{ architecture = '64bit' } }
        Mock link_current { $versiondir }
        Mock env_rm_path {}
        Mock env_rm {}
        Mock env_set {}
        Mock env_add_path {}
    }

    It 'restores the environment settings of a failed app and continues with the others' {
        Mock link_app { if ($manifest.description -eq 'foo') { throw "Can't create shortcut for 'Foo'" } }

        & $resetScript foo bar 6>&1 | Out-Null

        $LASTEXITCODE | Should-Be 1
        Should-Invoke env_set -Times 1 -ParameterFilter { $manifest.description -eq 'foo' }
        Should-Invoke env_add_path -Times 1 -ParameterFilter { $manifest.description -eq 'foo' }
        Should-Invoke link_app -Times 1 -ParameterFilter { $manifest.description -eq 'bar' }
    }
}
