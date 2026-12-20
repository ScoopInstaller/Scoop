BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\system.ps1"
    . "$PSScriptRoot\..\lib\shim.ps1"
    . "$PSScriptRoot\..\lib\manifest.ps1" # 'arch_specific', 'install_info'
    . "$PSScriptRoot\..\lib\versions.ps1" # 'Select-CurrentVersion'

    Mock shimdir { "$TestDrive\shims" }
    Mock Add-Path {}
    $working_dir = setup_working 'shim'
    $shimdir = shimdir
    ensure $shimdir
}

Describe 'Get-PEMachine' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        # pin the switch input and the install root, so the machine's config cannot decide the verdict
        $repo_root = Join-Path $PSScriptRoot '..'
        Mock get_config { $null } -ParameterFilter { $Name -eq 'SHIM' }
        Mock versiondir { $repo_root } -ParameterFilter { $app -eq 'scoop' -and $version -eq 'current' }
    }

    It 'returns machine type for a valid PE file' {
        $shim_path = Get-ShimTemplate
        $machine = Get-PEMachine $shim_path
        # Should be a known machine type (I386 (x86): 0x014c, amd64 (x64): 0x8664, arm64: 0xAA64)
        # https://learn.microsoft.com/en-us/windows/win32/sysinfo/image-file-machine-constants
        @(0x014c, 0x8664, 0xAA64) | Should-ContainCollection $machine
    }

    It 'returns 0 for a non-existent file' {
        Get-PEMachine 'C:\nonexistent\fake.exe' | Should-Be 0
    }

    It 'returns 0 for a non-PE file' {
        Get-PEMachine "$working_dir\shim-test.ps1" | Should-Be 0
    }
}

Describe 'Get-AppNameFromShim' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        Mock appsdir { $working_dir }
    }

    It 'returns empty string if file does not exist' {
        Get-AppNameFromShim 'non-existent-file' | Should-Be ''
    }

    It 'returns app name if file exists and is a shim to an app' {
        ensure "$working_dir/mockapp/current/"
        Write-Output '' | Out-File "$working_dir/mockapp/current/mockapp1.ps1"
        New-Shim "$working_dir/mockapp/current/mockapp1.ps1" $false 'shim-test1'
        $shim_path1 = "$shimdir\shim-test1.ps1"
        Get-AppNameFromShim "$shim_path1" | Should-Be 'mockapp'
        ensure "$working_dir/mockapp/1.0.0/"
        Write-Output '' | Out-File "$working_dir/mockapp/1.0.0/mockapp2.ps1"
        New-Shim "$working_dir/mockapp/1.0.0/mockapp2.ps1" $false 'shim-test2'
        $shim_path2 = "$shimdir\shim-test2.ps1"
        Get-AppNameFromShim "$shim_path2" | Should-Be 'mockapp'
    }

    It 'returns empty string if file exists but is not a shim' {
        Write-Output 'lorem ipsum' | Out-File -Encoding ascii "$working_dir/mock-shim.ps1"
        Get-AppNameFromShim "$working_dir/mock-shim.ps1" | Should-Be ''
    }

    It 'reads a shim file whose name contains a wildcard character' {
        # -Path would read br[a]cket.shim as a character class and miss the file
        $p = "$working_dir\br[a]cket.shim"
        [IO.File]::WriteAllText($p, "path = `"$working_dir\mockapp\current\mockapp.exe`"")

        Get-AppNameFromShim $p | Should-Be 'mockapp'
    }

    It 'reads the source app from the path field only' {
        ensure "$working_dir/mockapp/current/"
        ensure "$working_dir/otherapp/current/"
        $p = "$working_dir\multi-field.shim"
        $lines = @(
            "env:PATH = %PATH%;$working_dir\otherapp\current",
            "path = `"$working_dir\mockapp\current\mockapp.exe`""
        )
        [IO.File]::WriteAllText($p, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($false)))

        Get-AppNameFromShim $p | Should-Be 'mockapp'

        Remove-Item -LiteralPath $p -Force
        Remove-Item -LiteralPath "$working_dir\otherapp" -Recurse -Force
    }

    AfterAll {
        if (Test-Path -LiteralPath "$shimdir\shim-test1.shim") {
            Remove-Shim 'shim-test1' $shimdir
        }
        if (Test-Path -LiteralPath "$shimdir\shim-test2.shim") {
            Remove-Shim 'shim-test2' $shimdir
        }
        Remove-Item -Force -Recurse -ErrorAction SilentlyContinue "$working_dir/mockapp"
        Remove-Item -Force -ErrorAction SilentlyContinue "$working_dir/mock-shim.ps1"
    }
}

