BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\buckets.ps1"
    . "$PSScriptRoot\..\lib\manifest.ps1"
    . "$PSScriptRoot\..\lib\download.ps1"
}

Describe 'Test-Aria2Enabled' -Tag 'Scoop' {
    It 'should return true if aria2 is installed' {
        Mock Test-HelperInstalled { $true }
        Mock get_config { $true }
        Test-Aria2Enabled | Should-BeTrue
    }

    It 'should return false if aria2 is not installed' {
        Mock Test-HelperInstalled { $false }
        Mock get_config { $false }
        Test-Aria2Enabled | Should-BeFalse

        Mock Test-HelperInstalled { $false }
        Mock get_config { $true }
        Test-Aria2Enabled | Should-BeFalse

        Mock Test-HelperInstalled { $true }
        Mock get_config { $false }
        Test-Aria2Enabled | Should-BeFalse
    }
}

Describe 'New-DownloadRequest Accept header' -Tag 'Scoop' {
    BeforeAll {
        Mock Get-UserAgent { 'Scoop-Test' }
        Mock Get-GitHubToken { 'fake-token' }
        Mock get_config { }
    }

    It 'omits the Accept header for an Actions artifact zip so it is not rejected with 415' {
        $req = New-DownloadRequest 'https://api.github.com/repos/example/example/actions/artifacts/11138249207/zip'
        $req.Accept | Should-BeNull
    }

    It 'omits the Accept header for an artifact zip even when a filename-override fragment is appended' {
        # Exercises the $reqUrl fragment-strip + Accept-check interaction (the original bug)
        $req = New-DownloadRequest 'https://api.github.com/repos/example/example/actions/artifacts/11138249207/zip#/example.zip'
        $req.Accept | Should-BeNull
    }

    It 'sets octet-stream Accept for a release asset so it returns the binary' {
        $req = New-DownloadRequest 'https://api.github.com/repos/example/example/releases/assets/599854636'
        $req.Accept | Should-Be 'application/octet-stream'
    }

    It 'sets octet-stream Accept for other api.github.com paths' {
        $req = New-DownloadRequest 'https://api.github.com/repos/example/example/actions/artifacts/11138249207'
        $req.Accept | Should-Be 'application/octet-stream'
    }
}

Describe 'New-DownloadRequest Authorization header' -Tag 'Scoop' {
    BeforeAll {
        Mock Get-UserAgent { 'Scoop-Test' }
        Mock get_config { }
        $apiUrl = 'https://api.github.com/repos/example/example/releases/assets/599854636'
    }

    It 'sets the header only when a token exists' {
        Mock Get-GitHubToken { 'fake-token' }
        (New-DownloadRequest $apiUrl).Headers['Authorization'] | Should-Be 'Bearer fake-token'

        Mock Get-GitHubToken { }
        (New-DownloadRequest $apiUrl).Headers['Authorization'] | Should-BeNull

        Mock Get-GitHubToken { '' }
        (New-DownloadRequest $apiUrl).Headers['Authorization'] | Should-BeNull
    }
}

Describe 'download_json' -Tag 'Scoop' {
    BeforeAll {
        Mock Get-GitHubToken { 'fake-token' }
    }

    It 'follows a redirect to <final> with the token' -TestCases @(
        @{ start = 'https://api.github.com/repos/example/example'; redirect = 'https://api.github.com/repositories/1'; final = 'https://api.github.com/repositories/1' }
        @{ start = 'https://example.com/checksums'; redirect = '/checksums/latest.json'; final = 'https://example.com/checksums/latest.json' }
    ) {
        Mock Get-GitHubApiResponse {
            if ($uri -eq $start) {
                [PSCustomObject]@{ StatusCode = 302; Location = $redirect; Content = '' }
            } else {
                [PSCustomObject]@{ StatusCode = 200; Location = ''; Content = '{"private":true}' }
            }
        }
        (download_json $start).private | Should-BeTrue
        Should-Invoke -CommandName Get-GitHubApiResponse -ParameterFilter { $uri -eq $final -and $token -eq 'fake-token' } -Times 1 -Exactly
    }

    It 'does not send the token to <redirect>' -TestCases @(
        @{ redirect = 'https://example.com/repositories/1' }
        @{ redirect = 'http://api.github.com/repositories/1' }
    ) {
        Mock Get-GitHubApiResponse {
            [PSCustomObject]@{ StatusCode = 302; Location = $redirect; Content = '' }
        }
        { download_json 'https://api.github.com/repos/example/example' } | Should-Throw
        Should-Invoke -CommandName Get-GitHubApiResponse -Times 1 -Exactly
    }
}

