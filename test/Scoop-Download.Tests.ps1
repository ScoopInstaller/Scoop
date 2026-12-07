BeforeAll {
    . "$PSScriptRoot\Scoop-TestLib.ps1"
    . "$PSScriptRoot\..\lib\core.ps1"
    . "$PSScriptRoot\..\lib\download.ps1"
}

Describe 'Test-Aria2Enabled' -Tag 'Scoop' {
    It 'should return true if aria2 is installed' {
        Mock Test-HelperInstalled { $true }
        Mock get_config { $true }
        Test-Aria2Enabled | Should -BeTrue
    }

    It 'should return false if aria2 is not installed' {
        Mock Test-HelperInstalled { $false }
        Mock get_config { $false }
        Test-Aria2Enabled | Should -BeFalse

        Mock Test-HelperInstalled { $false }
        Mock get_config { $true }
        Test-Aria2Enabled | Should -BeFalse

        Mock Test-HelperInstalled { $true }
        Mock get_config { $false }
        Test-Aria2Enabled | Should -BeFalse
    }
}

Describe 'Test-Aria2RpcEnabled' -Tag 'Scoop' {
    It 'should be disabled by default' {
        Mock get_config { param($name, $default) $default }
        Test-Aria2RpcEnabled | Should -BeFalse
    }

    It 'should be independent from the installed aria2 helper when explicitly enabled with a port' {
        Mock get_config {
            param($name, $default)
            if ($name -eq 'aria2-rpc-enabled') { return $true }
            if ($name -eq 'aria2-rpc-port') { return '6800' }
            return $default
        }
        Mock Test-HelperInstalled { throw 'RPC mode should not require aria2c' }

        Test-Aria2RpcEnabled | Should -BeTrue
    }

    It 'should reject an invalid port when enabled' {
        Mock get_config {
            param($name, $default)
            if ($name -eq 'aria2-rpc-enabled') { return $true }
            if ($name -eq 'aria2-rpc-port') { return '70000' }
            return $default
        }

        { Test-Aria2RpcEnabled } | Should -Throw '*aria2-rpc-port*'
    }
}

Describe 'Invoke-Aria2RpcRequest' -Tag 'Scoop' {
    It 'should send the expected JSON-RPC request body' {
        Mock Invoke-RestMethod {
            param($Uri, $Method, $ContentType, $Body, $TimeoutSec, $ErrorAction)

            $payload = $Body | ConvertFrom-Json
            $Uri | Should -Be 'http://127.0.0.1:6800/jsonrpc'
            $Method | Should -Be 'Post'
            $ContentType | Should -Be 'application/json'
            $TimeoutSec | Should -Be 30
            $ErrorAction | Should -Be 'Stop'
            $payload.jsonrpc | Should -Be '2.0'
            $payload.method | Should -Be 'aria2.tellStatus'
            $payload.params[0] | Should -Be 'token:secret'
            $payload.params[1] | Should -Be 'gid-1'
            $payload.params[2][0] | Should -Be 'status'

            return @{ result = 'ok' }
        }

        Invoke-Aria2RpcRequest 'http://127.0.0.1:6800/jsonrpc' 'aria2.tellStatus' @('token:secret', 'gid-1', @('status')) | Should -Be 'ok'
    }
}