Describe 'Get-ShimTarget' -Tag 'Scoop', 'Windows' {
    It 'returns null for a shim file whose target is gone' {
        $broken = "$working_dir\broken.cmd"
        'echo hi' | Out-File $broken -Encoding ascii

        Get-ShimTarget $broken | Should-BeNull
    }

    It 'reads the target stored in a shim whose name contains a wildcard character' {
        $targetDir = Join-Path $TestDrive 'shim-target'
        $null = [IO.Directory]::CreateDirectory($targetDir)
        $targetFile = Join-Path $targetDir 'br[a]cket-target.exe'
        [IO.File]::WriteAllText($targetFile, '')
        $shimPath = Join-Path $targetDir 'br[a]cket.shim'
        [IO.File]::WriteAllText($shimPath, "path = $targetFile")

        Get-ShimTarget $shimPath | Should-Be $targetFile
    }

    It 'reads a target with non-ASCII characters from a shim file' {
        # the description is UTF-8, and Windows PowerShell 5.1 reads it as ANSI without the encoding
        $targetDir = Join-Path $TestDrive 'nonascii-target'
        $null = [IO.Directory]::CreateDirectory($targetDir)
        $target = Join-Path $targetDir ("br$([char]0x00E4)cket-target.exe")
        [IO.File]::WriteAllText($target, '')
        $shimPath = Join-Path $targetDir 'nonascii.shim'
        [IO.File]::WriteAllText($shimPath, "path = `"$target`"", [Text.UTF8Encoding]::new($false))

        Get-ShimTarget $shimPath | Should-Be $target
    }

    It 'reads the path from any line, taking the last and ignoring the key case' {
        $targetDir = Join-Path $TestDrive 'path-lines'
        $null = [IO.Directory]::CreateDirectory($targetDir)
        $target = Join-Path $targetDir 'target.exe'
        [IO.File]::WriteAllText($target, '')
        $shimPath = Join-Path $targetDir 'probe.shim'
        $lines = @(
            "env!:PATH = %PATH%;$targetDir",
            "path = `"$targetDir\gone.exe`"",
            "PATH = `"$target`""
        )
        [IO.File]::WriteAllText($shimPath, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($false)))

        Get-ShimTarget $shimPath | Should-Be $target
    }
}

Describe 'Read-ShimFile' -Tag 'Scoop' {
    It 'reads every field as written' {
        $shimPath = "$working_dir\all-fields.shim"
        $lines = @(
            '# comment',
            '; another',
            '// and another',
            '',
            'path = "C:\apps\foo\foo.exe"',
            'args = --one',
            'args = "--two three"',
            'cwd = D:\work',
            'runas = YES',
            'env:FOO = ""bar""',
            'BAR = baz',
            'env!:PATH = %PATH%;D:\bin',
            'env?:QUX = quux'
        )
        [IO.File]::WriteAllText($shimPath, ($lines -join "`n"), (New-Object Text.UTF8Encoding($true)))

        $shim = Read-ShimFile $shimPath

        $shim.Path | Should-Be '"C:\apps\foo\foo.exe"'
        $shim.Arguments | Should-BeCollection @('--one', '"--two three"')
        $shim.Cwd | Should-Be 'D:\work'
        $shim.Elevate | Should-BeTrue
        $shim.Env.Name | Should-BeCollection @('FOO', 'BAR', 'PATH', 'QUX')
        $shim.Env[0].Value | Should-Be '""bar""'
        $shim.Env.Prefix | Should-BeCollection @('env:', '', 'env!:', 'env?:')
        $shim.Env[2].Value | Should-Be '%PATH%;D:\bin'
        $shim.Diagnostics | Should-BeCollection -Count 0
    }

    It 'takes the last path and reports the shadowed one' {
        $shimPath = "$working_dir\shadowed.shim"
        $lines = @('path = "C:\gone.exe"', 'path = "C:\kept.exe"')
        [IO.File]::WriteAllText($shimPath, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($false)))

        $shim = Read-ShimFile $shimPath

        $shim.Path | Should-Be '"C:\kept.exe"'
        ($shim.Diagnostics | Where-Object Code -eq 'ShadowedPath').Line | Should-Be 1
    }

    It 'reports the lines it cannot use and keeps the rest' {
        $shimPath = "$working_dir\broken-fields.shim"
        $lines = @('= value', 'env: = value', 'path = /bin/app', 'runas = "true"')
        [IO.File]::WriteAllText($shimPath, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($false)))

        $shim = Read-ShimFile $shimPath

        $shim.Path | Should-Be '/bin/app'
        $shim.Elevate | Should-BeFalse
        $shim.Diagnostics.Code | Should-BeCollection @('MalformedLine', 'BareEnv', 'InvalidPath')
    }
}

Describe 'Get-ShimFeatures' -Tag 'Scoop', 'Windows' {
    It 'reads the version and features the body embeds' {
        $body = Get-ShimFeatures (Get-ShimTemplate)

        $body.Features | Should-ContainCollection 'env-force'
        $body.Version | Should-BeLikeString '0.*'
    }

    It 'leaves both empty for a file and a missing path that carry no resource' {
        $file = "$working_dir\plain.exe"
        [IO.File]::WriteAllText($file, 'not a PE')

        (Get-ShimFeatures $file).Version | Should-BeNull
        (Get-ShimFeatures $file).Features | Should-BeCollection -Count 0
        (Get-ShimFeatures "$working_dir\missing.exe").Features | Should-BeCollection -Count 0
    }
}

Describe 'Resolve-ShimValue' -Tag 'Scoop', 'Windows' {
    It 'expands only what the body advertises' {
        $env:SCOOP_SHIM_TEST_QUOTED = '"C:\tools"'
        try {
            Resolve-ShimValue '%SystemRoot%\x %~dp0y' 'C:\shim' @('expand', 'dp0') | Should-Be "$env:SystemRoot\x C:\shim\y"
            Resolve-ShimValue '%SystemRoot%\x %~DP0y' 'C:\shim' @('dp0') | Should-Be '%SystemRoot%\x C:\shim\y'
            Resolve-ShimValue '%SystemRoot%\x %~dp0y' 'C:\shim' @() | Should-Be '%SystemRoot%\x %~dp0y'
            Resolve-ShimValue '%SCOOP_SHIM_TEST_QUOTED%' 'C:\shim' @('expand') | Should-Be 'C:\tools'
        } finally {
            Remove-Item Env:\SCOOP_SHIM_TEST_QUOTED
        }
    }
}

