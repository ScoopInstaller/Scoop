<#
.SYNOPSIS
    Check manifest for a newer version.
.DESCRIPTION
    Checks websites for newer versions using an (optional) regular expression defined in the manifest.
.PARAMETER App
    Manifest name to search.
    Placeholders are supported.
.PARAMETER Dir
    Where to search for manifest(s).
.PARAMETER Update
    Update given manifest
.PARAMETER ForceUpdate
    Update given manifest(s) even when there is no new version.
    Useful for hash updates.
.PARAMETER SkipUpdated
    Updated manifests will not be shown.
.PARAMETER Version
    Update manifest to specific version.
.PARAMETER ThrowError
    Throw error as exception instead of just printing it.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1
    Check all manifest inside default directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 -SkipUpdated
    Check all manifest inside default directory (list only outdated manifests).
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 -Update
    Check all manifests and update All outdated manifests.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP
    Check manifest APP.json inside default directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP -Update
    Check manifest APP.json and update, if there is newer version.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP -ForceUpdate
    Check manifest APP.json and update, even if there is no new version.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP -Update -Version VER
    Check manifest APP.json and update, using version VER
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP DIR
    Check manifest APP.json inside ./DIR directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 -Dir DIR
    Check all manifests inside ./DIR directory.
.EXAMPLE
    PS BUCKETROOT > .\bin\checkver.ps1 APP DIR -Update
    Check manifest APP.json inside ./DIR directory and update if there is newer version.
#>
param(
    [String] $App = '*',
    [ValidateScript( {
        if (!(Test-Path $_ -Type Container)) {
            throw "$_ is not a directory!"
        } else {
            $true
        }
    })]
    [String] $Dir,
    [Switch] $Update,
    [Switch] $ForceUpdate,
    [Switch] $SkipUpdated,
    [String] $Version = '',
    [Switch] $ThrowError
)

. "$PSScriptRoot\..\lib\core.ps1"
. "$PSScriptRoot\..\lib\autoupdate.ps1"
. "$PSScriptRoot\..\lib\manifest.ps1"
. "$PSScriptRoot\..\lib\buckets.ps1"
. "$PSScriptRoot\..\lib\json.ps1"
. "$PSScriptRoot\..\lib\versions.ps1"
. "$PSScriptRoot\..\lib\download.ps1"
. "$PSScriptRoot\..\lib\install.ps1" # 'test_version_chars'

if ($App -ne '*' -and (Test-Path $App -PathType Leaf)) {
    $Dir = Split-Path $App
    $files = Get-ChildItem $Dir -Filter (Split-Path $App -Leaf)
} elseif ($Dir) {
    $Dir = Convert-Path $Dir
    $files = Get-ManifestFiles $Dir "$App.json"
} else {
    throw "'-Dir' parameter required if '-App' is not a filepath!"
}

$GitHubToken = Get-GitHubToken

# don't use $Version with $App = '*'
if ($App -eq '*' -and $Version -ne '') {
    throw "Don't use '-Version' with '-App *'!"
}

# get apps to check
$Queue = @()
$json = ''
$files | ForEach-Object {
    $file = $_.FullName
    $json = parse_json $file
    if ($json.checkver) {
        $Queue += , @($_.BaseName, $json, $file)
    }
}

# clear any existing events
Get-Event | Remove-Event
Get-EventSubscriber | Unregister-Event

