# Description: Functions for creating, removing, and updating shims.

function Get-PESubsystem($filePath) {
    try {
        $fileStream = [System.IO.FileStream]::new($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read)
        $binaryReader = [System.IO.BinaryReader]::new($fileStream)

        $fileStream.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
        $peOffset = $binaryReader.ReadInt32()

        $fileStream.Seek($peOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
        $fileHeaderOffset = $fileStream.Position

        $fileStream.Seek(18, [System.IO.SeekOrigin]::Current) | Out-Null
        $fileStream.Seek($fileHeaderOffset + 0x5C, [System.IO.SeekOrigin]::Begin) | Out-Null

        return $binaryReader.ReadInt16()
    } catch {
        return -1
    } finally {
        if ($null -ne $binaryReader) { $binaryReader.Close() }
        if ($null -ne $fileStream) { $fileStream.Close() }
    }
}

function Get-PEMachine($filePath) {
    try {
        $fileStream = [System.IO.FileStream]::new($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read)
        $binaryReader = [System.IO.BinaryReader]::new($fileStream)

        $fileStream.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
        $peOffset = $binaryReader.ReadInt32()

        # Machine field is at PE signature (4 bytes) + offset 0 of COFF header
        $fileStream.Seek($peOffset + 4, [System.IO.SeekOrigin]::Begin) | Out-Null

        return $binaryReader.ReadUInt16()
    } catch {
        return 0
    } finally {
        if ($null -ne $binaryReader) { $binaryReader.Close() }
        if ($null -ne $fileStream) { $fileStream.Close() }
    }
}

function Set-PESubsystem($filePath, $targetSubsystem) {
    try {
        $fileStream = [System.IO.FileStream]::new($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
        $binaryReader = [System.IO.BinaryReader]::new($fileStream)
        $binaryWriter = [System.IO.BinaryWriter]::new($fileStream)

        $fileStream.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
        $peOffset = $binaryReader.ReadInt32()

        $fileStream.Seek($peOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
        $fileHeaderOffset = $fileStream.Position

        $fileStream.Seek(18, [System.IO.SeekOrigin]::Current) | Out-Null
        $fileStream.Seek($fileHeaderOffset + 0x5C, [System.IO.SeekOrigin]::Begin) | Out-Null

        $binaryWriter.Write([System.Int16] $targetSubsystem)
    } catch {
        return $false
    } finally {
        if ($null -ne $binaryWriter) { $binaryWriter.Close() }
        if ($null -ne $binaryReader) { $binaryReader.Close() }
        if ($null -ne $fileStream) { $fileStream.Close() }
    }
    return $true
}

function Get-AppNameFromPath($Path) {
    if ((Test-Path -LiteralPath (appsdir $false)) -and ($Path -match "$([Regex]::Escape($(Convert-Path -LiteralPath (appsdir $false))))[/\\]([^/\\]+)")) {
        $appName = $Matches[1].ToLower()
    } elseif ((Test-Path -LiteralPath (appsdir $true)) -and ($Path -match "$([Regex]::Escape($(Convert-Path -LiteralPath (appsdir $true))))[/\\]([^/\\]+)")) {
        $appName = $Matches[1].ToLower()
    } else {
        $appName = ''
    }
    return $appName
}

function Split-ShimEnvKey($Key) {
    # 'env?:NAME' is a default the body carries, 'env!:' a forced value, 'env:' a plain variable
    if ($Key -match '^env([?!]?):(.*)$') {
        [pscustomobject]@{
            Prefix     = "env$($Matches[1]):"
            Name       = $Matches[2]
            ShimScoped = [bool]$Matches[1]
            Feature    = switch ($Matches[1]) { '?' { 'env' } '!' { 'env-force' } default { $null } }
        }
    } else {
        [pscustomobject]@{ Prefix = ''; Name = $Key; ShimScoped = $false; Feature = $null }
    }
}

function Read-ShimFile($ShimPath) {
    $shim = [pscustomobject]@{ Path = $null; Arguments = @(); Cwd = $null; Elevate = $false; Env = @(); Diagnostics = @() }
    if (!(Test-Path -LiteralPath $ShimPath -PathType Leaf)) { return $shim }

    $arguments = [System.Collections.Generic.List[string]]::new()
    $env = [System.Collections.Generic.List[object]]::new()
    $diagnostics = [System.Collections.Generic.List[object]]::new()
    $report = { param($Line, $Code, $Message) $diagnostics.Add([pscustomobject]@{ Line = $Line; Code = $Code; Message = $Message }) }

    $lineNo = 0
    $pathLine = 0
    foreach ($line in Get-Content -LiteralPath $ShimPath -Encoding UTF8) {
        $lineNo++
        $line = $line.TrimEnd()
        if ($line -match '^\s*(?:#|;|//|$)') { continue }
        $i = $line.IndexOf('=')
        $key = if ($i -gt 0) { $line.Substring(0, $i).Trim() }
        if (!$key) { & $report $lineNo 'MalformedLine' 'line has no key'; continue }
        $value = $line.Substring($i + 1).TrimStart()
        switch ($key.ToLowerInvariant()) {
            'path' {
                if ($shim.Path) { & $report $pathLine 'ShadowedPath' 'a later path replaces this one' }
                $pathLine = $lineNo
                $shim.Path = $value
                if ($shim.Path.Trim('"') -match '^[\\/]') { & $report $lineNo 'InvalidPath' 'path must not start with a slash' }
            }
            'args' { $arguments.Add($value) }
            { $_ -in 'cwd', 'workdir' } { $shim.Cwd = $value }
            { $_ -in 'elevate', 'runas' } { $shim.Elevate = $value -match '^(?i:true|1|yes)$' }
            default {
                $env_key = Split-ShimEnvKey $key
                if (!$env_key.Name) { & $report $lineNo 'BareEnv' "$key names no variable"; continue }
                $env.Add([pscustomobject]@{ Name = $env_key.Name; Value = $value; Prefix = $env_key.Prefix; Feature = $env_key.Feature; Line = $lineNo })
            }
        }
    }

    $shim.Arguments = @($arguments)
    $shim.Env = @($env)
    $shim.Diagnostics = @($diagnostics)
    return $shim
}

function Get-AppNameFromShim($Shim) {
    if (!(Test-Path -LiteralPath $Shim)) {
        return ''
    }
    # only the target decides the source app; other fields may name another app
    $content = if ($Shim.EndsWith('.shim')) {
        (Read-ShimFile $Shim).Path
    } else {
        (Get-Content -LiteralPath $Shim -Encoding UTF8) -join ' '
    }
    return Get-AppNameFromPath $content
}

function Get-ShimTarget($ShimPath) {
    if ($ShimPath) {
        $isShimFile = $ShimPath.EndsWith('.shim')
        $shimTarget = if ($isShimFile) {
            ((Read-ShimFile $ShimPath).Path) -replace '^"(.*)"$', '$1'
        } else {
            ((Select-String -LiteralPath $ShimPath -Pattern '^(?:@rem|#)\s*(.*)$').Matches.Groups | Select-Object -Index 1).Value
        }
        if (!$shimTarget -and !$isShimFile) {
            $shimTarget = ((Select-String -LiteralPath $ShimPath -Pattern '[''"]([^@&]*?)[''"]' -AllMatches).Matches.Groups | Select-Object -Last 1).Value
        }
        # a path starting with a slash is rejected by the shim itself, so it names no target
        # Convert-Path binds it strictly, so the empty case the pipeline form swallowed is screened out
        $shimTargetConverted = if ($shimTarget -and (!$isShimFile -or $shimTarget -notmatch '^[\\/]')) {
            Convert-Path -LiteralPath $shimTarget -ErrorAction SilentlyContinue
        }
        if (!$shimTargetConverted -and $shimTarget -and $shimTarget.Contains('\Sysnative\')) {
            Convert-Path -LiteralPath ($shimTarget.Replace('\Sysnative\', '\System32\')) -ErrorAction SilentlyContinue
        } else {
            return $shimTargetConverted
        }
    }
}

function Rename-ShimOnConflict($Shim, $Path) {
    if (!(Test-Path -LiteralPath $Shim)) {
        return
    }
    $shim_app = Get-AppNameFromShim $Shim
    $path_app = Get-AppNameFromPath $Path
    if ($shim_app -eq $path_app) {
        return
    } else {
        if (Test-Path -LiteralPath "$Shim.$path_app" -PathType Leaf) {
            Remove-Item -LiteralPath "$Shim.$path_app" -Force -ErrorAction SilentlyContinue
        }
        Rename-Item -LiteralPath $Shim -NewName "$Shim.$shim_app" -ErrorAction SilentlyContinue
    }
    $shimname = (fname $Shim) -replace '\.shim$', '.exe'
    $filename = (fname $Path) -replace '\.shim$', '.exe'
    warn "Overwriting shim ('$shimname' -> '$filename')$(if ($shim_app) { ' installed from ' + $shim_app })"
}

function New-Shim($Path, $Global, $Name, $Arg, $Env) {
    if (!(Test-Path -LiteralPath $Path)) { abort "Can't shim '$(fname $Path)': couldn't find '$Path'." }
    $abs_shimdir = ensure (shimdir $Global)
    Add-Path -Path $abs_shimdir -Global:$Global
    if (!$Name) { $Name = strip_ext (fname $Path) }

    $shim = "$abs_shimdir\$($Name.tolower())"

    # convert to relative path
    $resolved_path = Convert-Path -LiteralPath $Path
    Push-Location $abs_shimdir
    $relative_path = Resolve-Path -LiteralPath $resolved_path -Relative
    Pop-Location

    if ($Path -match '\.(exe|com)$') {
        # for programs with no awareness of any shell
        Rename-ShimOnConflict "$shim.shim" $Path
        $template = Get-ShimTemplate
        Copy-Item -LiteralPath $template "$shim.exe" -Force

        Write-Output "path = `"$resolved_path`"" | Out-UTF8File "$shim.shim"
        $argLines = @($Arg) | Where-Object { $_ } | ForEach-Object { "args = $_" }
        $envLines = @($Env | Where-Object { $_ } | ForEach-Object { '{0}{1} = {2}' -f $_.Prefix, $_.Name, $_.Value })
        if ($argLines -or $envLines) {
            (@($argLines) + @($envLines) -join "`r`n") | Out-UTF8File "$shim.shim" -Append
        }

        $target_subsystem = Get-PESubsystem $resolved_path
        if ($target_subsystem -eq 2) {
            # we only want to make shims GUI
            Write-Output "Making $shim.exe a GUI binary."
            Set-PESubsystem "$shim.exe" $target_subsystem | Out-Null
        }
    } elseif ($Path -match '\.(bat|cmd)$') {
        # shim .bat, .cmd so they can be used by programs with no awareness of PSH
        Rename-ShimOnConflict "$shim.cmd" $Path
        @(
            "@rem $resolved_path",
            "@`"$resolved_path`" $Arg %*"
        ) -join "`r`n" | Out-UTF8File "$shim.cmd"

        Rename-ShimOnConflict $shim $Path
        @(
            "#!/bin/sh",
            "# $resolved_path",
            "MSYS2_ARG_CONV_EXCL=/C cmd.exe /C `"$resolved_path`" $Arg `"$@`""
        ) -join "`n" | Out-UTF8File $shim -NoNewLine
    } elseif ($Path -match '\.ps1$') {
        # if $Path points to another drive resolve-path prepends .\ which could break shims
        Rename-ShimOnConflict "$shim.ps1" $Path
        $ps1text = if ($relative_path -match '^(\.\\)?\w:.*$') {
            @(
                "# $resolved_path",
                "`$path = `"$Path`"",
                "if (`$MyInvocation.ExpectingInput) { `$input | & `$path $Arg @args } else { & `$path $Arg @args }",
                "exit `$LASTEXITCODE"
            )
        } else {
            @(
                "# $resolved_path",
                "`$path = Join-Path `$PSScriptRoot `"$relative_path`"",
                "if (`$MyInvocation.ExpectingInput) { `$input | & `$path $Arg @args } else { & `$path $Arg @args }",
                "exit `$LASTEXITCODE"
            )
        }
        $ps1text -join "`r`n" | Out-UTF8File "$shim.ps1"

        # make ps1 accessible from cmd.exe
        Rename-ShimOnConflict "$shim.cmd" $Path
        @(
            "@rem $resolved_path",
            "@echo off",
            "where /q pwsh.exe",
            "if %errorlevel% equ 0 (",
            "    pwsh -noprofile -ex unrestricted -file `"$resolved_path`" $Arg %*",
            ") else (",
            "    powershell -noprofile -ex unrestricted -file `"$resolved_path`" $Arg %*",
            ")"
        ) -join "`r`n" | Out-UTF8File "$shim.cmd"

        Rename-ShimOnConflict $shim $Path
        @(
            "#!/bin/sh",
            "# $resolved_path",
            "if command -v pwsh.exe > /dev/null 2>&1; then",
            "    pwsh.exe -noprofile -ex unrestricted -file `"$resolved_path`" $Arg `"$@`"",
            "else",
            "    powershell.exe -noprofile -ex unrestricted -file `"$resolved_path`" $Arg `"$@`"",
            "fi"
        ) -join "`n" | Out-UTF8File $shim -NoNewLine
    } elseif ($Path -match '\.jar$') {
        Rename-ShimOnConflict "$shim.cmd" $Path
        @(
            "@rem $resolved_path",
            "@pushd $(Split-Path $resolved_path -Parent)",
            "@java -jar `"$resolved_path`" $Arg %*",
            "@popd"
        ) -join "`r`n" | Out-UTF8File "$shim.cmd"

        Rename-ShimOnConflict $shim $Path
        @(
            "#!/bin/sh",
            "# $resolved_path",
            "if [ `$WSL_INTEROP ]",
            'then',
            "  cd `$(wslpath -u '$(Split-Path $resolved_path -Parent)')",
            'else',
            "  cd `$(cygpath -u '$(Split-Path $resolved_path -Parent)')",
            'fi',
            "java.exe -jar `"$resolved_path`" $Arg `"$@`""
        ) -join "`n" | Out-UTF8File $shim -NoNewLine
    } elseif ($Path -match '\.py$') {
        Rename-ShimOnConflict "$shim.cmd" $Path
        @(
            "@rem $resolved_path",
            "@python `"$resolved_path`" $Arg %*"
        ) -join "`r`n" | Out-UTF8File "$shim.cmd"

        Rename-ShimOnConflict $shim $Path
        @(
            '#!/bin/sh',
            "# $resolved_path",
            "python.exe `"$resolved_path`" $Arg `"$@`""
        ) -join "`n" | Out-UTF8File $shim -NoNewLine
    } else {
        Rename-ShimOnConflict "$shim.cmd" $Path
        $quoted_arg = if ($Arg.Count -gt 0) { $Arg | ForEach-Object { "`"$_`"" } }
        @(
            "@rem $resolved_path",
            '@echo off',
            'bash -c "command -v wslpath >/dev/null"',
            'if %errorlevel% equ 0 (',
            "  bash `"`$(wslpath -u '$resolved_path')`" $quoted_arg %*",
            ') else (',
            "  set args=$quoted_arg %*",
            '  setlocal enabledelayedexpansion',
            '  if not "!args!"=="" set args=!args:"=""!',
            "  bash -c `"`$(cygpath -u '$resolved_path') !args!`"",
            ')'
        ) -join "`r`n" | Out-UTF8File "$shim.cmd"

        Rename-ShimOnConflict $shim $Path
        @(
            '#!/bin/sh',
            "# $resolved_path",
            "if [ `$WSL_INTEROP ]",
            'then',
            "  `"`$(wslpath -u '$resolved_path')`" $Arg `"$@`"",
            'else',
            "  `"`$(cygpath -u '$resolved_path')`" $Arg `"$@`"",
            'fi'
        ) -join "`n" | Out-UTF8File $shim -NoNewLine
    }
}

function Get-ShimTemplate {
    <#
    .SYNOPSIS
        Get the resolved path to the shim.exe template
    .PARAMETER Source
        A package name, or empty for the template shipped with Scoop.
        Omitted means the 'shim' setting decides.
    #>
    param(
        [AllowEmptyString()]
        [string] $Source
    )
    # omitted falls back to the setting
    if (!$PSBoundParameters.ContainsKey('Source')) { $Source = get_config SHIM }
    if (!$script:shimWarned) { $script:shimWarned = @{} }
    $key = "$Source"
    $warn = !$script:shimWarned.ContainsKey($key)
    $system = Get-SystemArchitecture
    $architecture = switch ($system) {
        'arm64' { 'arm64' }
        '64bit' { 'x64' }
        '32bit' { 'x86' }
        default { abort "Cannot tell which shim architecture to use (system reports '$system')." }
    }
    $builtin = "$PSScriptRoot\..\supporting\shims\$architecture\shim.exe"
    if ($Source) {
        foreach ($scope in $false, $true) {
            $template = "$(currentdir $Source $scope)\shim.exe"
            if (Test-Path -LiteralPath $template -PathType Leaf) {
                # shim package must provide a template for the correct architecture
                if ((Get-PEMachine $template) -eq (Get-PEMachine $builtin)) { return $template }
                if ($warn) {
                    warn "'$Source' provides a shim for another architecture - using the builtin one."
                    $script:shimWarned[$key] = $true
                }
                return $builtin
            }
        }
        if ($warn) {
            . "$PSScriptRoot\versions.ps1" # Select-CurrentVersion
            . "$PSScriptRoot\manifest.ps1" # parse_json
            if (installed $Source) {
                warn "'$Source' is not a shim package - falling back to the builtin one."
            } else {
                warn "'$Source' is not installed - falling back to the builtin one."
            }
            # TODO: delete this region together with the supporting\shims\<lane>\ directories,
            # whose .to_be_removed marker says the same. 'shim' used to name one of the three
            # lanes bundled in the tree, and those lanes ship as packages now.
            #region shim lanes that are no longer bundled
            $lanes = @{
                '71'      = 'scoop-shim-cpp'
                'kiennq'  = 'scoop-shim-kiennq'
                'scoopcs' = 'scoop-shim-cs'
            }
            if ($lanes.ContainsKey($Source)) {
                warn "'$Source' is no longer a builtin shim source, you can restore it by installing and configuring to '$($lanes[$Source])':"
                warn "    scoop install $($lanes[$Source])"
                warn "    scoop config shim $($lanes[$Source])"
            }
            #endregion shim lanes that are no longer bundled
            $script:shimWarned[$key] = $true
        }
    }
    $builtin
}

function Update-ShimInstance {
    <#
    .SYNOPSIS
        Update shim instances to use the given template
    .PARAMETER Template
        The resolved path to the shim.exe template
    .PARAMETER Instance
        List of shim instances to update, all shims will be updated if undefined
    .PARAMETER Global
        Flag to manipulate shims of global installs
    #>
    param(
        [string] $Template,
        [string[]] $Instance,
        [Nullable[bool]] $Global
    )
    if (!$Template) { $Template = Get-ShimTemplate }
    if ($null -eq $Global) {
        Update-ShimInstance $Template $Instance $false
        if (is_admin) { Update-ShimInstance $Template $Instance $true }
        return
    }
    $shimDir = shimdir $Global
    if (!(Test-Path -LiteralPath $Template) -or !(Test-Path -LiteralPath $shimDir)) { return }
    if ($Global -and !(is_admin)) { abort 'you need admin rights to update global shims' }

    $shims = Get-ChildItem -LiteralPath $shimDir -Filter '*.shim' -ErrorAction SilentlyContinue
    if ($Instance) {
        $shims = $shims | Where-Object { $_.BaseName -in $Instance }
    }

    $scope = if ($Global) { ' (global)' } else { '' }
    Write-Host "Updating shim(s)$scope$(if ($Instance) { " for $($Instance -join ', ')" })... " -NoNewline

    # System32 was once stored as Sysnative; nothing writes it any more, so a stored one is stale
    $sysnative = [System.IO.Path]::Combine($env:SystemRoot, 'Sysnative')
    $migrate = [System.Environment]::Is64BitOperatingSystem

    Get-ChildItem -LiteralPath $shimDir -Filter '*.oldshim' -File -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue

    $skipped = @()
    $updated = @()
    $features = @((Get-ShimFeatures $Template).Features)
    $shims | ForEach-Object {
        $name = $_.BaseName
        $dest = "$shimDir\$name.exe"
        if (!(Test-Path -LiteralPath $dest)) { return }
        $oldSubsystem = Get-PESubsystem $dest
        try {
            Copy-Item -LiteralPath $Template -Destination $dest -Force -ErrorAction Stop
        } catch {
            $aside = "$name.exe.$([DateTime]::UtcNow.Ticks).oldshim"
            try {
                Rename-Item -LiteralPath $dest -NewName $aside -Force -ErrorAction Stop
                Copy-Item -LiteralPath $Template -Destination $dest -ErrorAction Stop
            } catch {
                if (!(Test-Path -LiteralPath $dest) -and (Test-Path -LiteralPath "$shimDir\$aside")) {
                    Rename-Item -LiteralPath "$shimDir\$aside" -NewName "$name.exe" -Force -ErrorAction SilentlyContinue
                }
                $skipped += $name
                return
            }
        }
        $updated += $name
        # saved descriptions are restored later, so they migrate too
        if ($migrate) {
            $files = @(Get-Item -LiteralPath $_.FullName) + @(Get-ChildItem -LiteralPath $shimDir -Filter "$name.shim.*" -File -ErrorAction SilentlyContinue)
            foreach ($file in $files) {
                $lines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8)
                if ($lines[0] -like "*$sysnative\*") {
                    $stamp = $file.LastWriteTimeUtc
                    $lines[0] = $lines[0].Replace($sysnative, "$env:SystemRoot\System32")
                    ($lines -join "`r`n") | Out-UTF8File -FilePath $file.FullName -NoNewline
                    # the newest description is the one restored, so the rewrite must not move it to the front
                    [IO.File]::SetLastWriteTimeUtc($file.FullName, $stamp)
                }
            }
        }
        # the fresh copy lost the GUI flag; keep the old one when the target is unreadable
        $subsystem = Get-PESubsystem (Get-ShimTarget $_.FullName)
        if ($subsystem -lt 0) { $subsystem = $oldSubsystem }
        if ($subsystem -eq 2) {
            Set-PESubsystem $dest 2 | Out-Null
        }
    }

    Write-Host 'Done.' -ForegroundColor Green
    if ($skipped) {
        warn "Skipped $($skipped.Count) shim(s): $($skipped -join ', ')"
        warn "Run 'scoop shim update <shim(s)>' again to retry."
    }
    # a body with every feature a line can need loses nothing, and only a reset puts a lost variable back
    $lost = @('env', 'env-force', 'expand', 'dp0') | Where-Object { $features -notcontains $_ }
    if (!$lost) { return }
    $stale = @(Get-ShimStaleApp $shimDir $updated $features | Where-Object { $_.App })
    $dp0Stale = @($stale | Where-Object Dp0 | ForEach-Object App | Select-Object -Unique)
    $resetStale = @($stale | Where-Object Reset | ForEach-Object App | Select-Object -Unique)
    if ($dp0Stale) {
        warn "This body cannot read the '%~dp0' env lines of '$($dp0Stale -join "', '")'. Select a shim body with 'dp0' support or replace '%~dp0' with '`$dir' in the manifest."
    }
    if ($resetStale) {
        warn "This body cannot read the env lines of '$($resetStale -join "', '")'. Run 'scoop reset <app>' to set those variables in the environment."
    }
}

# get target, name, arguments for shim
function Get-ShimDefinition($Item) {
    if ($Item -is [array]) { return $Item }
    return $Item, (strip_ext (fname $Item)), $null
}

function Expand-ShimEnvValue($Value, $Version, $Dir, $PersistDir, $Known = $null) {
    # a manifest may name the directories Scoop put something in; nothing here runs an expression it wrote
    $pattern = '\$\(appdir\s+(?<app>[\w.-]+)(?<scope>\s+\$global)?\s*\)|\$(?:\{(?<braced>dir|persist_dir|version|scoopdir|env:[^}]+)\}|(?<plain>dir|persist_dir|version|scoopdir)\b|(?<env>env:\w+))'
    $references = [regex]::Matches([string]$Value, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (!$references.Count) { return $Value }

    $builder = New-Object System.Text.StringBuilder
    $offset = 0
    foreach ($reference in $references) {
        $null = $builder.Append($Value.Substring($offset, $reference.Index - $offset))
        if ($reference.Groups['app'].Success) {
            $peer = $reference.Groups['app'].Value
            if ($reference.Groups['scope'].Success) {
                # the peer sits beside this app, so '$Dir' already carries the scope
                $apps = Split-Path (Split-Path $Dir -Parent) -Parent
                $replacement = if ((Split-Path $apps -Leaf) -eq 'apps') { Join-Path $apps $peer } else { appdir $peer $false }
            } else {
                # without '$global' the manifest names the user scope, whichever one this install uses
                $replacement = appdir $peer $false
            }
        } else {
            $name = if ($reference.Groups['braced'].Success) { $reference.Groups['braced'].Value } elseif ($reference.Groups['plain'].Success) { $reference.Groups['plain'].Value } else { $reference.Groups['env'].Value }
            $replacement = switch -Regex ($name) {
                '^dir$' { $Dir; break }
                '^persist_dir$' { $PersistDir; break }
                '^version$' { $Version; break }
                '^scoopdir$' { $scoopdir; break }
                '^env:' {
                    $variable = $name.Substring(4)
                    # a value this manifest declares beats whatever the shell happens to hold
                    if ($Known -and $Known.ContainsKey($variable)) { $Known[$variable] }
                    else { [Environment]::GetEnvironmentVariable($variable) }
                    break
                }
            }
        }
        if ($null -eq $replacement) { $replacement = '' }
        $null = $builder.Append([string]$replacement)
        $offset = $reference.Index + $reference.Length
    }
    $null = $builder.Append($Value.Substring($offset))
    return $builder.ToString()
}

function Get-ShimEnvReferences($Raw, [switch]$Percent) {
    # only '%NAME%' is left for the body to expand at run time; the other forms are resolved here
    $pattern = if ($Percent) { '%([^%]+)%' } else { '(?i)\$\{env:([^}]+)\}|\$env:(\w+)|%([^%]+)%' }
    $raw = if ($Percent) { [string]$Raw -replace '(?i)%~dp0', '' } else { [string]$Raw }
    foreach ($reference in [regex]::Matches($raw, $pattern)) {
        if ($Percent) { $reference.Groups[1].Value }
        elseif ($reference.Groups[1].Success) { $reference.Groups[1].Value }
        elseif ($reference.Groups[2].Success) { $reference.Groups[2].Value }
        else { $reference.Groups[3].Value }
    }
}

function Get-ShimEnvSet($Manifest, $Arch, $dir, $persist_dir, $Version = $null, $Global = $false) {
    $env_set = arch_specific 'env_set' $Manifest $Arch
    if ($null -eq $Version) { $Version = $Manifest.version }
    if (!$env_set) { return }
    # declaration order, which is the order the lines apply in
    $entries = @($env_set.PSObject.Properties | ForEach-Object {
            $env_key = Split-ShimEnvKey $_.Name
            [pscustomobject]@{
                Prefix     = $env_key.Prefix
                Name       = $env_key.Name
                Value      = $null
                Raw        = $_.Value
                ShimScoped = $env_key.ShimScoped
                Feature    = $env_key.Feature
            }
        })
    # resolved from the manifest's own declarations in dependency order, so what a value reads never depends on what the shell holds
    $known = @{}
    foreach ($entry in @(Get-ShimEnvOrder $entries)) {
        $entry.Value = Expand-ShimEnvValue $entry.Raw $Version $dir $persist_dir $known
        $known[$entry.Name] = Get-ShimEnvApplied $entry $Global
    }
    return $entries
}

# a default yields to a value that is already there
function Get-ShimEnvApplied($Entry, $Global) {
    $stored = if ($Entry.Prefix -eq 'env?:') { Get-ShimEnvStored $Entry.Name $Global }
    if ($stored) { $stored } else { $Entry.Value }
}

# the value that already holds this name, if one does; the user scope wins over the machine one, as it does for the app
function Get-ShimEnvStored($Name, $Global) {
    $stored = @(if ($Global) {
            Get-EnvVar -Name $Name -Global:$true
        } else {
            Get-EnvVar -Name $Name -Global:$false
            Get-EnvVar -Name $Name -Global:$true
            [Environment]::GetEnvironmentVariable($Name)
        }) | Where-Object { $_ }
    return $stored | Select-Object -First 1
}

# the body expands '%VAR%' and then strips wrapping quotes, so a value that renders quoted does not survive there
function Test-ShimEnvRendersQuoted($Entry, $Known) {
    $rendered = [string]$Entry.Value
    # bounded, so two names that point at each other cannot keep expanding
    for ($pass = 0; $pass -lt 4 -and $rendered -match '%[^%]+%'; $pass++) {
        $before = $rendered
        $rendered = [regex]::Replace($before, '(?i)%([^%]+)%', {
                param($match)
                $name = $match.Groups[1].Value
                if ($Known.ContainsKey($name)) { $Known[$name] } else { [Environment]::GetEnvironmentVariable($name) }
            })
        if ($rendered -eq $before) { break }
    }
    return $rendered -match '^"[\s\S]*"$'
}

# a shim reads its '.shim' file only when the body drives it; any other form gets a wrapper script that reads none
function Test-ShimCarriesEnv($Bins) {
    if (!$Bins) { return $false }
    foreach ($bin in $Bins) {
        if ((Get-ShimDefinition $bin)[0] -notmatch '\.(exe|com)$') { return $false }
    }
    return $true
}

# $null when the body reads the line as written, otherwise why it cannot
function Get-ShimEnvUnresolved($Entry, $Features) {
    $feature = if ($Entry.Feature) { $Entry.Feature } else { 'env' }
    if ($Features -notcontains $feature) { return "the shim body cannot read '$feature' lines" }
    # '%~dp0' and '%VAR%' are the body's to resolve, and each needs its own feature
    if ($Entry.Value -match '%~dp0' -and $Features -notcontains 'dp0') { return "the shim body cannot resolve '%~dp0'" }
    # two markers read as one '%VAR%' reference, so they go before that test
    if (($Entry.Value -replace '(?i)%~dp0', '') -match '%[^%]+%' -and $Features -notcontains 'expand') { return "the shim body cannot expand '%VAR%'" }
    return $null
}

function Get-ShimEnvOrder($Entries, [switch]$DependentsFirst) {
    $pending = @($Entries)
    $ordered = @()
    while ($pending) {
        $pendingNames = @($pending | ForEach-Object { $_.Name })
        $ready = @(foreach ($entry in $pending) {
                $dependencies = @(Get-ShimEnvReferences $entry.Raw | Where-Object { $_ -ne $entry.Name -and $_ -in $pendingNames })
                if (!$dependencies) { $entry }
            })
        if (!$ready) {
            warn "Circular env_set references: $(@($pending.Name) -join ', ')."
            $ordered += $pending
            break
        }
        $ordered += $ready
        $readyNames = @($ready | ForEach-Object { $_.Name })
        $pending = @($pending | Where-Object { $_.Name -notin $readyNames })
    }
    if ($DependentsFirst) { [array]::Reverse($ordered) }
    return $ordered
}

function Get-ShimEnvSplit($Manifest, $Arch, $dir, $persist_dir, $Version = $null, $Global = $false) {
    $entries = @(Get-ShimEnvSet $Manifest $Arch $dir $persist_dir $Version $Global)
    $shim = @()
    $env = @()
    if ($entries) {
        $features = @((Get-ShimFeatures (Get-ShimTemplate)).Features)
        $bins = @(arch_specific 'bin' $Manifest $Arch | Where-Object { $_ })
        $carries = Test-ShimCarriesEnv $bins
        # only a '%VAR%' the body expands at run time needs its target in the environment
        $referenced = @(foreach ($entry in $entries) {
                Get-ShimEnvReferences $entry.Raw -Percent | Where-Object { $_ -ne $entry.Name }
            })
        $dp0Names = @($entries | Where-Object { $_.Value -match '%~dp0' } | ForEach-Object { $_.Name })
        $dp0Dependencies = @(foreach ($entry in $entries) {
                Get-ShimEnvReferences $entry.Raw | Where-Object { $_ -ne $entry.Name -and $_ -in $dp0Names } | ForEach-Object { "$($entry.Name) -> $_" }
            })
        if ($dp0Dependencies) {
            abort "env_set cannot reference a shim-only '%~dp0' value: $($dp0Dependencies -join ', '). Use a literal '`$dir' path instead."
        }

        $effective = @{}
        foreach ($entry in $entries) { $effective[$entry.Name] = Get-ShimEnvApplied $entry $Global }
        $unsafeNames = @($entries | Where-Object { $_.Value -match '[\r\n"]' -or ($_.Value -and $_.Value -ne $_.Value.Trim()) -or (Test-ShimEnvRendersQuoted $_ $effective) } | ForEach-Object { $_.Name })
        foreach ($entry in $entries) {
            $unresolved = if ($entry.Feature) { Get-ShimEnvUnresolved $entry $features }
            $fallback = if (!$entry.Feature) { 'it carries no shim prefix' }
            elseif (!$carries) { 'no bin of this manifest runs through a shim' }
            elseif ($unresolved) { $unresolved }
            elseif ($entry.Name -in $referenced) { 'another entry reads its value first' }
            elseif ($entry.Name -in $unsafeNames) { 'a shim line cannot carry its value' }
            if ($fallback) {
                $env += ($entry | Add-Member -NotePropertyName Fallback -NotePropertyValue $fallback -PassThru)
            } else {
                $shim += $entry
            }
        }
        $env = @(Get-ShimEnvOrder $env)
    }
    [pscustomobject]@{ Shim = $shim; Env = $env }
}

function Get-ShimStaleApp($ShimDir, $Names, $Features) {
    foreach ($name in $Names) {
        $files = @("$ShimDir\$name.shim") + @(Get-ChildItem -LiteralPath $ShimDir -Filter "$name.shim.*" -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        foreach ($file in $files) {
            if (!(Test-Path -LiteralPath $file)) { continue }
            $unread = @((Read-ShimFile $file).Env | Where-Object { Get-ShimEnvUnresolved $_ $Features })
            if ($unread) {
                [pscustomobject]@{
                    App   = Get-AppNameFromShim $file
                    Dp0   = [bool]($unread | Where-Object { $_.Value -match '%~dp0' })
                    Reset = [bool]($unread | Where-Object { $_.Value -notmatch '%~dp0' })
                }
            }
        }
    }
}

# a '%~dp0' value names a directory only a shim resolves, so the environment cannot hold it
function Test-ShimEnvWritable($Entry) {
    return $Entry.Value -notmatch '%~dp0'
}

function Set-ShimEnvEntry($Entry, $Global) {
    $name = $Entry.Name
    if (!(Test-ShimEnvWritable $Entry)) {
        $why = if ($Entry.Fallback) { $Entry.Fallback } else { "its value uses '%~dp0', which only a shim can resolve" }
        warn "'$name' stays out of the environment: $why."
        return $false
    }
    # a machine value serves every user; a user or session value is the installer's own
    if ($Entry.Prefix -eq 'env?:' -and (Get-ShimEnvStored $name $Global)) {
        warn "'$name' keeps the value it already has."
        return $false
    }
    Write-Host "Setting $(if ($Global) { 'system' } else { 'user' }) environment variable: $([char]0x1b)[34m$name$([char]0x1b)[0m = $([char]0x1b)[35m$($Entry.Value)$([char]0x1b)[0m"
    # '%VAR%' is stored as written: the registry expands it at process start, which keeps a chain alive
    Set-EnvVar -Name $name -Value $Entry.Value -Global:$Global
    # the session copy is read as it stands, so it has to hold the expanded text
    $sessionValue = [Environment]::ExpandEnvironmentVariables($Entry.Value)
    Set-Content "env:\$name" $sessionValue
    [PSCustomObject]@{ Value = $Entry.Value; SessionValue = $sessionValue }
}

function Remove-ShimEnvEntry($Entry, $Global, $InstallInfo) {
    $record = $null
    $records = $InstallInfo.env_installed
    if ($null -ne $records) {
        if ($Entry.Name -notin $records.PSObject.Properties.Name) { return $false }
        $record = $records.PSObject.Properties[$Entry.Name].Value
    }
    $value = if ($record) { $record.Value } else { $Entry.Value }
    # a value that differs only by case is someone else's
    if ((Get-EnvVar -Name $Entry.Name -Global:$Global) -cne $value) { return $false }
    Set-EnvVar -Name $Entry.Name -Value $null -Global:$Global
    $sessionValue = if ($record) { $record.SessionValue } else { [Environment]::ExpandEnvironmentVariables($Entry.Value) }
    if ((Get-Item "env:\$($Entry.Name)" -ErrorAction SilentlyContinue).Value -ceq $sessionValue) {
        Remove-Item "env:\$($Entry.Name)" -ErrorAction SilentlyContinue
    }
    return $true
}

function New-ShimFromManifest($Manifest, $Dir, $Global, $Arch, $PersistDir = $null, $Version = $null) {
    $shims = @(arch_specific 'bin' $Manifest $Arch | Where-Object { $_ -ne $null })
    if (!$shims) { return }
    # the source is checked before the shims are created, so a bad one warns once
    $null = Get-ShimTemplate
    $env = @((Get-ShimEnvSplit $Manifest $Arch $Dir $PersistDir $Version $Global).Shim)
    $shims | ForEach-Object {
        $target, $name, $arg = Get-ShimDefinition $_
        Write-Output "Creating shim for '$name'."

        if (Test-Path -LiteralPath "$Dir\$target" -PathType leaf) {
            $bin = "$Dir\$target"
        } elseif (Test-Path -LiteralPath $target -PathType leaf) {
            $bin = $target
        } elseif ($original_dir -and (Test-Path -LiteralPath "$original_dir\$target" -PathType leaf)) {
            $bin = "$original_dir\$target"
        } else {
            $bin = (Get-CommandLiteral $target @('Application', 'ExternalScript')).Source
        }
        if (!$bin) { abort "Can't shim '$target': File doesn't exist." }

        New-Shim $bin $Global $name (substitute $arg @{ '$dir' = $Dir; '$original_dir' = $original_dir; '$persist_dir' = $persist_dir }) $env
    }
}

# bucket manifests call these, and Invoke-HookScript replays the copy already saved on disk
function shim($path, $global, $name, $arg) {
    Show-DeprecatedWarning $MyInvocation 'New-Shim'
    New-Shim @PSBoundParameters
}

function rm_shim($name, $shimdir, $app) {
    Show-DeprecatedWarning $MyInvocation 'Remove-Shim'
    Remove-Shim @PSBoundParameters
}

function Remove-Shim($Name, $ShimDir, $App) {
    '', '.shim', '.cmd', '.ps1' | ForEach-Object {
        $shimPath = "$ShimDir\$Name$_"
        $altShimPath = "$shimPath.$App"
        if ($App -and (Test-Path -LiteralPath $altShimPath -PathType Leaf)) {
            Write-Output "Removing shim '$Name$_.$App'."
            Remove-Item -LiteralPath $altShimPath
        } elseif (Test-Path -LiteralPath $shimPath -PathType Leaf) {
            Write-Output "Removing shim '$Name$_'."
            Remove-Item -LiteralPath $shimPath
            $shimName = fname $shimPath
            $wrapperTokens = @('shim', 'exe', 'cmd', 'ps1', 'bat')
            # a saved file of another wrapper (tool.ps1.first) carries that wrapper after the name
            $oldShims = Get-ChildItem -LiteralPath $ShimDir -Filter "$shimName.*" -File |
                Where-Object { $_.Name.Substring($shimName.Length + 1).Split('.')[0] -notin $wrapperTokens }
            if ($null -eq $oldShims) {
                if (($_ -eq '.shim') -and (Test-Path -LiteralPath "$ShimDir\$Name.exe" -PathType Leaf)) {
                    Write-Output "Removing shim '$Name.exe'."
                    Remove-Item -LiteralPath "$ShimDir\$Name.exe"
                }
            } else {
                ($oldShims | Sort-Object -Property LastWriteTimeUtc)[-1] | Rename-Item -NewName { $shimName }
            }
        }
    }
}

function Remove-ShimFromManifest($App, $Manifest, $Global, $Arch) {
    $shims = @(arch_specific 'bin' $Manifest $Arch)

    $shims | Where-Object { $_ -ne $null } | ForEach-Object {
        $target, $name, $null = Get-ShimDefinition $_
        $ShimDir = shimdir $Global

        Remove-Shim $name $ShimDir $App
    }
}

function Get-ShimFeatures($ExePath) {
    $body = [pscustomobject]@{ Version = $null; Features = @() }
    if (!(Test-Path -LiteralPath $ExePath -PathType Leaf)) { return $body }
    $versionInfo = (Get-Item -LiteralPath $ExePath).VersionInfo
    if ($versionInfo.Comments -match 'Features:\s*(.*)$') {
        $body.Features = @($Matches[1].Trim() -split '\s+' | Where-Object { $_ })
        $body.Version = if ($versionInfo.ProductVersion) { $versionInfo.ProductVersion } else { $versionInfo.FileVersion }
    }
    return $body
}

function Resolve-ShimValue($Value, $Dp0Dir, $Features, [switch]$Raw) {
    if ($Dp0Dir -and $Features -contains 'dp0') {
        $Value = $Value -replace '(?i)%~dp0', ($Dp0Dir.TrimEnd('\') + '\').Replace('$', '$$')
    }
    if ($Raw) { return $Value }
    if ($Features -contains 'expand') { $Value = [Environment]::ExpandEnvironmentVariables($Value) }
    return $Value -replace '^"(.*)"$', '$1'
}

function Get-ShimBodyHash($Path) {
    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -lt 0x40) { return $null }
        # Set-PESubsystem flips the subsystem field of a GUI shim, which is still the same body
        $subsystem = [BitConverter]::ToInt32($bytes, 0x3C) + 92
        if ($subsystem + 1 -lt $bytes.Length) {
            $bytes[$subsystem] = 0
            $bytes[$subsystem + 1] = 0
        }
        $stream = [IO.MemoryStream]::new($bytes, $false)
        try { return (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash } finally { $stream.Dispose() }
    } catch {
        return $null
    }
}

function Get-ShimInfo($ShimPath, [switch]$Detailed) {
    $info = [Ordered]@{}
    $info.Name = strip_ext (fname $ShimPath)
    $info.Path = $ShimPath -replace 'shim$', 'exe'
    $shim = if ($ShimPath.EndsWith('.shim')) { Read-ShimFile $ShimPath }
    $info.Source = $(if ($shim) { Get-AppNameFromPath $shim.Path } else { Get-AppNameFromShim $ShimPath }) -replace '^$', 'External'
    $info.Type = if ($ShimPath.EndsWith('.ps1')) { 'ExternalScript' } else { 'Application' }
    if ($shim) {
        $info.Target = $shim.Path -replace '^"(.*)"$', '$1'
        if ($shim.Arguments) { $info.Args = $shim.Arguments -join ' ' }
        if ($shim.Cwd) { $info.Cwd = $shim.Cwd -replace '^"(.*)"$', '$1' }
        $info.Elevate = $shim.Elevate
        if ($shim.Env) {
            $info.Env = @($shim.Env | ForEach-Object { '{0}{1} = {2}' -f $_.Prefix, $_.Name, ($_.Value -replace '^"(.*)"$', '$1') }) -join "`n"
        }
        $diagnostics = @($shim.Diagnostics | ForEach-Object { 'line {0}: {1}' -f $_.Line, $_.Message })
        if ($diagnostics) { $info.Diagnostics = $diagnostics -join '; ' }
        if ($Detailed) {
            $body = Get-ShimFeatures $info.Path
            $bodyHash = if (Test-Path -LiteralPath $info.Path) { Get-ShimBodyHash $info.Path }
            $source = get_config SHIM
            $packageHash = if ($source) { Get-ShimBodyHash (Get-ShimTemplate) }
            $origin = if (!$bodyHash) { 'custom' } elseif ($bodyHash -eq (Get-ShimBodyHash (Get-ShimTemplate -Source ''))) { 'bundled' } elseif ($bodyHash -eq $packageHash) { $source } else { 'custom' }
            $info.Body = '{0} ({1})' -f $(if ($body.Version) { $body.Version } else { 'unknown' }), $origin
            $info.Features = if ($body.Features) { $body.Features -join ' ' } else { 'unknown' }
            if ($body.Features -contains 'expand' -or $body.Features -contains 'dp0') {
                if ($shim.Path) { $info.Target = Resolve-ShimValue $shim.Path (Split-Path -Parent $ShimPath) $body.Features }
                $targetDir = if ($info.Target) {
                    $full = if ($info.Target -match '^(?:[A-Za-z]:|[\\/])') { $info.Target } else { Join-Path (Split-Path -Parent $ShimPath) $info.Target }
                    Split-Path -Parent ([IO.Path]::GetFullPath($full))
                }
                if ($shim.Arguments) { $info.Args = Resolve-ShimValue ($shim.Arguments -join ' ') $targetDir $body.Features -Raw }
                if ($shim.Cwd) { $info.Cwd = Resolve-ShimValue $shim.Cwd $targetDir $body.Features }
                if ($shim.Env) {
                    $info.Env = @($shim.Env | ForEach-Object { '{0}{1} = {2}' -f $_.Prefix, $_.Name, (Resolve-ShimValue $_.Value $targetDir $body.Features) }) -join "`n"
                }
            }
        }
    }
    $shimName = fname $ShimPath
    $altShims = Get-ChildItem -LiteralPath (Split-Path $ShimPath -Parent) -File |
        Where-Object { $_.Name.StartsWith("$shimName.", [StringComparison]::OrdinalIgnoreCase) }
    if ($altShims) {
        $info.Alternatives = (@($info.Source) + ($altShims | ForEach-Object { $_.Extension.Remove(0, 1) } | Select-Object -Unique)) -join ' '
    }
    $info.IsGlobal = $ShimPath.StartsWith((shimdir $true))
    # the command is gone if the app was uninstalled without its shim; that is not an error
    $info.IsHidden = !((Get-CommandLiteral $info.Name).Path -eq $info.Path)
    [PSCustomObject]$info
}

function Get-ShimFile($ShimName, $Global) {
    '.shim', '.ps1' | ForEach-Object {
        $shimPath = Join-Path (shimdir $Global) "$ShimName$_"
        if (Test-Path -LiteralPath $shimPath) {
            return $shimPath
        }
    }
}