Describe 'Get-ShimBodyHash' -Tag 'Scoop', 'Windows' {
    It 'ignores the GUI flip and refuses a file too short to be a PE' {
        $exe = "$working_dir\gui.exe"
        Copy-Item -LiteralPath (Get-ShimTemplate) $exe
        Set-PESubsystem $exe 2 | Out-Null
        $short = "$working_dir\truncated.exe"
        [IO.File]::WriteAllText($short, 'MZ')

        Get-ShimBodyHash $exe | Should-Be (Get-ShimBodyHash (Get-ShimTemplate))
        Get-ShimBodyHash $short | Should-BeNull

        Remove-Item -LiteralPath $exe, $short -Force
    }
}

Describe 'New-Shim' -Tag 'Scoop', 'Windows' {
    It "links a file onto the user's path" {
        New-Shim "$working_dir\shim-test.ps1" $false 'shim-test'

        Should-Invoke -CommandName Add-Path -Times 1 -ParameterFilter { $Path -contains $shimdir }
        Test-Path -LiteralPath "$shimdir\shim-test.ps1" | Should-BeTrue
        Test-Path -LiteralPath "$shimdir\shim-test.cmd" | Should-BeTrue
        & "$shimdir\shim-test.ps1" | Should-Be 'Hello, world!'
    }

    It 'shims a file with quote in path' {
        New-Shim "$working_dir\user with 'quote\shim-test.ps1" $false 'shim-test'

        & "$shimdir\shim-test.ps1" | Should-Be 'Hello, world!'
    }

    It 'handles a shim name containing a wildcard character without raising an error' {
        $shimPath = "$shimdir\br[acket.shim"
        [IO.File]::WriteAllText($shimPath, '')

        $Error.Clear()
        Rename-ShimOnConflict $shimPath "$working_dir\shim-test.ps1"
        $Error.Count | Should-Be 0

        Remove-Item -LiteralPath $shimPath -Force
    }

    It 'names the target it could not find' {
        { New-Shim "$working_dir\no-such.ps1" $false 'x' } | Should-Throw "*Can't shim 'no-such.ps1'*"
    }

    It 'writes each argument line separately' {
        New-Shim "$env:SystemRoot\System32\notepad.exe" $false 'args-test' @('"one', 'two"')

        @(Get-Content "$shimdir\args-test.shim") | Should-BeCollection @("path = `"$env:SystemRoot\System32\notepad.exe`"", 'args = "one', 'args = two"')

        Remove-Shim 'args-test' $shimdir
    }

    It 'marks a shim for a GUI target, so it does not open a console window' {
        New-Shim "$env:SystemRoot\System32\notepad.exe" $false 'shim-test'
        Get-PESubsystem "$shimdir\shim-test.exe" | Should-Be 2
    }

    AfterEach {
        Remove-Shim 'shim-test' $shimdir
    }
}

# cmd.exe reads a .cmd body in the console OEM code page, so the absolute path of an install under a
# non-ASCII profile arrives as mojibake. %~dp0 is expanded by cmd.exe itself, so the executed lines
# stay ASCII when the non-ASCII part is above both the shim directory and the target.
Describe 'New-Shim writing a .cmd body for a non-ASCII install path' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $profiled = Join-Path $TestDrive ("Vin$([char]0x00ED)cius\scoop")
        $nonAsciiShims = Join-Path $profiled 'shims'
        $nonAsciiBin = Join-Path $profiled 'apps\probe\current\bin'
        $null = [IO.Directory]::CreateDirectory($nonAsciiShims)
        $null = [IO.Directory]::CreateDirectory($nonAsciiBin)
        Mock shimdir { $nonAsciiShims }

        # the first line is the '@rem' description every shim read-back relies on, not a command
        $bodyLines = { param($Path) @(Get-Content -LiteralPath $Path -Encoding UTF8 | Select-Object -Skip 1) }
        $nonAsciiLines = { param($Lines) @($Lines | Where-Object { $_ -match '[^\x00-\x7F]' }) }
    }

    It 'reaches the target through %~dp0 so the executed lines stay ASCII' {
        $target = Join-Path $nonAsciiBin 'probe.ps1'
        [IO.File]::WriteAllText($target, 'exit 0')
        New-Shim $target $false 'nonascii-ps1'

        $body = & $bodyLines "$nonAsciiShims\nonascii-ps1.cmd"

        & $nonAsciiLines $body | Should-BeCollection -Count 0
        $body -join "`n" | Should-BeLikeString '*%~dp0..\apps\probe\current\bin\probe.ps1*'
    }

    It 'keeps the absolute path in the comment the shim is read back from' {
        $target = Join-Path $nonAsciiBin 'probe.ps1'
        [IO.File]::WriteAllText($target, 'exit 0')
        New-Shim $target $false 'nonascii-read'

        (Get-Content -LiteralPath "$nonAsciiShims\nonascii-read.cmd" -Encoding UTF8)[0] | Should-Be "@rem $target"
        Get-ShimTarget "$nonAsciiShims\nonascii-read.cmd" | Should-Be $target
    }

    It 'writes the same ASCII body for a batch target, which is the MSYS2 shim' {
        $target = Join-Path $nonAsciiBin 'probe.cmd'
        [IO.File]::WriteAllText($target, '@exit /b 0')
        New-Shim $target $false 'nonascii-bat'

        $body = & $bodyLines "$nonAsciiShims\nonascii-bat.cmd"

        & $nonAsciiLines $body | Should-BeCollection -Count 0
        $body -join "`n" | Should-BeLikeString '*"%~dp0..\apps\probe\current\bin\probe.cmd"*'
    }

    It 'changes into the target directory through %~dp0 for a jar target' {
        $target = Join-Path $nonAsciiBin 'probe.jar'
        [IO.File]::WriteAllText($target, 'not a real archive')
        New-Shim $target $false 'nonascii-jar'

        $body = & $bodyLines "$nonAsciiShims\nonascii-jar.cmd"

        & $nonAsciiLines $body | Should-BeCollection -Count 0
        $body | Should-ContainCollection '@pushd %~dp0..\apps\probe\current\bin'
    }

    It 'leaves the absolute path alone when the install path is ASCII' {
        $target = Join-Path $working_dir 'shim-test.ps1'
        New-Shim $target $false 'ascii-path'

        $body = & $bodyLines "$nonAsciiShims\ascii-path.cmd"

        $body -join "`n" | Should-BeLikeString "*`"$target`"*"
        $body -join "`n" | Should-NotBeLikeString '*%~dp0*'
    }

    It 'keeps the absolute path when the non-ASCII part is below the shim directory' {
        $nested = Join-Path $nonAsciiShims ([string][char]0x5DE5 + [char]0x5177)
        $null = [IO.Directory]::CreateDirectory($nested)
        $target = Join-Path $nested 'probe.ps1'
        [IO.File]::WriteAllText($target, 'exit 0')
        New-Shim $target $false 'nested-path'

        $body = & $bodyLines "$nonAsciiShims\nested-path.cmd"

        $body -join "`n" | Should-BeLikeString "*`"$target`"*"
    }

    It 'doubles a literal percent so cmd.exe does not expand it' {
        $percentBin = Join-Path $profiled 'apps\100%done\current\bin'
        $null = [IO.Directory]::CreateDirectory($percentBin)
        $target = Join-Path $percentBin 'probe.cmd'
        [IO.File]::WriteAllText($target, '@exit /b 0')
        New-Shim $target $false 'percent-path'

        $body = & $bodyLines "$nonAsciiShims\percent-path.cmd"

        & $nonAsciiLines $body | Should-BeCollection -Count 0
        $body -join "`n" | Should-BeLikeString '*apps\100%%done\current\bin\probe.cmd*'
    }

    It 'reaches a python target through %~dp0' {
        $target = Join-Path $nonAsciiBin 'probe.py'
        [IO.File]::WriteAllText($target, 'pass')
        New-Shim $target $false 'nonascii-py'

        $body = & $bodyLines "$nonAsciiShims\nonascii-py.cmd"

        & $nonAsciiLines $body | Should-BeCollection -Count 0
        $body -join "`n" | Should-BeLikeString '*@python "%~dp0..\apps\probe\current\bin\probe.py"*'
    }

    It 'reaches a target with no known extension through %~dp0, for wslpath and cygpath' {
        $target = Join-Path $nonAsciiBin 'probe.sh'
        [IO.File]::WriteAllText($target, '#!/bin/sh')
        New-Shim $target $false 'nonascii-sh'

        $body = & $bodyLines "$nonAsciiShims\nonascii-sh.cmd"

        & $nonAsciiLines $body | Should-BeCollection -Count 0
        $body -join "`n" | Should-BeLikeString "*wslpath -u '%~dp0..\apps\probe\current\bin\probe.sh'*"
        $body -join "`n" | Should-BeLikeString "*cygpath -u '%~dp0..\apps\probe\current\bin\probe.sh'*"
    }

    It 'runs the target through cmd.exe on a code page that cannot spell the path' {
        # the body text can be right while cmd.exe still fails, so run one
        $target = Join-Path $nonAsciiBin 'echo-args.ps1'
        # ASCII source that records its arguments next to itself, so the harness never has to
        # spell the non-ASCII path in a file PowerShell 5.1 would read as ANSI
        [IO.File]::WriteAllText($target, "Set-Content -LiteralPath (Join-Path `$PSScriptRoot 'argv.txt') -Value (`$args -join '|')`nexit 3`n")
        New-Shim $target $false 'exec-probe'
        $record = Join-Path $nonAsciiBin 'argv.txt'
        $shim = "$nonAsciiShims\exec-probe.cmd"

        # 437 represents neither the accented nor the CJK name, so the old body cannot pass here
        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = "$env:SystemRoot\System32\cmd.exe"
        $start.Arguments = "/d /c chcp 437>nul & call `"$shim`" one `"two three`""
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $process = [Diagnostics.Process]::Start($start)
        $process.WaitForExit()

        $process.ExitCode | Should-Be 3
        (Get-Content -LiteralPath $record -Raw).Trim() | Should-Be 'one|two three'
    }

    AfterEach {
        'nonascii-ps1', 'nonascii-read', 'nonascii-bat', 'nonascii-jar', 'ascii-path', 'nested-path', 'percent-path', 'nonascii-py', 'nonascii-sh', 'exec-probe' |
            ForEach-Object { Remove-Shim $_ $nonAsciiShims }
    }
}

Describe 'Get-ShimTemplate' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        Mock warn {}
        Mock get_config { $false } -ParameterFilter { $Name -eq 'NO_JUNCTION' }
    }

    BeforeEach {
        Mock get_config { $null } -ParameterFilter { $Name -eq 'SHIM' }
    }

    It 'returns the template matching the machine architecture' {
        $arch = switch (Get-SystemArchitecture) {
            'arm64' { 'arm64' }
            '64bit' { 'x64' }
            '32bit' { 'x86' }
        }
        Get-ShimTemplate | Should-BeLikeString "*\supporting\shims\$arch\shim.exe"
    }

    It 'bundles a template for every architecture' {
        'x64', 'x86', 'arm64' | ForEach-Object {
            Test-Path -LiteralPath (Join-Path $PSScriptRoot "..\supporting\shims\$_\shim.exe") | Should-Be $true
        }
    }

    It 'warns when the source is not the bundled shim' {
        Mock get_config { 'cs' } -ParameterFilter { $Name -eq 'SHIM' }
        Get-ShimTemplate | Should-BeLikeString '*\supporting\shims\*\shim.exe'
        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*'cs' is not installed*" }
    }

    It 'takes the template from an installed shim package' {
        $pkgdir = Join-Path $TestDrive 'shim-pkg'
        New-Item -ItemType Directory -Force -Path (Join-Path $pkgdir 'current') | Out-Null
        Copy-Item -LiteralPath (Get-ShimTemplate) -Destination (Join-Path $pkgdir 'current\shim.exe')
        Mock currentdir { Join-Path $pkgdir 'current' }

        Get-ShimTemplate 'shim-pkg' | Should-Be (Join-Path $pkgdir 'current\shim.exe')
        Should-Invoke -CommandName warn -Times 0
    }

    It 'ignores a package template built for another architecture' {
        $arch = switch (Get-SystemArchitecture) {
            'arm64' { 'arm64' }
            '64bit' { 'x64' }
            '32bit' { 'x86' }
        }
        $other = 'x64', 'x86', 'arm64' | Where-Object { $_ -ne $arch } | Select-Object -First 1
        $pkgdir = Join-Path $TestDrive 'shim-pkg-other'
        New-Item -ItemType Directory -Force -Path (Join-Path $pkgdir 'current') | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\supporting\shims\$other\shim.exe") -Destination (Join-Path $pkgdir 'current\shim.exe')
        Mock currentdir { Join-Path $pkgdir 'current' }

        $bundled = Get-ShimTemplate
        Get-ShimTemplate 'shim-pkg-other' | Should-Be $bundled
        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*'shim-pkg-other' provides a shim for another architecture*" }
    }
}