Describe 'Get-Encoding' -Tag 'Scoop' {
    It 'reads the charset of a <source>' -TestCases @(
        @{ source = 'http response'; property = 'Headers'; charset = 'iso-8859-1' }
        @{ source = 'web client'; property = 'ResponseHeaders'; charset = 'utf-16' }
    ) {
        $headers = New-Object Net.WebHeaderCollection
        $headers['Content-Type'] = "application/json; charset=$charset"
        $response = [PSCustomObject]@{}
        $response | Add-Member -NotePropertyName $property -NotePropertyValue $headers
        (Get-Encoding $response).WebName | Should-Be $charset
    }
}

Describe 'handle_special_urls' -Tag 'Scoop' {
    BeforeAll {
        Mock Get-GitHubToken { 'fake-token' }
        $url = 'https://github.com/example/example/releases/download/v1.0/app.zip'
    }

    It 'keeps the original url when the token cannot be used' {
        Mock Get-GitHubApiResponse { throw 'Bad credentials' }
        handle_special_urls $url | Should-Be $url
    }
}

Describe 'url_filename' -Tag 'Scoop' {
    It 'should extract the real filename from an url' {
        url_filename 'http://example.org/foo.txt' | Should-Be 'foo.txt'
        url_filename 'http://example.org/foo.txt?var=123' | Should-Be 'foo.txt'
    }

    It 'can be tricked with a hash to override the real filename' {
        url_filename 'http://example.org/foo-v2.zip#/foo.zip' | Should-Be 'foo.zip'
    }
}

Describe 'url_remote_filename' -Tag 'Scoop' {
    It 'should extract the real filename from an url' {
        url_remote_filename 'http://example.org/foo.txt' | Should-Be 'foo.txt'
        url_remote_filename 'http://example.org/foo.txt?var=123' | Should-Be 'foo.txt'
    }

    It 'can not be tricked with a hash to override the real filename' {
        url_remote_filename 'http://example.org/foo-v2.zip#/foo.zip' | Should-Be 'foo-v2.zip'
    }
}

Describe 'Get-GitHubToken' -Tag 'Scoop' {
    BeforeAll {
        # Mock needs a real command to replace; a 'function' statement would trip the linter.
        Set-Item -Path function:script:gh -Value { 'gho_realCliMustNotRun' }

        $tokenVars = 'SCOOP_GH_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN'
        $origEnv = @{}
        $tokenVars | ForEach-Object { $origEnv[$_] = [Environment]::GetEnvironmentVariable($_) }
    }

    AfterAll {
        Remove-Item -Path function:script:gh -ErrorAction Ignore
        $origEnv.Keys | ForEach-Object { [Environment]::SetEnvironmentVariable($_, $origEnv[$_]) }
    }

    BeforeEach {
        Mock get_config { $null }
        Mock gh { 'gho_FROM_CLI' }
        $tokenVars | ForEach-Object { [Environment]::SetEnvironmentVariable($_, $null) }
        # Remove rather than assign, so each test also covers the unassigned first call
        Remove-Variable -Name ghCliToken -Scope Script -ErrorAction Ignore
    }

    It 'should give up when the GitHub CLI fails, and not retry it' {
        Mock gh { throw 'gh: could not read token' }
        Get-GitHubToken | Should-BeNull
        Get-GitHubToken | Should-BeNull
        Should-Invoke -CommandName gh -Times 1 -Exactly
    }

    # checkver.ps1 and autoupdate.ps1 call this without bin/scoop.ps1's 'Set-StrictMode -Off'
    It 'tolerates StrictMode when no token source is set' {
        Mock gh { }
        & { Set-StrictMode -Version Latest; $ErrorActionPreference = 'Stop'; Get-GitHubToken } | Should-BeNull
    }

    It 'tolerates StrictMode when reading the probe cache before it was assigned' {
        & { Set-StrictMode -Version Latest; $ErrorActionPreference = 'Stop'; Get-GitHubToken } | Should-Be 'gho_FROM_CLI'
    }
}

