BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\system.ps1"
    . "$PSScriptRoot\..\lib\install.ps1"
}

Describe 'Get-AppFilePath' -Tag 'Scoop' {
    BeforeAll {
        $working_dir = setup_working 'is_directory'
        Mock currentdir { 'local' } -Verifiable -ParameterFilter { $global -eq $false }
        Mock currentdir { 'global' } -Verifiable -ParameterFilter { $global -eq $true }
    }

    It 'should return locally installed program' {
        Mock Test-Path { $true } -Verifiable -ParameterFilter { $Path -eq 'local\i_am_a_file.txt' }
        Mock Test-Path { $false } -Verifiable -ParameterFilter { $Path -eq 'global\i_am_a_file.txt' }
        Get-AppFilePath -App 'is_directory' -File 'i_am_a_file.txt' | Should -Be 'local\i_am_a_file.txt'
    }

    It 'should return globally installed program' {
        Mock Test-Path { $false } -Verifiable -ParameterFilter { $Path -eq 'local\i_am_a_file.txt' }
        Mock Test-Path { $true } -Verifiable -ParameterFilter { $Path -eq 'global\i_am_a_file.txt' }
        Get-AppFilePath -App 'is_directory' -File 'i_am_a_file.txt' | Should -Be 'global\i_am_a_file.txt'
    }

    It 'should return null if program is not installed' {
        Get-AppFilePath -App 'is_directory' -File 'i_do_not_exist' | Should -BeNullOrEmpty
    }

    It 'should throw if parameter is wrong or missing' {
        { Get-AppFilePath -App 'is_directory' -File } | Should -Throw
        { Get-AppFilePath -App -File 'i_am_a_file.txt' } | Should -Throw
        { Get-AppFilePath -App -File } | Should -Throw
    }
}

Describe 'Get-HelperPath' -Tag 'Scoop' {
    BeforeAll {
        $working_dir = setup_working 'is_directory'
    }
    It 'should return path if program is installed' {
        Mock Get-AppFilePath { '7zip\current\7z.exe' }
        Get-HelperPath -Helper 7zip | Should -Be '7zip\current\7z.exe'
    }

    It 'should return null if program is not installed' {
        Mock Get-AppFilePath { $null }
        Get-HelperPath -Helper 7zip | Should -BeNullOrEmpty
    }

    It 'should throw if parameter is wrong or missing' {
        { Get-HelperPath -Helper } | Should -Throw
        { Get-HelperPath -Helper Wrong } | Should -Throw
    }
}


Describe 'Test-HelperInstalled' -Tag 'Scoop' {
    It 'should return true if program is installed' {
        Mock Get-HelperPath { '7z.exe' }
        Test-HelperInstalled -Helper 7zip | Should -BeTrue
    }

    It 'should return false if program is not installed' {
        Mock Get-HelperPath { $null }
        Test-HelperInstalled -Helper 7zip | Should -BeFalse
    }

    It 'should throw if parameter is wrong or missing' {
        { Test-HelperInstalled -Helper } | Should -Throw
        { Test-HelperInstalled -Helper Wrong } | Should -Throw
    }
}

Describe 'Test-CommandAvailable' -Tag 'Scoop' {
    It 'should return true if command exists' {
        Test-CommandAvailable 'Write-Host' | Should -BeTrue
    }

    It "should return false if command doesn't exist" {
        Test-CommandAvailable 'Write-ThisWillProbablyNotExist' | Should -BeFalse
    }

    It 'should throw if parameter is wrong or missing' {
        { Test-CommandAvailable } | Should -Throw
    }
}


Describe 'is_directory' -Tag 'Scoop' {
    BeforeAll {
        $working_dir = setup_working 'is_directory'
    }

    It 'is_directory recognize directories' {
        is_directory "$working_dir\i_am_a_directory" | Should -Be $true
    }
    It 'is_directory recognize files' {
        is_directory "$working_dir\i_am_a_file.txt" | Should -Be $false
    }

    It 'is_directory is falsey on unknown path' {
        is_directory "$working_dir\i_do_not_exist" | Should -Be $false
    }
}