Describe 'Update-ShimInstance' -Tag 'Scoop', 'Windows' {
    BeforeEach {
        Mock get_config { $null } -ParameterFilter { $Name -eq 'SHIM' }
        New-Shim "$env:SystemRoot\System32\cmd.exe" $false 'shim-test'
    }

    It 'replaces only the exe of the shims it was given' {
        Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null
        (Get-FileHash -LiteralPath "$shimdir\shim-test.exe").Hash | Should-Be (Get-FileHash -LiteralPath (Get-ShimTemplate)).Hash

        'clobbered' | Out-File "$shimdir\shim-test.exe"
        Update-ShimInstance -Instance 'not-installed' -Global $false 6>$null
        Get-Content -LiteralPath "$shimdir\shim-test.exe" -Raw | Should-BeLikeString '*clobbered*'
    }

    It 'keeps the GUI flag when the target is gone' {
        Copy-Item -LiteralPath "$env:SystemRoot\System32\notepad.exe" "$working_dir\gui-target.exe"
        New-Shim "$working_dir\gui-target.exe" $false 'shim-test'
        Get-PESubsystem "$shimdir\shim-test.exe" | Should-Be 2

        Remove-Item -LiteralPath "$working_dir\gui-target.exe"

        Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null
        Get-PESubsystem "$shimdir\shim-test.exe" | Should-Be 2
    }

    It 'names the app whose lines a body without env support would lose' {
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.4.0'; Features = @('expand', 'dp0') } }
        Mock appsdir { $working_dir }
        Mock warn {}
        $content = "path = `"$working_dir\stale-app\stale-app.exe`"`r`nenv?:SCOOP_STALE = x`r`nAPP_BARE = C:\app`r`n"
        [IO.File]::WriteAllText("$shimdir\shim-test.shim", $content)

        Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null

        # the description stays as it is: the reset writes the variable, not this
        Get-Content -LiteralPath "$shimdir\shim-test.shim" -Raw | Should-Be $content
        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*'stale-app'*reset*" }

        # a body with every feature has nothing to report
        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand', 'dp0') } }
        Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null

        Should-Invoke -CommandName warn -Times 1

        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.6.1'; Features = @('env', 'env-force', 'expand') } }
        [IO.File]::WriteAllText("$shimdir\shim-test.shim", "path = `"$working_dir\stale-app\stale-app.exe`"`r`nenv?:SCOOP_DP0 = %~dp0data`r`n")
        Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null

        Should-Invoke -CommandName warn -Times 1 -ParameterFilter { $msg -like "*'%~dp0'*'stale-app'*" -and $msg -like "*'dp0'*`$dir*" -and $msg -notlike '*reset*' }
    }

    It 'migrates the Sysnative target of a saved shim' {
        $saved = "$shimdir\shim-test.shim.old-app"
        [IO.File]::WriteAllText($saved, "$env:SystemRoot\Sysnative\cmd.exe`r`n", (New-Object Text.UTF8Encoding($false)))
        $stamp = (Get-Date '2020-01-02 03:04:05').ToUniversalTime()
        [IO.File]::SetLastWriteTimeUtc($saved, $stamp)
        try {
            Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null
            (Get-Content -LiteralPath $saved -Encoding UTF8) | Select-Object -First 1 | Should-Be "$env:SystemRoot\System32\cmd.exe"
            (Get-Item -LiteralPath $saved).LastWriteTimeUtc | Should-Be $stamp
        } finally {
            Remove-Item -LiteralPath $saved -Force -ErrorAction SilentlyContinue
        }
    }

    It 'replaces a shim whose process is still running' {
        New-Shim "$env:SystemRoot\System32\ping.exe" $false 'shim-test'
        $process = Start-Process -FilePath "$shimdir\shim-test.exe" -ArgumentList '-n', '60', '127.0.0.1' -PassThru -NoNewWindow -RedirectStandardOutput "$TestDrive\ping.out"
        try {
            Start-Sleep -Milliseconds 500
            $process.HasExited | Should-BeFalse

            Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null

            Test-Path -LiteralPath "$shimdir\shim-test.exe" | Should-BeTrue
            @(Get-ChildItem -LiteralPath $shimdir -Filter 'shim-test.exe.*.oldshim') | Should-BeCollection -Count 1
        } finally {
            if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
        }

        Update-ShimInstance -Instance 'shim-test' -Global $false 6>$null
        @(Get-ChildItem -LiteralPath $shimdir -Filter 'shim-test.exe.*.oldshim') | Should-BeCollection -Count 0
    }

    AfterEach {
        Remove-Shim 'shim-test' $shimdir
    }
}