Describe 'Test-FileUri' -Tag 'Scoop' {
    It 'returns true for <url>' -TestCases @(
        @{ url = 'file:///D:/bucket/releases/app.zip' }
        @{ url = 'FILE:///D:/bucket/releases/app.zip#/renamed.zip' }
        @{ url = 'file://server/share/app.zip' }
    ) {
        Test-FileUri $url | Should-BeTrue
    }

    It 'returns false for <url>' -TestCases @(
        @{ url = 'https://example.com/app.zip' }
        @{ url = 'http://example.com/app.zip' }
        @{ url = 'not-a-uri' }
        @{ url = $null }
    ) {
        Test-FileUri $url | Should-BeFalse
    }
}

Describe 'check_hash' -Tag 'Scoop' {
    It 'fails cleanly when the file does not exist (<case>)' -TestCases @(
        @{ case = 'with hash'; hash = '0' * 64 }
        @{ case = 'without hash'; hash = $null }
    ) {
        $missing = Join-Path $TestDrive 'does-not-exist.zip'
        $ok, $err = check_hash $missing $hash 'main/app'
        $ok | Should-BeFalse
        $err | Should-BeLikeString '*does not exist*'
    }
}

Describe 'Invoke-CachedAria2Download' -Tag 'Scoop' {
    BeforeAll {
        Set-Item -Path function:script:url -Value { param($manifest, $arch) arch_specific 'url' $manifest $arch }
        # Mock needs a real command to replace; a 'function' statement would trip the linter.
        Set-Item -Path function:script:Invoke-MockAria2 -Value { $global:LASTEXITCODE = 0 }
    }

    AfterAll {
        Remove-Item -Path function:script:url, function:script:Invoke-MockAria2 -ErrorAction Ignore
    }

    BeforeEach {
        $cachedir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:targetDir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $cachedir, $script:targetDir -Force | Out-Null
        $script:bucket = 'local'
        $script:fallbackEnabled = $true
        $global:LASTEXITCODE = 0

        Mock error {}
        Mock warn {}
        Mock info {}
        Mock Write-Host {}
        Mock new_issue_msg { 'issue' }
        Mock get_config {
            switch ($name) {
                'ARIA2-FALLBACK-ENABLED' { $script:fallbackEnabled }
                'aria2-options' { $null }
                'PROXY' { 'none' }
                default { $default }
            }
        }
    }

    AfterEach {
        $global:LASTEXITCODE = 0
    }

    It 'downloads a file:// URL without invoking aria2' {
        $src = Join-Path $TestDrive 'app.zip'
        [IO.File]::WriteAllText($src, 'local-package-bytes')
        $hash = (Get-FileHash -Path $src -Algorithm SHA256).Hash.ToLower()
        $fileUrl = ([System.Uri]$src).AbsoluteUri
        $manifest = [PSCustomObject]@{ version = '1.0'; url = $fileUrl; hash = $hash }

        Mock Get-HelperPath { throw 'aria2 should not be invoked' }

        $result = Invoke-CachedAria2Download 'app' '1.0' $manifest '64bit' $script:targetDir $null $true $true

        $result | Should-BeTrue
        Should-Invoke -CommandName Get-HelperPath -Times 0 -Exactly
        Test-Path (Join-Path $script:targetDir 'app.zip') | Should-BeTrue
        (Get-FileHash -Path (Join-Path $script:targetDir 'app.zip') -Algorithm SHA256).Hash.ToLower() | Should-Be $hash
    }

    It 'excludes file:// URLs from the aria2 input file when mixed with HTTP URLs' {
        $localSrc = Join-Path $TestDrive 'local.zip'
        [IO.File]::WriteAllText($localSrc, 'local-bytes')
        $localHash = (Get-FileHash -Path $localSrc -Algorithm SHA256).Hash.ToLower()
        $fileUrl = ([System.Uri]$localSrc).AbsoluteUri

        $remoteSrc = Join-Path $TestDrive 'remote-src.zip'
        [IO.File]::WriteAllText($remoteSrc, 'remote-bytes')
        $remoteHash = (Get-FileHash -Path $remoteSrc -Algorithm SHA256).Hash.ToLower()
        $remoteUrl = 'https://example.com/remote.zip'
        $remoteCached = cache_path 'mixedapp' '1.0' $remoteUrl

        $capturedInput = Join-Path $TestDrive 'captured-urls.txt'
        Mock Get-HelperPath { 'Invoke-MockAria2' }
        Mock Invoke-MockAria2 {
            [IO.File]::Copy((Join-Path $cachedir 'mixedapp.txt'), $capturedInput, $true)
            [IO.File]::Copy($remoteSrc, $remoteCached, $true)
            $global:LASTEXITCODE = 0
        }

        $manifest = [PSCustomObject]@{
            version = '1.0'
            url     = @($remoteUrl, $fileUrl)
            hash    = @($remoteHash, $localHash)
        }

        $result = Invoke-CachedAria2Download 'mixedapp' '1.0' $manifest '64bit' $script:targetDir $null $true $true

        $result | Should-BeTrue
        Should-Invoke -CommandName Get-HelperPath -Times 1 -Exactly
        $aria2Input = [IO.File]::ReadAllText($capturedInput)
        $aria2Input | Should-BeLikeString "*$remoteUrl*"
        $aria2Input | Should-NotBeLikeString '*file://*'
        Test-Path (Join-Path $script:targetDir 'remote.zip') | Should-BeTrue
        Test-Path (Join-Path $script:targetDir 'local.zip') | Should-BeTrue
    }

    It 'fails without hashing when a file:// URL target is missing' {
        $missing = Join-Path $TestDrive 'missing.zip'
        $manifest = [PSCustomObject]@{
            version = '1.0'
            url     = ([System.Uri]$missing).AbsoluteUri
            hash    = '0' * 64
        }

        Mock Get-HelperPath { throw 'aria2 should not be invoked' }
        Mock check_hash { throw 'check_hash should not be invoked' }

        $result = Invoke-CachedAria2Download 'missingapp' '1.0' $manifest '64bit' $script:targetDir $null $true $true

        $result | Should-BeFalse
        Should-Invoke -CommandName Get-HelperPath -Times 0 -Exactly
        Should-Invoke -CommandName check_hash -Times 0 -Exactly
    }

    It 'does not hash a non-existent file when aria2 exits 0 without downloading' {
        Mock Get-HelperPath { 'Invoke-MockAria2' }
        Mock Invoke-MockAria2 { $global:LASTEXITCODE = 0 }
        Mock check_hash { throw 'check_hash should not be invoked' }

        $manifest = [PSCustomObject]@{
            version = '1.0'
            url     = 'https://example.com/missing.zip'
            hash    = '0' * 64
        }

        $result = Invoke-CachedAria2Download 'noopapp' '1.0' $manifest '64bit' $script:targetDir $null $true $true

        $result | Should-BeFalse
        Should-Invoke -CommandName check_hash -Times 0 -Exactly
    }

    It 'does not hash a non-existent file when aria2 and fallback both fail' {
        Mock Get-HelperPath { 'Invoke-MockAria2' }
        Mock Invoke-MockAria2 { $global:LASTEXITCODE = 3 }
        Mock Invoke-CachedDownload { throw '404 Not Found' }
        Mock check_hash { throw 'check_hash should not be invoked' }

        $manifest = [PSCustomObject]@{
            version = '1.0'
            url     = 'https://example.com/missing.zip'
            hash    = '0' * 64
        }

        $result = Invoke-CachedAria2Download 'failapp' '1.0' $manifest '64bit' $script:targetDir $null $true $true

        $result | Should-BeFalse
        Should-Invoke -CommandName check_hash -Times 0 -Exactly
    }

    It 'falls back only for aria2 URLs and preserves source for hashing when use_cache is false' {
        $localSrc = Join-Path $TestDrive 'local-fb.zip'
        [IO.File]::WriteAllText($localSrc, 'local-fb-bytes')
        $localHash = (Get-FileHash -Path $localSrc -Algorithm SHA256).Hash.ToLower()
        $fileUrl = ([System.Uri]$localSrc).AbsoluteUri

        $remoteBytes = [System.Text.Encoding]::UTF8.GetBytes('remote-fb-bytes')
        $remoteTmp = Join-Path $TestDrive 'remote-fb-hash.zip'
        [IO.File]::WriteAllBytes($remoteTmp, $remoteBytes)
        $remoteHash = (Get-FileHash -Path $remoteTmp -Algorithm SHA256).Hash.ToLower()
        $remoteUrl = 'https://example.com/remote-fb.zip'

        Mock Get-HelperPath { 'Invoke-MockAria2' }
        Mock Invoke-MockAria2 { $global:LASTEXITCODE = 3 }
        Mock Start-Download -ParameterFilter { $url -eq $fileUrl } {
            [IO.File]::WriteAllBytes($to, [IO.File]::ReadAllBytes($localSrc))
        }
        Mock Start-Download -ParameterFilter { $url -eq $remoteUrl } {
            [IO.File]::WriteAllBytes($to, $remoteBytes)
        }

        $manifest = [PSCustomObject]@{
            version = '1.0'
            url     = @($remoteUrl, $fileUrl)
            hash    = @($remoteHash, $localHash)
        }

        $result = Invoke-CachedAria2Download 'fbapp' '1.0' $manifest '64bit' $script:targetDir $null $false $true

        $result | Should-BeTrue
        Should-Invoke -CommandName Start-Download -ParameterFilter { $url -eq $fileUrl } -Times 1 -Exactly
        Should-Invoke -CommandName Start-Download -ParameterFilter { $url -eq $remoteUrl } -Times 1 -Exactly
        Test-Path (Join-Path $script:targetDir 'remote-fb.zip') | Should-BeTrue
        Test-Path (Join-Path $script:targetDir 'local-fb.zip') | Should-BeTrue
    }
}