Describe 'movedir' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $working_dir = setup_working 'movedir'
        $extract_dir = 'subdir'
        $extract_to = $null
    }

    It 'moves directories with no spaces in path' {
        $dir = "$working_dir\user"
        movedir "$dir\_tmp\$extract_dir" "$dir\$extract_to"

        "$dir\test.txt" | Should -FileContentMatch 'this is the one'
        "$dir\_tmp\$extract_dir" | Should -Not -Exist
    }

    It 'moves directories with spaces in path' {
        $dir = "$working_dir\user with space"
        movedir "$dir\_tmp\$extract_dir" "$dir\$extract_to"

        "$dir\test.txt" | Should -FileContentMatch 'this is the one'
        "$dir\_tmp\$extract_dir" | Should -Not -Exist

        # test trailing \ in from dir
        movedir "$dir\_tmp\$null" "$dir\another"
        "$dir\another\test.txt" | Should -FileContentMatch 'testing'
        "$dir\_tmp" | Should -Not -Exist
    }

    It 'moves directories with quotes in path' {
        $dir = "$working_dir\user with 'quote"
        movedir "$dir\_tmp\$extract_dir" "$dir\$extract_to"

        "$dir\test.txt" | Should -FileContentMatch 'this is the one'
        "$dir\_tmp\$extract_dir" | Should -Not -Exist
    }
}

Describe 'Get-DefenderThreatPath' -Tag 'Scoop' {
    It 'strips the Defender resource prefix' {
        Get-DefenderThreatPath 'file:_C:\path\app.exe' | Should -Be 'C:\path\app.exe'
        Get-DefenderThreatPath 'containerfile:_D:\image.iso' | Should -Be 'D:\image.iso'
    }

    It 'keeps only the file on disk for paths inside an archive' {
        Get-DefenderThreatPath 'file:_C:\path\tool.zip->\evil.exe' | Should -Be 'C:\path\tool.zip'
        Get-DefenderThreatPath 'file:_D:\image.iso->\a\b.exe->(7zSfx)->c\d.exe' | Should -Be 'D:\image.iso'
    }

    It 'keeps a plain path unchanged' {
        Get-DefenderThreatPath 'C:\path\app.exe' | Should -Be 'C:\path\app.exe'
    }
}