Describe 'Get-ShimDefinition' -Tag 'Scoop' {
    It 'should use strings correctly' {
        $target, $name, $shimArgs = Get-ShimDefinition 'command.exe'
        $target | Should-Be 'command.exe'
        $name | Should-Be 'command'
        $shimArgs | Should-BeNull
    }

    It 'should expand the array correctly' {
        $target, $name, $shimArgs = Get-ShimDefinition @('foo.exe', 'bar')
        $target | Should-Be 'foo.exe'
        $name | Should-Be 'bar'
        $shimArgs | Should-BeNull

        $target, $name, $shimArgs = Get-ShimDefinition @('foo.exe', 'bar', '--test')
        $target | Should-Be 'foo.exe'
        $name | Should-Be 'bar'
        $shimArgs | Should-Be '--test'
    }
}

Describe 'shim names with wildcard characters' -Tag 'Scoop', 'Windows' {
    It 'removes a shim literally without touching a wildcard look-alike' {
        $shimdir = Join-Path $TestDrive 'shims'
        $null = [IO.Directory]::CreateDirectory($shimdir)
        [IO.File]::WriteAllText("$shimdir\br[a]cket.shim", '')
        [IO.File]::WriteAllText("$shimdir\bracket.shim", '')

        Remove-Shim 'br[a]cket' $shimdir

        Test-Path -LiteralPath "$shimdir\br[a]cket.shim" | Should-BeFalse
        Test-Path -LiteralPath "$shimdir\bracket.shim" | Should-BeTrue
    }

    It 'aborts with a friendly message when the shim target is not on PATH' {
        Mock New-Shim {}

        $dir = Join-Path $TestDrive 'missing'
        $null = [IO.Directory]::CreateDirectory($dir)

        # A caller with $ErrorActionPreference = 'Stop' must still reach the abort below, not a raw Get-Command error.
        { $ErrorActionPreference = 'Stop'; New-ShimFromManifest @{ bin = 'scoop-nonexistent-command' } $dir $false $null } |
            Should-Throw "*Can't shim 'scoop-nonexistent-command': File doesn't exist.*"
    }

    It 'resolves a bin target from $original_dir when it is not under $dir or on PATH' {
        Mock New-Shim {}

        $dir = Join-Path $TestDrive 'linked-install'
        $originalDir = Join-Path $TestDrive 'original-install'
        $null = [IO.Directory]::CreateDirectory($dir)
        $null = [IO.Directory]::CreateDirectory($originalDir)
        [IO.File]::WriteAllText("$originalDir\scoop-bare-target.exe", '')

        # New-ShimFromManifest reads $original_dir from the caller's scope, as create_startmenu_shortcuts does.
        & {
            $original_dir = $originalDir
            New-ShimFromManifest @{ bin = 'scoop-bare-target.exe' } $dir $false $null
        }

        Should-Invoke -CommandName New-Shim -Times 1 -ParameterFilter { $Path -eq "$originalDir\scoop-bare-target.exe" }
    }

    It 'narrows the PATH lookup to applications and external scripts' {
        Mock New-Shim {}
        $seen = @{}
        Mock Get-CommandLiteral {
            $seen.CommandType = $CommandType
            [pscustomobject] @{ Source = "$TestDrive\bin-target.ps1" }
        }

        $dir = Join-Path $TestDrive 'narrowed-path'
        $null = [IO.Directory]::CreateDirectory($dir)

        New-ShimFromManifest @{ bin = 'bin-target.ps1' } $dir $false $null

        $types = "$($seen.CommandType)"
        ($types -match 'Application') | Should-BeTrue
        ($types -match 'ExternalScript') | Should-BeTrue
        Should-Invoke -CommandName New-Shim -Times 1 -ParameterFilter { $Path -eq "$TestDrive\bin-target.ps1" }
    }

    It 'picks one path when the bin name resolves to several commands' {
        $seen = @{}
        Mock New-Shim { $seen.Path = $Path }

        $pathDir = Join-Path $TestDrive 'multi-command'
        $null = [IO.Directory]::CreateDirectory($pathDir)
        'scoop-multi-target.ps1', 'scoop-multi-target.cmd', 'scoop-multi-target.exe' | ForEach-Object {
            [IO.File]::WriteAllText("$pathDir\$_", '')
        }

        $oldPath = $env:PATH
        $env:PATH = "$pathDir;$env:PATH"
        try {
            # develop's expression against the same PATH, to prove the narrowed lookup picks the same command
            $expected = (Get-Command 'scoop-multi-target').Source

            $dir = Join-Path $TestDrive 'multi-command-install'
            $null = [IO.Directory]::CreateDirectory($dir)
            New-ShimFromManifest @{ bin = 'scoop-multi-target' } $dir $false $null

            $seen.Path -is [string] | Should-BeTrue
            $seen.Path | Should-Be $expected
            Should-Invoke -CommandName New-Shim -Times 1
        } finally {
            $env:PATH = $oldPath
        }
    }

    It 'resolves a bin target with wildcard characters from PATH to the literal file' {
        Mock New-Shim {}

        $pathDir = Join-Path $TestDrive 'literal-path'
        $null = [IO.Directory]::CreateDirectory($pathDir)
        'br[a]cket.exe', 'bracket.exe' | ForEach-Object { [IO.File]::WriteAllText("$pathDir\$_", '') }

        $oldPath = $env:PATH
        $env:PATH = "$pathDir;$env:PATH"
        try {
            $dir = Join-Path $TestDrive 'literal-path-install'
            $null = [IO.Directory]::CreateDirectory($dir)
            New-ShimFromManifest @{ bin = 'br[a]cket.exe' } $dir $false $null
        } finally {
            $env:PATH = $oldPath
        }

        Should-Invoke -CommandName New-Shim -Times 1 -ParameterFilter { $Path -eq "$pathDir\br[a]cket.exe" }
    }
}

