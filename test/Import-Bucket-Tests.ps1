#Requires -Version 5.1
#Requires -Modules @{ ModuleName = 'BuildHelpers'; ModuleVersion = '2.0.1' }
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }
param(
    [String] $BucketPath = $MyInvocation.PSScriptRoot
)

. "$PSScriptRoot\Scoop-00File.Tests.ps1" -TestPath $BucketPath

BeforeDiscovery {
    $bucketSubDir = 'bucket'
    $useSubDir = Test-Path -LiteralPath (Join-Path -Path $BucketPath -ChildPath $bucketSubDir) -PathType Container

    $bucketDir = if ($useSubDir) { Join-Path -Path $BucketPath -ChildPath $bucketSubDir } else { $BucketPath }
    $filesPattern = if ($useSubDir) { "$bucketSubDir/*.json" } else { '*.json' }

    if ($env:CI -eq $true) {
        Set-BuildEnvironment -Force
        $manifestFiles = @(Get-GitChangedFile -Path $bucketDir -Include $filesPattern -Commit $env:BHCommitHash)
    } else {
        $manifestFiles = (Get-ChildItem $bucketDir -Filter '*.json' -Recurse).FullName
    }
    $manifestFiles = @($manifestFiles | Where-Object { (Split-Path -Leaf $_) -ne '.scoop-migrations.json' })
}

Describe 'Manifest validates against the schema' {
    BeforeAll {
        Add-Type -Path "$PSScriptRoot\..\supporting\validator\bin\Scoop.Validator.dll"
        # Could not use backslash '\' in Linux/macOS for .NET object 'Scoop.Validator'
        $validator = New-Object Scoop.Validator("$PSScriptRoot/../schema.json", $true)
        $global:quotaExceeded = $false
    }
    if ($manifestFiles.Count -gt 0) {
        It '<_>' -TestCases $manifestFiles {
            if ($global:quotaExceeded) {
                Set-ItResult -Skipped -Because 'Schema validation limit exceeded.'
            } else {
                $file = $_ # exception handling may overwrite $_
                try {
                    $validator.Validate($file)
                    if ($validator.Errors.Count -gt 0) {
                        Write-Host "  [-] $_ has $($validator.Errors.Count) Error$(If($validator.Errors.Count -gt 1) { 's' })!" -ForegroundColor Red
                        Write-Host $validator.ErrorsAsString -ForegroundColor Yellow
                    }
                    $validator.Errors.Count | Should-Be 0
                } catch {
                    if ($_.Exception.Message -like '*The free-quota limit of 1000 schema validations per hour has been reached.*') {
                        $global:quotaExceeded = $true
                        Set-ItResult -Skipped -Because 'Schema validation limit exceeded.'
                    } else {
                        throw
                    }
                }
            }
        }
    }
}

Describe 'Manifest env_set' {
    if ($manifestFiles.Count -gt 0) {
        It 'does not read an env?: default in <_>' -TestCases $manifestFiles {
            $file = $_
            $manifest = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
            $sections = @($manifest)
            if ($manifest.PSObject.Properties['architecture']) {
                foreach ($arch in '64bit', '32bit') {
                    $section = $manifest.architecture.PSObject.Properties[$arch]
                    if ($section) { $sections += $section.Value }
                }
            }
            # an 'env?:' default keeps a value that is already there, so a reader would get the declared value instead
            $bad = @(foreach ($section in $sections) {
                    $envSet = $section.PSObject.Properties['env_set']
                    if (!$envSet) { continue }
                    $properties = @($envSet.Value.PSObject.Properties)
                    $defaults = @($properties | Where-Object { $_.Name.StartsWith('env?:') } | ForEach-Object { $_.Name.Substring(5) })
                    if (!$defaults) { continue }
                    $readers = @($properties | Where-Object { !$_.Name.StartsWith('env?:') } | ForEach-Object { [string]$_.Value })
                    if ($section.PSObject.Properties['env_add_path']) {
                        $readers += @($section.env_add_path | Where-Object { $_ } | ForEach-Object { [string]$_ })
                    }
                    foreach ($value in $readers) {
                        foreach ($match in [regex]::Matches($value, '(?i)%([^%]+)%|\$\{env:([^}]+)\}|\$env:(\w+)')) {
                            $name = @($match.Groups[1].Value, $match.Groups[2].Value, $match.Groups[3].Value) | Where-Object { $_ } | Select-Object -First 1
                            if ($name -in $defaults) { "$name in $value" }
                        }
                    }
                })
            if ($bad) {
                Write-Host "  [!] $file reads an 'env?:' default: $($bad -join ', ')" -ForegroundColor Red
            }
            $bad.Count | Should-Be 0
        }
    }
}