Describe 'abort_defender_detected' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $av_base = Join-Path ([IO.Path]::GetTempPath()) 'scoop-defender-test'
        $av_manifest = @{ bin = 'bin\cmdow.exe' }
        Mock Get-Service { [pscustomobject]@{ Status = [System.ServiceProcess.ServiceControllerStatus]::Running } } -ParameterFilter { $Name -eq 'WinDefend' }
        Mock abort { throw 'aborted' }
    }

    It 'does not abort for a detection in a sibling version directory' {
        # sibling version directory (1.2 vs 1.2.1) must not trigger a false positive
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\cmdow\1.2.1\bin\cmdow.exe")
            }
        }
        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Not -Throw
        Should -Invoke -CommandName abort -Times 0
    }

    It 'does not abort for a detection older than the install start' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date).AddHours(-1)
                Resources = @("file:_$av_base\apps\cmdow\1.2\bin\cmdow.exe")
            }
        }
        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Not -Throw
        Should -Invoke -CommandName abort -Times 0
    }

    It 'does not abort for a detection in another app directory' {
        # several apps can be installed in one run: a detection in another app's
        # directory must not abort the installation of this app
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\otherapp\1.0\bin\otherapp.exe")
            }
        }
        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Not -Throw
        Should -Invoke -CommandName abort -Times 0
    }

    It 'does not query the detections when Windows Defender is not running' {
        Mock Get-Service { [pscustomobject]@{ Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped } } -ParameterFilter { $Name -eq 'WinDefend' }
        Mock Get-CimInstance { throw 'the detections should not be queried' }

        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Not -Throw
        Should -Invoke -CommandName Get-CimInstance -Times 0
        Should -Invoke -CommandName abort -Times 0
    }

    It 'does not query the detections when the antivirus check is disabled' {
        # mock get_config instead of calling set_config: set_config writes to the
        # user's real config file ($env:USERPROFILE\.config\scoop\config.json)
        Mock get_config { $false }
        Mock Get-CimInstance { throw 'the detections should not be queried' }

        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Not -Throw
        Should -Invoke -CommandName Get-CimInstance -Times 0
        Should -Invoke -CommandName abort -Times 0
    }

    It 'does not abort when no detections are returned' {
        # e.g. the Defender namespace is not accessible (no admin rights) or Defender
        # is disabled: the install must not fail in that case
        Mock Get-CimInstance { }

        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Not -Throw
        Should -Invoke -CommandName abort -Times 0
    }

    It 'aborts for a detection inside the install directory' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\cmdow\1.2\bin\cmdow.exe")
            }
        }
        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Throw 'aborted'
    }

    It 'aborts for a detected archive inside the install directory' {
        # Defender appends the path inside the archive to the detected file
        # ('file:_C:\...\tool.zip->\evil.exe'): the file on disk is in the install directory
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\cmdow\1.2\tool.zip->\evil.exe")
            }
        }
        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Throw 'aborted'
    }

    It 'mentions the global directory in the exclusion hint for global installs' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\cmdow\1.2\bin\cmdow.exe")
            }
        }
        Mock basedir { 'C:\ProgramData\scoop' }

        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $true } | Should -Throw 'aborted'
        Should -Invoke -CommandName abort -Times 1 -ParameterFilter { $msg -like '*C:\ProgramData\scoop*' }
    }

    It 'removes the shims before aborting, they would point to the quarantined files' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\cmdow\1.2\bin\cmdow.exe")
            }
        }
        Mock rm_shims { }

        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false $av_manifest '64bit' } | Should -Throw 'aborted'
        Should -Invoke -CommandName rm_shims -Times 1 -ParameterFilter { $app -eq 'cmdow' }
    }

    It 'does not remove the shims when no manifest is given' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                InitialDetectionTime = (Get-Date)
                Resources = @("file:_$av_base\apps\cmdow\1.2\bin\cmdow.exe")
            }
        }
        Mock rm_shims { }

        { abort_defender_detected 'cmdow' "$av_base\apps\cmdow\1.2" (Get-Date).AddMinutes(-5) $false } | Should -Throw 'aborted'
        Should -Invoke -CommandName rm_shims -Times 0
    }
}

Describe 'abort_extraction_failed' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $errorRecord = $null
        try {
            throw 'Failed to extract files from C:\cache\corrupt.zip.'
        } catch {
            $errorRecord = $_
        }
        Mock abort { throw 'aborted' }
    }

    It 'fails the install with the original extraction error when no antivirus detection was found' {
        Mock abort_defender_detected { }

        { abort_extraction_failed 'cmdow' 'C:\apps\cmdow\1.0' (Get-Date).AddMinutes(-5) $false $errorRecord } | Should -Throw 'aborted'
        Should -Invoke -CommandName abort_defender_detected -Times 1
        Should -Invoke -CommandName abort -Times 1 -ParameterFilter { $msg -like 'Failed to extract files*' }
    }

    It 'lets the antivirus abort take precedence over the extraction error' {
        Mock abort_defender_detected { throw 'av-abort' }

        { abort_extraction_failed 'cmdow' 'C:\apps\cmdow\1.0' (Get-Date).AddMinutes(-5) $false $errorRecord } | Should -Throw 'av-abort'
        Should -Invoke -CommandName abort -Times 0
    }
}

Describe 'Test-VirusBlockedError' -Tag 'Scoop' {
    It 'detects ERROR_VIRUS_INFECTED (0x800700E1) on the exception itself' {
        $exception = [System.IO.IOException]::new('blocked')
        $exception.HResult = 0x800700E1
        Test-VirusBlockedError $exception | Should -BeTrue
    }

    It 'detects ERROR_VIRUS_INFECTED on an inner exception' {
        $inner = [System.IO.IOException]::new('blocked')
        $inner.HResult = 0x800700E1
        $exception = [System.InvalidOperationException]::new('outer', $inner)
        Test-VirusBlockedError $exception | Should -BeTrue
    }

    It 'returns false for unrelated errors' {
        $exception = [System.IO.IOException]::new('sharing violation')
        $exception.HResult = 0x80070020
        Test-VirusBlockedError $exception | Should -BeFalse
    }

    It 'returns false for null' {
        Test-VirusBlockedError $null | Should -BeFalse
    }
}

