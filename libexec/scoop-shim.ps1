# Usage: scoop shim <subcommand> [<shim_name>...] [options] [other_args]
# Summary: Manipulate Scoop shims
# Help: Available subcommands: add, rm, list, info, alter, update.
#
# To add a custom shim, use the 'add' subcommand:
#
#     scoop shim add <shim_name> <command_path> [[--|--%] <args>...]
#
# To remove shims, use the 'rm' subcommand: (CAUTION: this could remove shims added by an app manifest)
#
#     scoop shim rm <shim_name> [<shim_name>...]
#
# To list all shims or matching shims, use the 'list' subcommand:
#
#     scoop shim list [<regex_pattern>...]
#
# To show a shim's information, use the 'info' subcommand:
#
#     scoop shim info <shim_name> [-v]
#
# To alternate a shim's target source, use the 'alter' subcommand:
#
#     scoop shim alter <shim_name>
#
# To update the shim bodies, use the 'update' subcommand:
#
#     scoop shim update [<shim_name>...]
#
# Options:
#   -g, --global       Manipulate global shim(s)
#   -v, --verbose      Show the body capability and the resolved values (works only for "info")
#
# HINT: The FIRST terminator token ('--' or PowerShell '--%'), if any, is treated as the option
# terminator and will NOT be included; everything after it is passed to the shim.
# So if you want to pass arguments like '-g' or '--global' to the shim, put them after a '--' or '--%'.
# Examples:
#     POSIX-style:    scoop shim add myapp 'D:\path\myapp.exe' '--' myapp_args --global
#     PowerShell:     scoop shim add myapp D:\path\myapp.exe --% myapp_args --global
# Notes:
#   - In PowerShell, '--' should be quoted to avoid parsing.
#   - '--%' disables PowerShell parsing of the remainder; pass literals as needed.

param($SubCommand)

. "$PSScriptRoot\..\lib\getopt.ps1"
. "$PSScriptRoot\..\lib\shim.ps1" # for shim functions
. "$PSScriptRoot\..\lib\system.ps1" # 'Add-Path' (indirectly)

if ($SubCommand -notin @('add', 'rm', 'list', 'info', 'alter', 'update')) {
    if (!$SubCommand) {
        error '<subcommand> missing'
    } else {
        error "'$SubCommand' is not one of available subcommands: add, rm, list, info, alter, update"
    }
    my_usage
    exit 1
}

$opt, $other, $err = getopt $Args 'gv' 'global', 'verbose'
if ($err) { error "scoop shim: $err"; exit 1 }

$global = $opt.g -or $opt.global
$verbose = $opt.v -or $opt.verbose

if ($SubCommand -notin @('list', 'update') -and $other.Length -eq 0) {
    error "<shim_name> must be specified for subcommand '$SubCommand'"
    my_usage
    exit 1
}

if (-not (Get-FormatData ScoopShims)) {
    Update-FormatData "$PSScriptRoot\..\supporting\formats\ScoopTypes.Format.ps1xml"
}

$localShimDir = shimdir $false
$globalShimDir = shimdir $true