# start all downloads
$in_progress = 0
$Queue | ForEach-Object {
    $name, $json, $file = $_

    $substitutions = Get-VersionSubstitution $json.version # 'autoupdate.ps1'

    $wc = New-Object Net.Webclient
    if ($json.checkver.useragent) {
        $wc.Headers.Add('User-Agent', (substitute $json.checkver.useragent $substitutions))
    } else {
        $wc.Headers.Add('User-Agent', (Get-UserAgent))
    }

    # Not Specified
    $url = $json.homepage
    $regex = ''
    $jsonpath = ''
    $xpath = ''
    $replace = ''
    $prerelease = $false
    $repoApi = ''

    if ($json.checkver.url) {
        $url = $json.checkver.url
    }

    if ($json.checkver.re) {
        $regex = $json.checkver.re
    } elseif ($json.checkver.regex) {
        $regex = $json.checkver.regex
    }

    ## GitHub
    #
    # ```json
    # "homepage": "<valid-repository-url>",
    # "checkver": "github"
    # ```
    #
    # or
    #
    # ```json
    # "checkver": {
    #     "github": "<valid-repository-url-or-repository-api-url>"
    # }
    # ```
    #
    # 'github' also takes "<owner>/<repo>". 'prerelease': true reads the newest release marked as
    # prerelease, dating a channel tag such as 'nightly' and pinning it to its commit.
    if (($json.checkver -eq 'github') -or $json.checkver.github) {
        $githubUrlPattern = '^https://((www\.)?github\.com/[\w.-]+/[\w.-]+/?|api\.github\.com/repos/[\w.-]+/[\w.-]+/.+)$'

        $inputGithubUrl = $json.homepage
        $fieldUsed = 'homepage'
        if ($json.checkver.github) {
            $inputGithubUrl = $json.checkver.github
            $fieldUsed = 'checkver.github'
            if ($inputGithubUrl -match '^[\w.-]+/[\w.-]+$') {
                $inputGithubUrl = "https://github.com/$inputGithubUrl"
            }
        }

        if ($inputGithubUrl -notmatch $githubUrlPattern) {
            error "$name checkver expects $fieldUsed to be a valid GitHub repository URL"
            return
        }

        $prerelease = $json.checkver.prerelease -and $json.checkver.prerelease -eq 'true'

        $url = $inputGithubUrl.TrimEnd('/')
        $apiUrl = $url -replace '^https://(?:www\.)?github\.com/', 'https://api.github.com/repos/'
        # keep only the owner/repo pair: a suffix strip would break on a query or on a repository named 'releases'
        $repoApi = if ($apiUrl -match '^(https://api\.github\.com/repos/[\w.-]+/[\w.-]+)') { $Matches[1] } else { $apiUrl }
        if ($prerelease) {
            # the release date and commit a dated version needs come only from the API payload
            $url = if ($url -like 'https://api.github.com*') { $url -replace '/releases/latest$', '/releases' } else { "$repoApi/releases" }
        } elseif ($url -notlike 'https://api.github.com*') {
            $url = "$url/releases/latest"
        }

        if ($GitHubToken) {
            $url = $url -replace '//(www\.)?github\.com/', '//api.github.com/repos/'
            $wc.Headers.Add('Authorization', "token $GitHubToken")
        }

        # a prerelease tag carries letters ('1.2.3-beta1', '1.24.3b'), a stable one only digits
        $versionPattern = if ($prerelease) { '\d[\w.+-]*' } else { '[\d.-]+' }

        if ($url -like 'https://api.github.com*') {
            # Default jsonpath/regex in GitHub API mode
            if (-not $jsonpath -and -not $json.checkver.script -and -not $prerelease) {
                $jsonpath = '$.tag_name'
            }
            if (-not $regex) {
                $regex = "(?:v|V)?($versionPattern)"
            }
        } elseif (-not $regex) {
            # Default regex in GitHub HTML mode
            $regex = "/releases/tag/(?:v|V)?($versionPattern)"
        }
    }

    # GitLab
    if ($regex) {
        $gitlabRegex = $regex
    } else {
        $gitlabRegex = '/-/releases/(?:v|V)?([\d.]+)'
    }
    if ($json.checkver -eq 'gitlab') {
        if (!$json.homepage.StartsWith('https://gitlab.com/')) {
            error "$name checkver expects the homepage to be a GitLab repository"
        }
        $url = $json.checkver.gitlab.TrimEnd('/') + '/-/releases?format=atom'
        $regex = $gitlabRegex
    }
    if ($json.checkver.gitlab) {
        $url = $json.checkver.gitlab.TrimEnd('/') + '/-/releases?format=atom'
        $regex = $gitlabRegex
    }

    # SourceForge
    if ($regex) {
        $sourceforgeRegex = $regex
    } else {
        $sourceforgeRegex = '(?!\.)([\d.]+)(?<=\d)'
    }
    if ($json.checkver -eq 'sourceforge') {
        if ($json.homepage -match '//(sourceforge|sf)\.net/projects/(?<project>[^/]+)(/files/(?<path>[^/]+))?|//(?<project>[^.]+)\.(sourceforge\.(net|io)|sf\.net)') {
            $project = $Matches['project']
            $path = $Matches['path']
        } else {
            $project = strip_ext $name
        }
        $url = "https://sourceforge.net/projects/$project/rss"
        if ($path) {
            $url = $url + '?path=/' + $path.TrimStart('/')
        }
        $regex = "CDATA\[/$path/.*?$sourceforgeRegex.*?\]".Replace('//', '/')
    }
    if ($json.checkver.sourceforge) {
        if ($json.checkver.sourceforge -is [System.String] -and $json.checkver.sourceforge -match '(?<project>[\w-]*)(/(?<path>.*))?') {
            $project = $Matches['project']
            $path = $Matches['path']
        } else {
            $project = $json.checkver.sourceforge.project
            $path = $json.checkver.sourceforge.path
        }
        $url = "https://sourceforge.net/projects/$project/rss"
        if ($path) {
            $url = $url + '?path=/' + $path.TrimStart('/')
        }
        $regex = "CDATA\[/$path/.*?$sourceforgeRegex.*?\]".Replace('//', '/')
    }

    if ($json.checkver.jp) {
        $jsonpath = $json.checkver.jp
    }
    if ($json.checkver.jsonpath) {
        $jsonpath = $json.checkver.jsonpath
    }
    if ($json.checkver.xpath) {
        $xpath = $json.checkver.xpath
    }

    if ($json.checkver.replace -is [System.String]) { # If `checkver` is [System.String], it has a method called `Replace`
        $replace = $json.checkver.replace
    }

    if (!$jsonpath -and !$regex -and !$xpath) {
        $regex = $json.checkver
    }

    $reverse = $json.checkver.reverse -and $json.checkver.reverse -eq 'true'

    $url = substitute $url $substitutions

    $state = New-Object psobject @{
        app        = $name
        file       = $file
        url        = $url
        regex      = $regex
        json       = $json
        jsonpath   = $jsonpath
        xpath      = $xpath
        prerelease = $prerelease
        repoApi    = $repoApi
        reverse    = $reverse
        replace    = $replace
    }

    get_config PRIVATE_HOSTS | Where-Object { $_ -ne $null -and $url -match $_.match } | ForEach-Object {
        (ConvertFrom-StringData -StringData $_.Headers).GetEnumerator() | ForEach-Object {
            $wc.Headers[$_.Key] = $_.Value
        }
    }

    $wc.Headers.Add('Referer', (strip_filename $url))
    Register-ObjectEvent $wc downloadDataCompleted -ErrorAction Stop | Out-Null
    $wc.DownloadDataAsync($url, $state)
    $in_progress++
}