Describe 'shim' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $working_dir = setup_working 'shim'
        $shimdir = shimdir
        Add-Path $shimdir
    }

    It "links a file onto the user's path" {
        { Get-Command 'shim-test' -ea stop } | Should -Throw
        { Get-Command 'shim-test.ps1' -ea stop } | Should -Throw
        { Get-Command 'shim-test.cmd' -ea stop } | Should -Throw
        { shim-test } | Should -Throw

        shim "$working_dir\shim-test.ps1" $false 'shim-test'
        { Get-Command 'shim-test' -ea stop } | Should -Not -Throw
        { Get-Command 'shim-test.ps1' -ea stop } | Should -Not -Throw
        { Get-Command 'shim-test.cmd' -ea stop } | Should -Not -Throw
        shim-test | Should -Be 'Hello, world!'
    }

    It 'shims a file with quote in path' {
        { Get-Command 'shim-test' -ea stop } | Should -Throw
        { shim-test } | Should -Throw

        shim "$working_dir\user with 'quote\shim-test.ps1" $false 'shim-test'
        { Get-Command 'shim-test' -ea stop } | Should -Not -Throw
        shim-test | Should -Be 'Hello, world!'
    }

    It 'aborts when the shim exe is quarantined by antivirus' {
        # dummy file, the content is never parsed as a PE because Get-PEMachine is mocked
        Set-Content "$working_dir\shim-test-av.exe" 'dummy'
        # don't rely on a real scoop installation for the shim template
        Mock get_shim_path { "$env:SystemRoot\System32\where.exe" }
        # simulate antivirus software quarantining the shim right after it is written
        Mock Get-PEMachine {
            Remove-Item $filePath -Force -ErrorAction SilentlyContinue
            return 0
        }
        Mock abort { throw 'aborted' }

        { shim "$working_dir\shim-test-av.exe" $false 'shim-test-av' } | Should -Throw 'aborted'
        Should -Invoke -CommandName abort -Times 1 -ParameterFilter { $msg -like '*antivirus*' }
        # the broken shim files must be removed, they would be left in the user's PATH
        Test-Path "$shimdir\shim-test-av.exe" | Should -BeFalse
        Test-Path "$shimdir\shim-test-av.shim" | Should -BeFalse

        Remove-Item "$working_dir\shim-test-av.exe" -Force -ErrorAction SilentlyContinue
        Remove-Item "$shimdir\shim-test-av.*" -Force -ErrorAction SilentlyContinue
    }

    It 'aborts with the copy error instead of blaming antivirus' {
        # dummy target file, the shim template does not exist so Copy-Item fails
        Set-Content "$working_dir\shim-test-copyfail.exe" 'dummy'
        Mock get_shim_path { "$working_dir\nonexistent-shim-template.exe" }
        Mock abort { throw 'aborted' }

        { shim "$working_dir\shim-test-copyfail.exe" $false 'shim-test-copyfail' } | Should -Throw 'aborted'
        # the copy error is reported, and the failure is not blamed on antivirus
        Should -Invoke -CommandName abort -Times 1 -ParameterFilter { $msg -like '*nonexistent-shim-template*' -and $msg -notlike '*antivirus*' }

        Remove-Item "$working_dir\shim-test-copyfail.exe" -Force -ErrorAction SilentlyContinue
        Remove-Item "$shimdir\shim-test-copyfail.*" -Force -ErrorAction SilentlyContinue
    }

    It 'handles brackets in shim name without false antivirus abort' {
        # brackets in shim names must not be treated as wildcards by the Get-Item check
        Set-Content "$working_dir\shim-test-bracket.exe" 'dummy'
        Mock get_shim_path { "$working_dir\shim-test-bracket.exe" }
        Mock abort { throw 'aborted' }

        try {
            { shim "$working_dir\shim-test-bracket.exe" $false 'shim-test[foo]' } | Should -Not -Throw
            Should -Invoke -CommandName abort -Times 0 -ParameterFilter { $msg -like '*antivirus*' }
        }
        finally {
            # use -LiteralPath so [foo] is treated literally, not as a wildcard
            Remove-Item -LiteralPath "$working_dir\shim-test-bracket.exe" -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath "$shimdir\shim-test[foo].exe" -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath "$shimdir\shim-test[foo].shim" -Force -ErrorAction SilentlyContinue
        }
    }

    AfterEach {
        rm_shim 'shim-test' $shimdir
    }
}