switch ($SubCommand) {
    'update' {
        Update-ShimInstance -Instance $other -Global $global
    }
    'add' {
        if ($other.Length -lt 2 -or $other[1] -eq '') {
            error "<command_path> must be specified for subcommand 'add'"
            my_usage
            exit 1
        }
        $shimName = $other[0]
        $commandPath = $other[1]
        if ($other.Length -gt 2) {
            $commandArgs = $other[2..($other.Length - 1)]
        }
        if ($commandPath -notmatch '[\\/]') {
            $shortPath = $commandPath
            $source = Get-ShimFile $shortPath $global
            $commandPath = Get-ShimTarget $source
            if ($commandPath) {
                if ($source.EndsWith('.shim')) {
                    if (!$commandArgs) {
                        $commandArgs = (Read-ShimFile $source).Arguments
                    }
                    # the alias serves the same app, but a line this body cannot read would reach it as written
                    $features = @((Get-ShimFeatures (Get-ShimTemplate)).Features)
                    $sourceEnv = @((Read-ShimFile $source).Env)
                    $commandEnv = @($sourceEnv | Where-Object { !(Get-ShimEnvUnresolved $_ $features) })
                    if ($commandEnv.Count -lt $sourceEnv.Count) {
                        warn "'$shimName' cannot carry every setting of '$shortPath': this shim body lacks a feature they need."
                    }
                }
            } else {
                $exCommand = Get-CommandLiteral $shortPath
                if ($exCommand -and $exCommand.CommandType -eq 'Application') {
                    $commandPath = $exCommand.Path
                } # TODO - add support for more command types: Alias, Cmdlet, ExternalScript, Filter, Function, Script, and Workflow
            }
        }
        if ($commandPath -and (Test-Path -LiteralPath $commandPath)) {
            Write-Host "Adding $(if ($global) { 'global' } else { 'local' }) shim $([char]0x1b)[36m$shimName$([char]0x1b)[0m..."
            New-Shim $commandPath $global $shimName $commandArgs $commandEnv
        } else {
            error "Command path does not exist: $([char]0x1b)[36m$($other[1])$([char]0x1b)[31m"
            exit 3
        }
    }
    'rm' {
        $failed = @()
        $other | ForEach-Object {
            if (Get-ShimFile $_ $global) {
                Remove-Shim $_ (shimdir $global)
            } else {
                $failed += $_
            }
        }
        if ($failed) {
            $failed | ForEach-Object {
                error "$(if ($global) { 'Global' } else { 'Local' }) shim not found: $([char]0x1b)[36m$_$([char]0x1b)[31m"
            }
            exit 3
        }
    }
    'list' {
        $other = @($other) -ne '*'
        # Validate all given patterns before matching.
        $other | ForEach-Object {
            try {
                $pattern = $_
                [void][Regex]::New($pattern)
            } catch {
                error "Invalid pattern: $([char]0x1b)[35m$pattern$([char]0x1b)[31m"
                exit 1
            }
        }
        $pattern = $other -join '|'
        $shims = @()
        if (!$global) {
            $shims += Get-ChildItem -Path $localShimDir -Recurse -Include '*.shim', '*.ps1' |
                Where-Object { !$pattern -or ($_.BaseName -match $pattern) } |
                Select-Object -ExpandProperty FullName
        }
        if (Test-Path $globalShimDir) {
            $shims += Get-ChildItem -Path $globalShimDir -Recurse -Include '*.shim', '*.ps1' |
                Where-Object { !$pattern -or ($_.BaseName -match $pattern) } |
                Select-Object -ExpandProperty FullName
        }
        $shims.ForEach({ Get-ShimInfo $_ }) | Add-Member -TypeName 'ScoopShims' -PassThru
    }
    'info' {
        $shimName = $other[0]
        $shimPath = Get-ShimFile $shimName $global
        if ($shimPath) {
            Get-ShimInfo $shimPath -Detailed:$verbose
        } else {
            error "$(if ($global) { 'Global' } else { 'Local' }) shim not found: $([char]0x1b)[36m$shimName$([char]0x1b)[31m"
            if (Get-ShimFile $shimName (!$global)) {
                Write-Host "But a $(if ($global) { 'local' } else { 'global' }) shim exists, run 'scoop shim info $shimName$(if (!$global) { ' --global' })' to show its info."
                exit 2
            }
            exit 3
        }
    }
    'alter' {
        $shimName = $other[0]
        $shimPath = Get-ShimFile $shimName $global
        if ($shimPath) {
            $shimInfo = Get-ShimInfo $shimPath
            if ($null -eq $shimInfo.Alternatives) {
                error "No alternatives of $([char]0x1b)[36m$shimName$([char]0x1b)[31m found."
                exit 2
            }
            $shimInfo.Alternatives = $shimInfo.Alternatives.Split(' ')
            [System.Management.Automation.Host.ChoiceDescription[]]$altApps = 1..$shimInfo.Alternatives.Length | ForEach-Object {
                New-Object System.Management.Automation.Host.ChoiceDescription "&$($_)`b$($shimInfo.Alternatives[$_ - 1])", "Sets '$shimName' shim from $($shimInfo.Alternatives[$_ - 1])."
            }
            $selected = $Host.UI.PromptForChoice("Alternatives of '$shimName' command", "Please choose one that provides '$shimName' as default:", $altApps, 0)
            if ($selected -eq 0) {
                Write-Host "$([char]0x1b)[36m$shimName$([char]0x1b)[0m is already from $([char]0x1b)[33m$($shimInfo.Source)$([char]0x1b)[0m, nothing changed."
            } else {
                $newApp = $shimInfo.Alternatives[$selected]
                Write-Host "Use $([char]0x1b)[36m$shimName$([char]0x1b)[0m from $([char]0x1b)[33m$newApp$([char]0x1b)[0m as default... " -NoNewline
                $pathNoExt = strip_ext $shimPath
                '', '.shim', '.cmd', '.ps1' | ForEach-Object {
                    $oldShimPath = "$pathNoExt$_"
                    $newShimPath = "$oldShimPath.$newApp"
                    if (Test-Path -LiteralPath $oldShimPath -PathType Leaf) {
                        Rename-Item -LiteralPath $oldShimPath -NewName "$oldShimPath.$($shimInfo.Source)" -Force
                        if (Test-Path -LiteralPath $newShimPath -PathType Leaf) {
                            Rename-Item -LiteralPath $newShimPath -NewName $oldShimPath -Force
                        }
                    }
                }
                Write-Host 'Done.'
            }
        } else {
            error "$(if ($global) { 'Global' } else { 'Local' }) shim not found: $([char]0x1b)[36m$shimName$([char]0x1b)[31m"
            if (Get-ShimFile $shimName (!$global)) {
                Write-Host "But a $(if ($global) { 'local' } else { 'global' }) shim exists, run 'scoop shim alter $shimName$(if (!$global) { ' --global' })' to alternate its source."
                exit 2
            }
            exit 3
        }
    }
}

exit 0