Describe 'Invoke-ScoopDownload' -Tag 'Scoop' {
    BeforeAll {
        Set-Item -Path function:script:url -Value { param($manifest, $arch) arch_specific 'url' $manifest $arch }
    }

    AfterAll {
        Remove-Item -Path function:script:url -ErrorAction Ignore
    }

    BeforeEach {
        $cachedir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:targetDir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $cachedir, $script:targetDir -Force | Out-Null

        Mock error {}
        Mock warn {}
        Mock info {}
        Mock Write-Host {}
        Mock new_issue_msg { 'issue' }
        Mock get_config { $default }
    }

    AfterEach {
        $global:LASTEXITCODE = 0
    }

    It 'downloads a file:// URL even when aria2 is enabled' {
        $src = Join-Path $TestDrive 'scoop-dl.zip'
        [IO.File]::WriteAllText($src, 'scoop-dl-bytes')
        $hash = (Get-FileHash -Path $src -Algorithm SHA256).Hash.ToLower()
        $manifest = [PSCustomObject]@{ version = '1.0'; url = ([System.Uri]$src).AbsoluteUri; hash = $hash }

        Mock Test-Aria2Enabled { $true }
        Mock Get-HelperPath { throw 'aria2 should not be invoked' }

        $files = Invoke-ScoopDownload 'dlapp' '1.0' $manifest 'local' '64bit' $script:targetDir $true $true

        $files | Should-BeCollection @('scoop-dl.zip')
        Should-Invoke -CommandName Get-HelperPath -Times 0 -Exactly
        Test-Path (Join-Path $script:targetDir 'scoop-dl.zip') | Should-BeTrue
    }

    It 'returns null without hashing if download produces no file in non-aria2 mode' {
        $manifest = [PSCustomObject]@{ version = '1.0'; url = 'https://example.com/missing.zip'; hash = '0' * 64 }

        Mock Test-Aria2Enabled { $false }
        Mock Invoke-CachedDownload {}
        Mock check_hash { throw 'check_hash should not be invoked' }

        $files = Invoke-ScoopDownload 'dlapp' '1.0' $manifest 'local' '64bit' $script:targetDir $true $true

        $files | Should-BeNull
        Should-Invoke -CommandName check_hash -Times 0 -Exactly
    }
}