Describe 'rm_shim' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $working_dir = setup_working 'shim'
        $shimdir = shimdir
        Add-Path $shimdir
    }

    It 'removes shim from path' {
        shim "$working_dir\shim-test.ps1" $false 'shim-test'

        rm_shim 'shim-test' $shimdir

        { Get-Command 'shim-test' -ea stop } | Should -Throw
        { Get-Command 'shim-test.ps1' -ea stop } | Should -Throw
        { Get-Command 'shim-test.cmd' -ea stop } | Should -Throw
        { shim-test } | Should -Throw
    }

    It 'removes bracketed shim names without removing similarly named shims' {
        # brackets in shim names must not be treated as wildcards, otherwise
        # 'foo[bar]' would match (and remove) the shim of another app called 'foob'
        New-Item -ItemType Directory -Force -Path $shimdir | Out-Null
        # -LiteralPath: brackets in the file names are not wildcards here
        Set-Content -LiteralPath "$shimdir\foo[bar].shim" 'bracketed'
        Set-Content -LiteralPath "$shimdir\foo[bar].exe" 'bracketed'
        Set-Content -LiteralPath "$shimdir\foob.shim" 'another app'
        Set-Content -LiteralPath "$shimdir\foob.exe" 'another app'
        # make sure the files really exist, otherwise the assertions below would pass trivially
        Test-Path -LiteralPath "$shimdir\foo[bar].shim" | Should -BeTrue
        Test-Path -LiteralPath "$shimdir\foo[bar].exe" | Should -BeTrue

        try {
            rm_shim 'foo[bar]' $shimdir

            Test-Path -LiteralPath "$shimdir\foo[bar].shim" | Should -BeFalse
            Test-Path -LiteralPath "$shimdir\foo[bar].exe" | Should -BeFalse
            Test-Path -LiteralPath "$shimdir\foob.shim" | Should -BeTrue
            Test-Path -LiteralPath "$shimdir\foob.exe" | Should -BeTrue
        }
        finally {
            Remove-Item -LiteralPath "$shimdir\foo[bar].shim", "$shimdir\foo[bar].exe", "$shimdir\foob.shim", "$shimdir\foob.exe" -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'get_app_name_from_shim' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $working_dir = setup_working 'shim'
        $shimdir = shimdir
        Add-Path $shimdir
        Mock appsdir { $working_dir }
    }

    It 'returns empty string if file does not exist' {
        get_app_name_from_shim 'non-existent-file' | Should -Be ''
    }

    It 'returns app name if file exists and is a shim to an app' {
        ensure "$working_dir/mockapp/current/"
        Write-Output '' | Out-File "$working_dir/mockapp/current/mockapp1.ps1"
        shim "$working_dir/mockapp/current/mockapp1.ps1" $false 'shim-test1'
        $shim_path1 = (Get-Command 'shim-test1.ps1').Path
        get_app_name_from_shim "$shim_path1" | Should -Be 'mockapp'
        ensure "$working_dir/mockapp/1.0.0/"
        Write-Output '' | Out-File "$working_dir/mockapp/1.0.0/mockapp2.ps1"
        shim "$working_dir/mockapp/1.0.0/mockapp2.ps1" $false 'shim-test2'
        $shim_path2 = (Get-Command 'shim-test2.ps1').Path
        get_app_name_from_shim "$shim_path2" | Should -Be 'mockapp'
    }

    It 'returns empty string if file exists and is not a shim' {
        Write-Output 'lorem ipsum' | Out-File -Encoding ascii "$working_dir/mock-shim.ps1"
        get_app_name_from_shim "$working_dir/mock-shim.ps1" | Should -Be ''
    }

    AfterAll {
        if (Get-Command 'shim-test1' -ErrorAction SilentlyContinue) {
            rm_shim 'shim-test1' $shimdir -ErrorAction SilentlyContinue
        }
        if (Get-Command 'shim-test2' -ErrorAction SilentlyContinue) {
            rm_shim 'shim-test2' $shimdir -ErrorAction SilentlyContinue
        }
        Remove-Item -Force -Recurse -ErrorAction SilentlyContinue "$working_dir/mockapp"
        Remove-Item -Force -ErrorAction SilentlyContinue "$working_dir/moch-shim.ps1"
    }
}