Describe 'New-ShimFromManifest' -Tag 'Scoop', 'Windows' {
    It 'shims a target whose name contains a wildcard character' {
        [IO.File]::WriteAllText("$working_dir\br[a]cket.exe", 'not a real binary')
        New-ShimFromManifest @{ bin = @('br[a]cket.exe') } $working_dir $false '64bit'
        Test-Path -LiteralPath "$shimdir\br[a]cket.exe" | Should-Be $true
    }

    It 'writes the env lines the body can read, in declaration order' {
        [IO.File]::WriteAllText("$working_dir\env-host.exe", 'not a real binary')
        $manifest = @{
            bin     = @('env-host.exe')
            env_set = [pscustomobject]@{ 'env?:A_FIRST' = '1'; 'env!:B_SECOND' = '2'; 'SCOOP_PLAIN' = 'x' }
        }

        New-ShimFromManifest $manifest $working_dir $false '64bit'

        # sorting these keys puts 'env!:' before 'env?:', so this fails if the lines follow a sort
        @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @(
            "path = `"$working_dir\env-host.exe`"",
            'env?:A_FIRST = 1',
            'env!:B_SECOND = 2'
        )

        Mock Get-ShimFeatures { [pscustomobject]@{ Version = '0.4.0'; Features = @('expand', 'dp0') } }
        New-ShimFromManifest $manifest $working_dir $false '64bit'

        @(Get-Content -LiteralPath "$shimdir\env-host.shim" -Encoding UTF8) | Should-BeCollection @("path = `"$working_dir\env-host.exe`"")
    }

    AfterEach {
        Remove-Shim 'br[a]cket' $shimdir
    }
}

Describe 'Remove-Shim' -Tag 'Scoop', 'Windows' {
    It 'removes every file of the shim' {
        New-Shim "$working_dir\shim-test.ps1" $false 'shim-test'

        Remove-Shim 'shim-test' $shimdir

        Test-Path -LiteralPath "$shimdir\shim-test.shim" | Should-BeFalse
        Test-Path -LiteralPath "$shimdir\shim-test.exe" | Should-BeFalse
        Test-Path -LiteralPath "$shimdir\shim-test.ps1" | Should-BeFalse
        Test-Path -LiteralPath "$shimdir\shim-test.cmd" | Should-BeFalse
    }

    It 'does not report an exe it never had' {
        # a shim set without an exe is what a mixed-arch manifest or an interrupted uninstall leaves
        $dir = "$working_dir\no-exe"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        'x' | Out-File "$dir\gone" -NoNewline
        'x' | Out-File "$dir\gone.shim" -NoNewline

        $removed = Remove-Shim 'gone' $dir 'gone'

        [bool]($removed -match 'gone\.exe') | Should-BeFalse
        Get-ChildItem $dir | Should-BeCollection -Count 0
    }

    It 'brings back the version it took over' {
        # two apps shim the same name; Rename-ShimOnConflict kept the first one as a backup
        $dir = "$working_dir\alt"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        'second' | Out-File "$dir\dupe.shim" -NoNewline
        'second' | Out-File "$dir\dupe.cmd" -NoNewline
        'second' | Out-File "$dir\dupe" -NoNewline
        'second' | Out-File "$dir\dupe.ps1" -NoNewline
        'first' | Out-File "$dir\dupe.shim.first" -NoNewline
        'first' | Out-File "$dir\dupe.cmd.first" -NoNewline
        'plain-first' | Out-File "$dir\dupe.first" -NoNewline
        'script-first' | Out-File "$dir\dupe.ps1.first" -NoNewline
        # the newest backup belongs to a wrapper, so no other wrapper may take it over
        [IO.File]::SetLastWriteTimeUtc("$dir\dupe.ps1.first", (Get-Date).ToUniversalTime())

        Remove-Shim 'dupe' $dir | Out-Null

        # the exe is not per-app, so it is left alone; every wrapper gets its own backup back
        [IO.File]::ReadAllText("$dir\dupe.shim") | Should-Be 'first'
        [IO.File]::ReadAllText("$dir\dupe.cmd") | Should-Be 'first'
        [IO.File]::ReadAllText("$dir\dupe") | Should-Be 'plain-first'
        [IO.File]::ReadAllText("$dir\dupe.ps1") | Should-Be 'script-first'
    }

    It 'brings back the version it took over from an app name with dots' {
        # the backup keeps the whole app name, so the match must not stop at the last dot
        $dir = "$working_dir\dotted"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        'second' | Out-File "$dir\dupe.shim" -NoNewline
        'first' | Out-File "$dir\dupe.shim.foo.bar" -NoNewline
        'x' | Out-File "$dir\dupe.exe" -NoNewline

        Remove-Shim 'dupe' $dir | Out-Null

        [IO.File]::ReadAllText("$dir\dupe.shim") | Should-Be 'first'
        Test-Path -LiteralPath "$dir\dupe.exe" | Should-Be $true
    }

    It 'does not mistake the exe for a saved alternative' {
        # the exe has no app of its own, so it is a copy to remove, not a version to restore
        $dir = "$working_dir\no-alt"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        'x' | Out-File "$dir\dupe.shim" -NoNewline
        'x' | Out-File "$dir\dupe.exe" -NoNewline

        Remove-Shim 'dupe' $dir | Out-Null

        Get-ChildItem $dir | Should-BeCollection -Count 0
    }
}


# a scenario, not a function: New-Shim writes the path and Get-ShimTarget reads it back
Describe 'shim target paths' -Tag 'Scoop', 'Windows' {
    It 'stores System32 as it was named' {
        $target = "$env:SystemRoot\System32\notepad.exe"

        New-Shim $target $false 'sysdir-test'

        (Get-Content "$shimdir\sysdir-test.shim" | Select-Object -First 1) |
            Should-BeLikeString "*$env:SystemRoot\System32\notepad.exe*"
    }

    It 'stores SysWOW64 as it was named, so naming it selects the 32-bit program' {
        $target = Join-Path $env:SystemRoot 'SysWOW64\notepad.exe'
        if (-not (Test-Path $target)) {
            Set-ItResult -Skipped -Because 'SysWOW64 notepad not present'
        }

        New-Shim $target $false 'wow64-test'

        (Get-Content "$shimdir\wow64-test.shim" | Select-Object -First 1) |
            Should-BeLikeString "*$env:SystemRoot\SysWOW64\notepad.exe*"
    }

    AfterEach {
        Remove-Shim 'sysdir-test' $shimdir
        Remove-Shim 'wow64-test' $shimdir
    }
}

Describe 'Get-ShimInfo' -Tag 'Scoop', 'Windows' {
    It 'marks a shim hidden when nothing resolves its name' {
        # the command is gone when an app was uninstalled without its shim; that must not throw
        $shimPath = "$working_dir\gone.shim"
        # utf8NoBOM is PowerShell 6+, and CI runs 5.1 too
        [IO.File]::WriteAllText($shimPath, 'path = "C:\nonexistent\gone.exe"')

        (Get-ShimInfo $shimPath).IsHidden | Should-BeTrue
    }

    It 'lists the alternatives of a shim whose app name has dots' {
        $shimPath = "$working_dir\dupe.shim"
        [IO.File]::WriteAllText($shimPath, 'path = "C:\nonexistent\dupe.exe"')
        [IO.File]::WriteAllText("$working_dir\dupe.shim.foo.bar", 'path = "C:\nonexistent\dupe.exe"')

        (Get-ShimInfo $shimPath).Alternatives | Should-Be 'External bar'
    }

    It 'adds the body capability and the resolved values when detailed' {
        $exe = "$working_dir\detailed.exe"
        Copy-Item -LiteralPath (Get-ShimTemplate) $exe
        $shimPath = "$working_dir\detailed.shim"
        $lines = @(
            'path = tools\app.exe',
            'args = "%TEMP%" "%~dp0x"',
            'cwd = %~dp0work',
            'env!:FOO = %~dp0bin',
            'env:BAR = ""bar""'
        )
        [IO.File]::WriteAllText($shimPath, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($false)))

        $info = Get-ShimInfo $shimPath -Detailed

        $info.Features | Should-BeLikeString '*env-force*'
        $info.Target | Should-Be 'tools\app.exe'
        $info.Args | Should-Be "`"%TEMP%`" `"$working_dir\tools\x`""
        $info.Cwd | Should-Be "$working_dir\tools\work"
        $info.Env | Should-Be "env!:FOO = $working_dir\tools\bin`nenv:BAR = `"bar`""

        Remove-Item -LiteralPath $exe, $shimPath -Force
    }

    It 'exposes only the shell fields of a .ps1 shim' {
        $shimPath = "$working_dir\legacy.ps1"
        [IO.File]::WriteAllText($shimPath, "`$path = 'C:\nonexistent\legacy.exe'")

        $info = Get-ShimInfo $shimPath

        $info.Type | Should-Be 'ExternalScript'
        $info.Target | Should-BeNull
        $info.Env | Should-BeNull
    }
}