Describe 'Invoke-Aria2RpcDownloads' -Tag 'Scoop' {
    BeforeEach {
        Mock Write-Host {}
        Mock Start-Sleep {}
    }

    It 'should retry with a fresh gid when aria2 reports a gid conflict' {
        $gidAttempts = @('1111111111111111', '2222222222222222')
        $generatedGids = @()

        Mock get_config { param($name, $default) $default }
        Mock New-Aria2RpcGid {
            $generatedGid = $gidAttempts[$generatedGids.Count]
            $generatedGids += $generatedGid
            return $generatedGid
        }
        Mock Invoke-Aria2RpcRequest {
            param($RpcUrl, $Method, $Params)

            switch ($Method) {
                'aria2.addUri' {
                    if ($Params[2].gid -eq $gidAttempts[0]) {
                        throw 'aria2 RPC error 1: GID 1111111111111111 already exists.'
                    }
                    return $Params[2].gid
                }
                'aria2.tellStatus' {
                    return @{
                        status = 'complete'
                        errorCode = $null
                        errorMessage = $null
                        completedLength = '10'
                        totalLength = '10'
                        downloadSpeed = '0'
                        followedBy = @()
                    }
                }
                default { throw "Unexpected method $Method" }
            }
        }

        $result = Invoke-Aria2RpcDownloads -RpcUrl 'http://127.0.0.1:6800/jsonrpc' -Jobs @(
            @{ Uri = 'https://example.org/file.zip'; Options = @{ out = 'file.zip' } }
        )

        $result.CleanupConfirmed | Should -BeTrue
        $generatedGids | Should -Be @('1111111111111111', '2222222222222222')
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 2 -ParameterFilter { $Method -eq 'aria2.addUri' }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 1 -ParameterFilter { $Method -eq 'aria2.tellStatus' -and $Params[0] -eq '2222222222222222' }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 0 -ParameterFilter { $Method -eq 'aria2.forceRemove' }
    }

    It 'should not clean up a definitely rejected aria2.addUri request' {
        $rootGid = '3333333333333333'

        Mock get_config { param($name, $default) $default }
        Mock New-Aria2RpcGid { $rootGid }
        Mock Invoke-Aria2RpcRequest {
            param($RpcUrl, $Method, $Params)

            if ($Method -eq 'aria2.addUri') {
                $exception = [System.Exception]::new('aria2 RPC error 28: Bad/unrecognized option was given')
                $exception.Data['RejectedByAria2'] = $true
                throw $exception
            }

            throw "Unexpected method $Method"
        }

        try {
            Invoke-Aria2RpcDownloads -RpcUrl 'http://127.0.0.1:6800/jsonrpc' -Jobs @(
                @{ Uri = 'https://example.org/file.zip'; Options = @{ out = 'file.zip' } }
            )
            throw 'Expected Invoke-Aria2RpcDownloads to throw.'
        } catch {
            $_.Exception.Message | Should -Be 'aria2 RPC error 28: Bad/unrecognized option was given'
            $_.Exception.Data['CleanupConfirmed'] | Should -BeTrue
        }

        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 1 -ParameterFilter { $Method -eq 'aria2.addUri' }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 0 -ParameterFilter { $Method -eq 'aria2.tellStatus' }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 0 -ParameterFilter { $Method -eq 'aria2.forceRemove' }
    }

    It 'should use caller-assigned gids and wait for followedBy downloads to finish' {
        $rootGid = '1111111111111111'
        $childGid = '2222222222222222'
        $childPollCount = 0

        Mock get_config {
            param($name, $default)
            if ($name -eq 'aria2-rpc-secret') { return 'secret-token' }
            return $default
        }
        Mock New-Aria2RpcGid { $rootGid }
        Mock Invoke-Aria2RpcRequest {
            param($RpcUrl, $Method, $Params)

            switch ($Method) {
                'aria2.addUri' {
                    $Params[0] | Should -Be 'token:secret-token'
                    $Params[1][0] | Should -Be 'https://example.org/file.meta4'
                    $Params[2].gid | Should -Be $rootGid
                    return $rootGid
                }
                'aria2.tellStatus' {
                    $Params[0] | Should -Be 'token:secret-token'

                    if ($Params[1] -eq $rootGid) {
                        return @{
                            status = 'complete'
                            errorCode = $null
                            errorMessage = $null
                            completedLength = '12'
                            totalLength = '12'
                            downloadSpeed = '0'
                            followedBy = @($childGid)
                        }
                    }

                    if ($Params[1] -eq $childGid) {
                        $childPollCount += 1
                        if ($childPollCount -eq 1) {
                            return @{
                                status = 'active'
                                errorCode = $null
                                errorMessage = $null
                                completedLength = '50'
                                totalLength = '100'
                                downloadSpeed = '10'
                                followedBy = @()
                            }
                        }

                        return @{
                            status = 'complete'
                            errorCode = $null
                            errorMessage = $null
                            completedLength = '100'
                            totalLength = '100'
                            downloadSpeed = '0'
                            followedBy = @()
                        }
                    }

                    throw "Unexpected gid $($Params[1])"
                }
                default {
                    throw "Unexpected method $Method"
                }
            }
        }

        $result = Invoke-Aria2RpcDownloads -RpcUrl 'http://127.0.0.1:6800/jsonrpc' -Jobs @(
            @{ Uri = 'https://example.org/file.meta4'; Options = @{ out = 'file.zip' } }
        )

        $result.CleanupConfirmed | Should -BeTrue
        $childPollCount | Should -Be 2
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 1 -ParameterFilter { $Method -eq 'aria2.addUri' -and $Params[2].gid -eq $rootGid }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 1 -ParameterFilter { $Method -eq 'aria2.tellStatus' -and $Params[1] -eq $rootGid -and $Params[2] -contains 'followedBy' }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 2 -ParameterFilter { $Method -eq 'aria2.tellStatus' -and $Params[1] -eq $childGid -and $Params[2] -contains 'followedBy' }
        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 0 -ParameterFilter { $Method -eq 'aria2.forceRemove' }
    }

    It 'should report cleanup failure when unfinished RPC tasks cannot be confirmed stopped' {
        $rootGid = 'aaaaaaaaaaaaaaaa'
        $tellStatusCount = 0

        Mock get_config { param($name, $default) $default }
        Mock New-Aria2RpcGid { $rootGid }
        Mock Invoke-Aria2RpcRequest {
            param($RpcUrl, $Method, $Params)

            switch ($Method) {
                'aria2.addUri' { return $rootGid }
                'aria2.tellStatus' {
                    $tellStatusCount += 1
                    switch ($tellStatusCount) {
                        1 { throw 'timed out while polling' }
                        2 { return @{ status = 'active'; followedBy = @() } }
                        default { return @{ status = 'active' } }
                    }
                }
                'aria2.forceRemove' { throw 'forceRemove failed' }
                default { throw "Unexpected method $Method" }
            }
        }

        try {
            Invoke-Aria2RpcDownloads -RpcUrl 'http://127.0.0.1:6800/jsonrpc' -Jobs @(
                @{ Uri = 'https://example.org/file.zip'; Options = @{ out = 'file.zip' } }
            )
            throw 'Expected Invoke-Aria2RpcDownloads to throw.'
        } catch {
            $_.Exception.Message | Should -Be 'timed out while polling'
            $_.Exception.Data['CleanupConfirmed'] | Should -BeFalse
        }

        Should -Invoke -CommandName Invoke-Aria2RpcRequest -Times 1 -ParameterFilter { $Method -eq 'aria2.forceRemove' -and $Params[0] -eq $rootGid }
    }
}

Describe 'url_filename' -Tag 'Scoop' {
    It 'should extract the real filename from an url' {
        url_filename 'http://example.org/foo.txt' | Should -Be 'foo.txt'
        url_filename 'http://example.org/foo.txt?var=123' | Should -Be 'foo.txt'
    }

    It 'can be tricked with a hash to override the real filename' {
        url_filename 'http://example.org/foo-v2.zip#/foo.zip' | Should -Be 'foo.zip'
    }
}

Describe 'url_remote_filename' -Tag 'Scoop' {
    It 'should extract the real filename from an url' {
        url_remote_filename 'http://example.org/foo.txt' | Should -Be 'foo.txt'
        url_remote_filename 'http://example.org/foo.txt?var=123' | Should -Be 'foo.txt'
    }

    It 'can not be tricked with a hash to override the real filename' {
        url_remote_filename 'http://example.org/foo-v2.zip#/foo.zip' | Should -Be 'foo-v2.zip'
    }
}
