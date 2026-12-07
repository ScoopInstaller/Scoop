BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\manifest.ps1" # 'arch_specific'
    . "$PSScriptRoot\..\lib\shortcuts.ps1"
}

Describe 'shortcuts' -Tag 'Scoop' {
    # Every test starts with an empty start menu folder and an app directory holding a target and an icon.
    BeforeEach {
        $startmenu = Join-Path $TestDrive ([guid]::NewGuid())
        $appdir = Join-Path $TestDrive ([guid]::NewGuid())
        $null = New-Item -ItemType Directory -Path $startmenu, $appdir
        $target = Join-Path $appdir 'app.exe'
        $icon = Join-Path $appdir 'app.ico'
        [IO.File]::WriteAllText($target, '')
        [IO.File]::WriteAllText($icon, '')
        Mock shortcut_folder { $startmenu }
        Mock Write-Host {}
    }

    Context 'create_startmenu_shortcuts' {
        It 'should stop at a shortcut whose target is missing' {
            $manifest = [PSCustomObject]@{ shortcuts = @(, @('missing.exe', 'Missing')) }

            { create_startmenu_shortcuts $manifest $appdir $false '64bit' } |
                Should-Throw -ExceptionMessage "*'Missing'*missing.exe*"
        }
    }

    Context 'startmenu_shortcut' {
        It 'should fail when the target is missing' {
            { startmenu_shortcut (Join-Path $appdir 'missing.exe') 'App' '' $null $false } |
                Should-Throw -ExceptionMessage "*couldn't find*missing.exe*"
            @(Get-ChildItem -LiteralPath $startmenu).Count | Should-Be 0
        }

        It 'should fail when the icon is missing' {
            { startmenu_shortcut $target 'App' '' (Join-Path $appdir 'missing.ico') $false } |
                Should-Throw -ExceptionMessage "*couldn't find icon*missing.ico*"
            @(Get-ChildItem -LiteralPath $startmenu).Count | Should-Be 0
        }
    }

    Context 'rm_startmenu_shortcuts' {
        It 'should remove a shortcut that exists' {
            $shortcut = Join-Path $startmenu 'App.lnk'
            [IO.File]::WriteAllText($shortcut, '')
            $manifest = [PSCustomObject]@{ shortcuts = @(, @('app.exe', 'App')) }

            rm_startmenu_shortcuts $manifest $false '64bit'

            Test-Path -LiteralPath $shortcut | Should-BeFalse
            Should-Invoke Write-Host -Times 1 -ParameterFilter { $Object -like 'Removing shortcut*App.lnk' }
        }

        It 'should remove a shortcut whose name has wildcard characters' {
            $shortcut = Join-Path $startmenu 'App [1].lnk'
            [IO.File]::WriteAllText($shortcut, '')
            $manifest = [PSCustomObject]@{ shortcuts = @(, @('app.exe', 'App [1]')) }

            rm_startmenu_shortcuts $manifest $false '64bit'

            Test-Path -LiteralPath $shortcut | Should-BeFalse
        }
    }
}