Describe 'cache_path' -Tag 'Scoop' {
    It 'returns the correct cache path for a given input' {
        $url = 'https://example.com/git.zip'
        $ret = cache_path 'git' '2.44.0' $url
        $inputStream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($url))
        $sha = (Get-FileHash -Algorithm SHA256 -InputStream $inputStream).Hash.ToLower().Substring(0, 7)
        $ret | Should -Be "$cachedir\git#2.44.0#$sha.zip"
    }

    # # NOTE: Remove this 6 months after the feature ships.
    It 'returns the old format cache path for a given input' {
        Mock Test-Path { $true }
        $ret = cache_path 'git' '2.44.0' 'https://example.com/git.zip'
        $ret | Should -Be "$cachedir\git#2.44.0#https_example.com_git.zip"
    }
}

Describe 'Get-RelativePath' -Tag 'Scoop' {
    It 'returns relative path for child path' {
        $from = 'C:\root\bucket'
        $to = 'C:\root\bucket\foo\bar.json'
        Get-RelativePath $from $to | Should -Be 'foo\bar.json'
    }
    It 'returns original when different drive/scheme' {
        $from = 'C:\root\bucket'
        $to = 'D:\other\file.json'
        Get-RelativePath $from $to | Should -Be $to
    }
    It 'handles paths containing characters that break [System.Uri]' {
        $from = 'C:\b#ucket'
        $to = 'C:\b#ucket\foo.json'
        Get-RelativePath $from $to | Should -Be 'foo.json'
    }
    It 'returns the input when target is not under base' {
        $from = 'C:\root\bucket'
        $to = 'C:\other\foo.json'
        Get-RelativePath $from $to | Should -Be $to
    }
}

Describe 'is_in_dir' -Tag 'Scoop' {
    It 'returns false when path is not under dir' {
        is_in_dir 'C:\test' 'C:\foo' | Should -BeFalse
    }
    It 'returns true when path is under dir' {
        is_in_dir 'C:\test' 'C:\test\foo\baz.zip' | Should -BeTrue
    }
    It 'returns true when dir has a trailing separator' {
        is_in_dir "$PSScriptRoot\..\" "$PSScriptRoot" | Should -BeTrue
    }
    It 'returns false when path escapes dir through dot segments' {
        is_in_dir 'C:\test\sub' 'C:\test\sub\..\..\Windows\notepad.exe' | Should -BeFalse
    }
}

Describe 'currentdir' -Tag 'Scoop' {
    It 'resolves version directory when NO_JUNCTION is enabled without preloading versions.ps1' {
        Mock get_config { $true } -ParameterFilter { $name -eq 'NO_JUNCTION' }
        Mock appdir { 'C:\scoop\apps\git' }
        { currentdir 'git' $false } | Should -Not -Throw
    }
    It 'returns the junction path when NO_JUNCTION is disabled' {
        Mock get_config { $false } -ParameterFilter { $name -eq 'NO_JUNCTION' }
        Mock appdir { 'C:\scoop\apps\git' }
        currentdir 'git' $false | Should -Be 'C:\scoop\apps\git\current'
    }
    It 'keeps using the junction for scoop itself' {
        Mock get_config { $true } -ParameterFilter { $name -eq 'NO_JUNCTION' }
        Mock appdir { 'C:\scoop\apps\scoop' }
        currentdir 'scoop' $false | Should -Be 'C:\scoop\apps\scoop\current'
    }
}

Describe 'sanitary_path' -Tag 'Scoop' {
    It 'removes invalid path characters from a string' {
        $path = 'test?.json'
        $valid_path = sanitary_path $path

        $valid_path | Should -Be 'test.json'
    }
}