function next($er) {
    Write-Host "$App`: " -NoNewline
    Write-Host $er -ForegroundColor DarkRed
}

# wait for all to complete
while ($in_progress -gt 0) {
    $ev = Wait-Event
    Remove-Event $ev.SourceIdentifier
    $in_progress--

    $state = $ev.SourceEventArgs.UserState
    $result = $ev.SourceEventArgs.Result
    $app = $state.app
    $file = $state.file
    $json = $state.json
    $url = $state.url
    $regexp = $state.regex
    $jsonpath = $state.jsonpath
    $xpath = $state.xpath
    $script = $json.checkver.script
    $reverse = $state.reverse
    $replace = $state.replace
    $expected_ver = $json.version
    $ver = $Version

    $matchesHashtable = @{}

    if (!$ver) {
        if (!$regexp -and $replace) {
            next "'replace' requires 're' or 'regex'"
            continue
        }
        $err = $ev.SourceEventArgs.Error
        if ($err) {
            if (!$script) {
                next "$($err.message)`r`nURL $url is not valid"
                continue
            } else {
                # Run script despite URL download failure
                Write-Host "$($err.message)`r`nURL $url is not valid. Falling back to checkver.script ..."
            }
        }

        $page = $null
        $source = $url

        if ($url -and !$err) {
            $page = Get-TextFromBytes $result $wc
        }

        if ($script) {
            $page = Invoke-Command ([scriptblock]::Create($script -join "`r`n"))
            $source = 'the output of script'
        }

        if ($null -eq $page) {
            next "couldn't retrieve content from $source"
            continue
        }

        if ($state.prerelease -and -not $script -and -not $jsonpath) {
            try {
                # -ForEach over the parsed list: PowerShell 5.1 hands an array back as one item
                $release = $page | ConvertFrom-Json | ForEach-Object { $_ } | Where-Object { $_.prerelease } | Select-Object -First 1
                # a channel release can sit past the first page, so keep the caller's page size and walk on
                $base = $state.url -replace '\?.*$', ''
                $query = if ($state.url -match '\?(?<query>.*)$') { $Matches.query } else { '' }
                $params = @($query -split '&' | Where-Object { $_ -and $_ -notmatch '^page=' })
                $nextPage = if ($query -match '(?:^|&)page=(?<page>\d+)') { [int]$Matches.page + 1 } else { 2 }
                for ($pageNo = $nextPage; $base -match '/releases$' -and !$release; $pageNo++) {
                    $pageQuery = (@($params) + "page=$pageNo") -join '&'
                    $batch = @(Get-GitHubApiContent "$base`?$pageQuery" | ConvertFrom-Json | ForEach-Object { $_ })
                    if (!$batch) { break }
                    $release = $batch | Where-Object { $_.prerelease } | Select-Object -First 1
                }
                if (!$release) {
                    next "no release is marked prerelease at $url"
                    continue
                }
                $page = [string]$release.tag_name
                if ($page -notmatch '^[vV]?\d') {
                    $commit = [string]$release.target_commitish
                    if ($commit -notmatch '^[0-9a-fA-F]{7,40}$') {
                        # the tag names the built commit; a branch name would follow later commits
                        $commit = (Get-GitHubApiContent "$($state.repoApi)/commits/$([Uri]::EscapeDataString([string]$release.tag_name))" | ConvertFrom-Json).sha
                    }
                    $date = ($release.updated_at -as [datetime]).ToUniversalTime().ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
                    $page = if ($commit.Length -ge 7) { "$date-$($commit.Substring(0, 7).ToLowerInvariant())" } else { $date }
                }
            } catch {
                next "couldn't read the prereleases at $url`: $($_.Exception.Message)"
                continue
            }
        }

        if ($jsonpath) {
            # Return only a single value if regex is absent
            $noregex = [String]::IsNullOrEmpty($regexp)
            # If reverse is ON and regex is ON,
            # Then reverse would have no effect because regex handles reverse
            # on its own
            # So in this case we have to disable reverse
            $ver = json_path $page $jsonpath $null ($reverse -and $noregex) $noregex
            if (!$ver) {
                $ver = json_path_legacy $page $jsonpath
            }
            if (!$ver) {
                next "couldn't find '$jsonpath' in $source"
                continue
            }
        }

        if ($xpath) {
            $xml = [xml]$page
            # Find all `significant namespace declarations` from the XML file
            $nsList = $xml.SelectNodes("//namespace::*[not(. = ../../namespace::*)]")
            # Then add them into the NamespaceManager
            $nsmgr = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
            $nsList | ForEach-Object {
                if ($_.LocalName -eq 'xmlns') {
                    $nsmgr.AddNamespace('ns', $_.Value)
                    $xpath = $xpath -replace '/([^:/]+)((?=/)|(?=$))', '/ns:$1'
                } else {
                    $nsmgr.AddNamespace($_.LocalName, $_.Value)
                }
            }
            # Getting version from XML, using XPath
            $ver = $xml.SelectSingleNode($xpath, $nsmgr).'#text'
            if (!$ver) {
                next "couldn't find '$($xpath -replace 'ns:', '')' in $source"
                continue
            }
        }

        if ($jsonpath -and $regexp) {
            $page = $ver
            $ver = ''
        }

        if ($xpath -and $regexp) {
            $page = $ver
            $ver = ''
        }

        if ($regexp) {
            $re = New-Object System.Text.RegularExpressions.Regex($regexp)
            if ($reverse) {
                $match = $re.Matches($page) | Select-Object -Last 1
            } else {
                $match = $re.Matches($page) | Select-Object -First 1
            }

            if ($match -and $match.Success) {
                $re.GetGroupNames() | ForEach-Object { $matchesHashtable.Add($_, $match.Groups[$_].Value) }
                $ver = $matchesHashtable['1']
                if ($replace) {
                    $ver = $re.Replace($match.Value, $replace)
                }
                if (!$ver) {
                    $ver = $matchesHashtable['version']
                }
            } else {
                next "couldn't match '$regexp' in $source"
                continue
            }
        }

        if (!$ver) {
            next "couldn't find new version in $source"
            continue
        }
    }

    # Don't let an invalid version reach the manifest
    if (!(test_version_chars $ver)) {
        next "invalid version '$ver'"
        continue
    }

    # Skip actual only if versions are same and there is no -f
    if (($ver -eq $expected_ver) -and !$ForceUpdate -and $SkipUpdated) { continue }

    Write-Host "$app`: " -NoNewline

    # version hasn't changed (step over if forced update)
    if ($ver -eq $expected_ver -and !$ForceUpdate) {
        Write-Host $ver -ForegroundColor DarkGreen
        continue
    }

    Write-Host $ver -ForegroundColor DarkRed -NoNewline
    Write-Host " (scoop version is $expected_ver)" -NoNewline
    $update_available = ([Scoop.VersionComparer]::Compare($ver, $expected_ver, (Get-UpdateNightlySetting))) -ne 0

    if ($json.autoupdate -and $update_available) {
        Write-Host ' autoupdate available' -ForegroundColor Cyan
    } else {
        Write-Host ''
    }

    # forcing an update implies updating, right?
    if ($ForceUpdate) { $Update = $true }

    if ($Update -and $json.autoupdate) {
        if ($ForceUpdate) {
            Write-Host 'Forcing autoupdate!' -ForegroundColor DarkMagenta
        }
        try {
            Invoke-AutoUpdate $app $file $json $ver $matchesHashtable # 'autoupdate.ps1'
        } catch {
            if ($ThrowError) {
                throw $_
            } else {
                error $_.Exception.Message
            }
        }
    }
}