Describe 'app' -Tag 'Scoop' {
    It 'parses the bucket name from an app query' {
        $query = 'C:\test.json'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'C:\test.json'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = 'test.json'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test.json'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = '.\test.json'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be '.\test.json'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = '..\test.json'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be '..\test.json'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = '\\share\test.json'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be '\\share\test.json'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = 'https://example.com/test.json'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'https://example.com/test.json'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = 'test'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = 'extras/enso'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'enso'
        $bucket | Should -Be 'extras'
        $version | Should -BeNullOrEmpty

        $query = 'test-app'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test-app'
        $bucket | Should -BeNullOrEmpty
        $version | Should -BeNullOrEmpty

        $query = 'test-bucket/test-app'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test-app'
        $bucket | Should -Be 'test-bucket'
        $version | Should -BeNullOrEmpty

        $query = 'test-bucket/test-app@1.8.0'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test-app'
        $bucket | Should -Be 'test-bucket'
        $version | Should -Be '1.8.0'

        $query = 'test-bucket/test-app@1.8.0-rc2'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test-app'
        $bucket | Should -Be 'test-bucket'
        $version | Should -Be '1.8.0-rc2'

        $query = 'test-bucket/test_app'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test_app'
        $bucket | Should -Be 'test-bucket'
        $version | Should -BeNullOrEmpty

        $query = 'test-bucket/test_app@1.8.0'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test_app'
        $bucket | Should -Be 'test-bucket'
        $version | Should -Be '1.8.0'

        $query = 'test-bucket/test_app@1.8.0-rc2'
        $app, $bucket, $version = parse_app $query
        $app | Should -Be 'test_app'
        $bucket | Should -Be 'test-bucket'
        $version | Should -Be '1.8.0-rc2'
    }
}

Describe 'Get-PEMachine' -Tag 'Scoop', 'Windows' {
    It 'returns machine type for a valid PE file' {
        $shim_path = get_shim_path
        if ($shim_path -and (Test-Path $shim_path)) {
            $machine = Get-PEMachine $shim_path
            # Should be a known machine type (I386 (x86): 0x014c, amd64 (x64): 0x8664, arm64: 0xAA64)
            # https://learn.microsoft.com/en-us/windows/win32/sysinfo/image-file-machine-constants
            $machine | Should -BeIn @(0x014c, 0x8664, 0xAA64)
        } else {
            Set-ItResult -Skipped -Because 'shim exe not found'
        }
    }

    It 'returns 0 for a non-existent file' {
        Get-PEMachine 'C:\nonexistent\fake.exe' | Should -Be 0
    }

    It 'returns 0 for a non-PE file' {
        $working_dir = setup_working 'shim'
        Get-PEMachine "$working_dir\shim-test.ps1" | Should -Be 0
    }
}

Describe 'WoW64 path rewriting in shim' -Tag 'Scoop', 'Windows' {
    BeforeAll {
        $shimdir = shimdir
        # CI checkouts have no installed scoop version dir, so point at the bundled shim.exe
        $repo_shim = Join-Path $PSScriptRoot '..\supporting\shims\scoopcs\shim.exe'
        Mock -CommandName get_shim_path -MockWith { $repo_shim }
    }

    It 'rewrites System32 to Sysnative in the shim file when the shim exe is x86 on x64 OS' {
        $target = "$env:SystemRoot\System32\notepad.exe"
        $rewrites = [System.Environment]::Is64BitOperatingSystem -and (Get-PEMachine (get_shim_path)) -eq 0x014c

        shim $target $false 'wow64-test'

        $line = Get-Content "$shimdir\wow64-test.shim" | Select-Object -First 1
        if ($rewrites) {
            $line | Should -BeLike "*$env:SystemRoot\Sysnative\notepad.exe*"
        } else {
            $line | Should -BeLike "*$env:SystemRoot\System32\notepad.exe*"
        }

        # the 64-bit reader resolves the target back to the real System32 path either way
        Get-ShimTarget "$shimdir\wow64-test.shim" | Should -Be (Resolve-Path $target).Path
    }

    It 'does not rewrite paths outside System32 and SysWOW64' {
        $target = "$env:SystemRoot\explorer.exe"

        shim $target $false 'wow64-test'

        $line = Get-Content "$shimdir\wow64-test.shim" | Select-Object -First 1
        $line | Should -BeLike "*$target*"
        Get-ShimTarget "$shimdir\wow64-test.shim" | Should -Be $target
    }

    It 'rewrites SysWOW64 to System32 in the shim file when the shim exe is x86 on x64 OS' {
        $wow = Join-Path ${env:SystemRoot} 'SysWOW64\notepad.exe'
        if (-not (Test-Path $wow)) {
            Set-ItResult -Skipped -Because 'SysWOW64 notepad not present'
        }
        $target = $wow
        $rewrites = [System.Environment]::Is64BitOperatingSystem -and (Get-PEMachine (get_shim_path)) -eq 0x014c

        shim $target $false 'wow64-test'

        $line = Get-Content "$shimdir\wow64-test.shim" | Select-Object -First 1
        if ($rewrites) {
            # 64-bit reader sees the redirected (real) location via System32
            $line | Should -BeLike "*$env:SystemRoot\System32\notepad.exe*"
            Get-ShimTarget "$shimdir\wow64-test.shim" | Should -Be (Resolve-Path "$env:SystemRoot\System32\notepad.exe").Path
        } else {
            $line | Should -BeLike "*$target*"
            Get-ShimTarget "$shimdir\wow64-test.shim" | Should -Be (Resolve-Path $target).Path
        }
    }

    It 'does not fail on a shim file without a resolvable target' {
        Write-Output 'echo hi' | Out-File "$shimdir\broken.cmd" -Encoding ascii
        { Get-ShimTarget "$shimdir\broken.cmd" } | Should -Not -Throw
        Get-ShimTarget "$shimdir\broken.cmd" | Should -BeNullOrEmpty

        Remove-Item "$shimdir\broken.cmd" -Force
    }

    AfterEach {
        rm_shim 'wow64-test' $shimdir
    }
}

Describe 'Format Architecture String' -Tag 'Scoop' {
    It 'should keep correct architectures' {
        Format-ArchitectureString '32bit' | Should -Be '32bit'
        Format-ArchitectureString '32' | Should -Be '32bit'
        Format-ArchitectureString 'x86' | Should -Be '32bit'
        Format-ArchitectureString 'X86' | Should -Be '32bit'
        Format-ArchitectureString 'i386' | Should -Be '32bit'
        Format-ArchitectureString '386' | Should -Be '32bit'
        Format-ArchitectureString 'i686' | Should -Be '32bit'

        Format-ArchitectureString '64bit' | Should -Be '64bit'
        Format-ArchitectureString '64' | Should -Be '64bit'
        Format-ArchitectureString 'x64' | Should -Be '64bit'
        Format-ArchitectureString 'X64' | Should -Be '64bit'
        Format-ArchitectureString 'amd64' | Should -Be '64bit'
        Format-ArchitectureString 'AMD64' | Should -Be '64bit'
        Format-ArchitectureString 'x86_64' | Should -Be '64bit'
        Format-ArchitectureString 'x86-64' | Should -Be '64bit'

        Format-ArchitectureString 'arm64' | Should -Be 'arm64'
        Format-ArchitectureString 'arm' | Should -Be 'arm64'
        Format-ArchitectureString 'aarch64' | Should -Be 'arm64'
        Format-ArchitectureString 'ARM64' | Should -Be 'arm64'
        Format-ArchitectureString 'ARM' | Should -Be 'arm64'
        Format-ArchitectureString 'AARCH64' | Should -Be 'arm64'
    }

    It 'should fallback to the default architecture on empty input' {
        Format-ArchitectureString '' | Should -Be $(Get-DefaultArchitecture)
        Format-ArchitectureString $null | Should -Be $(Get-DefaultArchitecture)
    }

    It 'should show an error with an invalid architecture' {
        { Format-ArchitectureString 'PPC' } | Should -Throw "Invalid architecture: 'ppc'"
    }
}

Describe 'substitute' -Tag 'Scoop' {
    It 'should properly handle keys that are substrings of other keys' {
        $params = @{}

        # Run repeatedly (10 times) to reduce the likelihood of accidental correct ordering.
        1 .. 10 | ForEach-Object {
            $params["`$name$($_)"] = "$($_).exe"
            $params["`$name$($_)NoExt"] = "$_"

            substitute ("`$name$($_)NoExt") $params $false | Should -Be "$_"
        }
    }
}
