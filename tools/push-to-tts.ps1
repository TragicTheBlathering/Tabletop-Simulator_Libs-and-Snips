<#
.SYNOPSIS
    Builds a mod's scripts and sends them to the table open in Tabletop Simulator.

.DESCRIPTION
    Joins every file the mod asks for with require("...") and <Include src="..."/>,
    puts the result into the open table, then restarts the table (like Save & Play).
    It does not save the game: do that in TTS when you are happy with the result.

    Needs TTS 2.0, open on a table, with Settings > Other > AI Assistant Access on.
    It uses the tts.exe that TTS installs for itself. Nothing else is needed.

    WHICH FILES ARE SENT
    The starting files, in scripts\.tts\objects. These are the same files, with the same
    names, that the VS Code extension TTS Tools (Community Fork) uses:
        Global.lua            Global.xml
        Name.a1b2c3.lua       Name.a1b2c3.xml      (a1b2c3 is the object's GUID)

    HOW FILES ARE FOUND (the same rules as TTS Tools)
        require("cards/deal")          scripts\cards\deal.lua
        require("debug/dprint")        _libs\debug\dprint.lua
        <Include src="ui/menu" />      scripts\ui\menu.xml
    Paths start from the mod's scripts folder, then from _libs, so the mod's own file wins
    if both have one. require("_libs/debug/dprint") works too.
    A .lua file wins over a .ttslua file. A folder can be asked for if it holds index.lua.
    An <Include> goes first on its line. Inside an included file, <Include> paths start
    from that file's own folder instead.

.PARAMETER Mod
    The mod's folder, or the scripts folder inside it.

.PARAMETER BuildOnly
    Build and check the files without sending them. The result goes in the TEMP folder.

.PARAMETER Force
    Send even if the open table looks like it belongs to a different mod.

.EXAMPLE
    .\push-to-tts.ps1 D:\Projects\TabletopSimulator\MyMod
#>
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Mod,
    [switch]$BuildOnly,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$utf8 = New-Object Text.UTF8Encoding $false
$warnings = New-Object Collections.Generic.List[string]

function Stop-Push([string]$message) { throw (New-Object InvalidOperationException $message) }
function Read-Source([string]$path) { [IO.File]::ReadAllText($path).Replace("`r`n", "`n") }
function Get-LineNumber([string]$text, [int]$index) { $text.Substring(0, $index).Split("`n").Length }
function Get-ShortPath([string]$path) {
    if ($path.StartsWith($root + '\', 'OrdinalIgnoreCase')) { $path.Substring($root.Length + 1) } else { $path }
}

# ---------------------------------------------------------------- finding files

function Find-File([string[]]$patterns, [string[]]$folders) {
    foreach ($folder in $folders) {
        foreach ($pattern in $patterns) {
            $path = [IO.Path]::GetFullPath($folder + '\' + $pattern.Replace('/', '\').TrimStart('\'))
            if ([IO.File]::Exists($path)) { return $path }
        }
    }
}

function Stop-Missing([string]$name, [string]$from, [int]$line, [string[]]$folders, [string]$hint) {
    $looked = ($folders | ForEach-Object { "    $_" }) -join "`n"
    Stop-Push "$(Get-ShortPath $from), line ${line}: can't find `"$name`". Looked in:`n$looked$hint"
}

# ---------------------------------------------------------------- Lua

# Comments and other strings are matched first, so a require inside one is ignored.
$string = '"(?:\\.|[^"\\\n])*"|''(?:\\.|[^''\\\n])*''|\[(?<{0}>=*)\[[\s\S]*?\]\k<{0}>\]'
$requirePattern = [regex]('--\[(?<c>=*)\[[\s\S]*?\]\k<c>\]|--[^\n]*' +
    '|(?<![\w:])(?<!(?<!\.)\.)require\s*(?:\(\s*(?<name>' + ($string -f 'a') + ')\s*\)|(?<name>' + ($string -f 'b') + '))' +
    '|' + ($string -f 's'))

function Get-Requires([string]$text) {
    if ($text -match '(?m)\A(?:--[^\n]*\n|\n)*-- Bundled by luabundle \{') { return }   # already built
    foreach ($match in $requirePattern.Matches($text)) {
        if ($match.Groups['name'].Success) {
            $name = $match.Groups['name'].Value -replace '^(["'']|\[=*\[)|(["'']|\]=*\])$', ''
            [pscustomobject]@{ Name = $name; Line = Get-LineNumber $text $match.Index }
        }
    }
}

function Add-Modules([string]$path, [string]$text, $modules) {
    foreach ($request in @(Get-Requires $text)) {
        if ($modules.Contains($request.Name)) { continue }
        $file = $request.Name.Replace('.', '\')
        $found = Find-File @("$file.lua", "$file\index.lua", "$file.ttslua", "$file\index.ttslua") $searchFolders
        if (-not $found) { Stop-Missing $request.Name $path $request.Line $searchFolders }
        foreach ($other in $modules.Keys) {
            if ($modules[$other].Path -eq $found) {
                $warnings.Add("$(Get-ShortPath $found) is asked for as both `"$other`" and `"$($request.Name)`", so it loads twice. Use one spelling.")
            }
        }
        $source = Read-Source $found
        $modules[$request.Name] = @{ Path = $found; Text = $source }
        Add-Modules $found $source $modules
    }
}

$loader = @'
local __bundle_require, __bundle_loaded, __bundle_register, __bundle_modules = (function()
	local loading, modules, loaded = {}, {}, {}
	local function register(name, body)
		if not modules[name] then modules[name] = body end
	end
	local function load(name)
		local module = loaded[name]
		if module == loading then return nil end
		if module then return module end
		if not modules[name] then error('require: "' .. tostring(name) .. '" was not included in this script') end
		loaded[name] = loading
		module = modules[name](load, loaded, register, modules)
		loaded[name] = module
		return module
	end
	return load, loaded, register, modules
end)()
'@.Replace("`r`n", "`n")

# The first line and the __bundle_ names follow the luabundle format, so that TTS and
# the VS Code extension can still show the starting file instead of the built script.
function Build-Lua([string]$path) {
    $text = Read-Source $path
    if (-not $text.Trim()) { return @{ Script = ''; Map = @(); Modules = @{} } }
    $modules = New-Object Collections.Specialized.OrderedDictionary ([StringComparer]::Ordinal)
    Add-Modules $path $text $modules
    $out = New-Object Text.StringBuilder
    $map = New-Object Collections.Generic.List[object]
    [void]$out.Append("-- Bundled by luabundle {`"version`":`"1.6.0`"}`n$marker$modName`n$loader`n")
    $line = $out.ToString().Split("`n").Length
    $parts = @(@{ Name = '__root'; Path = $path; Text = $text }) +
        @($modules.Keys | ForEach-Object { @{ Name = $_; Path = $modules[$_].Path; Text = $modules[$_].Text } })
    foreach ($part in $parts) {
        $name = $part.Name.Replace('\', '\\').Replace('"', '\"')
        [void]$out.Append("__bundle_register(`"$name`", function(require, _LOADED, __bundle_register, __bundle_modules)`n$($part.Text)`nend)`n")
        $length = $part.Text.Split("`n").Length
        $map.Add(@{ First = $line + 1; Last = $line + $length; Path = $part.Path })
        $line += $length + 2
    }
    [void]$out.Append('return __bundle_require("__root")')
    @{ Script = $out.ToString(); Map = $map; Modules = $modules }
}

# ---------------------------------------------------------------- XML

$includePattern = [regex]'(?im)^(?<indent>[\t ]*)<Include src=(["''])(?<name>.+)\1\s*/>|<!--[\s\S]*?-->|(?<bad><Include\b)'

# $folders is where this file's includes are looked for. $used holds the files already
# included by the same <Include> of the starting file: TTS Tools allows each only once.
function Build-Xml([string]$path, [string[]]$folders, [string[]]$parents, $used) {
    $text = Read-Source $path
    $out = New-Object Text.StringBuilder
    $from = 0
    foreach ($match in $includePattern.Matches($text)) {
        $where = "$(Get-ShortPath $path), line $(Get-LineNumber $text $match.Index)"
        if ($match.Value.StartsWith('<!--')) {
            if ($match.Value -match '(?im)^[\t ]*<Include src=') {
                Stop-Push "${where}: there is an <Include> inside this comment, and TTS Tools would still use it. Comment it out on its own line, like <!-- <Include ... /> -->"
            }
            continue
        }
        if ($match.Groups['bad'].Success) {
            Stop-Push "${where}: put each <Include> first on its own line, written exactly like <Include src=`"folder/file`" />"
        }
        $name = $match.Groups['name'].Value
        $file = if ($name -like '*.xml') { $name } else { "$name.xml" }
        $found = Find-File @($file) $folders
        if (-not $found) {
            $hint = ''
            if ($parents -and (Find-File @($file) $searchFolders)) {
                $hint = "`n  Inside an included file, paths start from that file's own folder."
            }
            Stop-Missing $name $path (Get-LineNumber $text $match.Index) $folders $hint
        }
        if (($parents + $path) -contains $found) { Stop-Push "${where}: `"$name`" includes itself, directly or through another file." }
        if (-not $parents) { $used = New-Object Collections.Generic.HashSet[string] }
        if (-not $used.Add($found.ToLowerInvariant())) {
            Stop-Push "${where}: `"$name`" has already been included by the same <Include> in the starting file. TTS Tools doesn't allow that."
        }
        $note = "<!-- include $name -->"
        $inner = "$note`n$(Build-Xml $found @(Split-Path $found) ($parents + $path) $used)`n$note"
        [void]$out.Append($text.Substring($from, $match.Index - $from))
        [void]$out.Append(($inner -replace '(?m)^(?=[^\n])', $match.Groups['indent'].Value))
        $from = $match.Index + $match.Length
    }
    [void]$out.Append($text.Substring($from))
    $out.ToString()
}

# ---------------------------------------------------------------- talking to TTS

function Invoke-Tts([string[]]$arguments) {
    $raw = (& $tts --timeout 30 --json @arguments) -join "`n"
    try { $reply = $raw | ConvertFrom-Json } catch { Stop-Push "TTS gave an answer this script can't read: $raw" }
    if ($reply.error) { Stop-Push "TTS: $($reply.error.message)" }
    if ($reply.results) { $reply.results } else { $reply.result }
}

# Starting tts.exe takes over a second, so commands are sent in groups.
function Invoke-TtsBatch($commands, [string[]]$options) {
    $file = Join-Path $work 'commands.json'
    for ($i = 0; $i -lt $commands.Count; $i += 20) {
        $group = @($commands | Select-Object -Skip $i -First 20)
        [IO.File]::WriteAllText($file, (ConvertTo-Json $group -Depth 5), $utf8)
        $replies = @(Invoke-Tts (@('--expect-table', $status.tableId, 'batch', '--args-file', $file) + $options))
        $replies
        if (-not $options -and ($replies | Where-Object { $_.error })) { return }
    }
}

# A new table's Global script holds only comments and empty functions.
function Test-Blank([string]$script) {
    $code = $script -replace '--\[(=*)\[[\s\S]*?\]\1\]', '' -replace '--[^\n]*', ''
    ($code -replace 'function\s+\w+\s*\(\s*\)\s*end', '').Trim() -eq ''
}

function Test-SameMod([string]$gameScript, $global) {
    if ($gameScript -match ('(?m)^' + [regex]::Escape($marker) + '(.*)$')) { return $Matches[1].Trim() -eq $modName }
    if (Test-Blank $gameScript) { return $true }
    # Sent by TTS Tools: look for one of this mod's own files in it.
    foreach ($name in $global.Modules.Keys) {
        if ($global.Modules[$name].Path.StartsWith($scripts + '\', 'OrdinalIgnoreCase') -and
            $gameScript.Contains("__bundle_register(`"$name`"")) { return $true }
    }
    $false
}

function Get-ErrorSource($data) {
    $build = $builds[[string]$data.guid]
    if ($build -and $build.Lua -and $data.error -match ':\((\d+),') {
        $line = [int]$Matches[1]
        foreach ($part in $build.Lua.Map) {
            if ($line -ge $part.First -and $line -le $part.Last) {
                return "$(Get-ShortPath $part.Path), line $($line - $part.First + 1): "
            }
        }
    }
}

# ---------------------------------------------------------------- main

$oldEncoding = [Console]::OutputEncoding
$work = $null
$exitCode = 0
try {
    if (-not (Test-Path -LiteralPath $Mod -PathType Container)) { Stop-Push "There is no folder called $Mod" }
    $scripts = (Resolve-Path -LiteralPath $Mod).ProviderPath.TrimEnd('\')
    if (Test-Path -LiteralPath "$scripts\scripts" -PathType Container) { $scripts += '\scripts' }
    $modFolder = if ((Split-Path $scripts -Leaf) -eq 'scripts') { Split-Path $scripts } else { $scripts }
    $modName = Split-Path $modFolder -Leaf
    $marker = '-- Built by push-to-tts from: '

    $root = $modFolder
    while ($root -and -not (Test-Path -LiteralPath (Join-Path $root '_libs') -PathType Container)) { $root = Split-Path $root }
    if (-not $root) { Stop-Push "Can't find a _libs folder next to $modFolder, or in any folder above it." }
    $root = $root.TrimEnd('\')
    $searchFolders = @($scripts, "$root\_libs", $root)

    $builds = [ordered]@{}
    $objects = "$scripts\.tts\objects"
    if (-not (Test-Path -LiteralPath "$objects\Global.lua")) { Stop-Push "There is no Global.lua in $objects" }
    foreach ($file in Get-ChildItem -LiteralPath $objects -File) {
        if ($file.Name -notmatch '^(?:(?<name>Global)|(?<name>.+)\.(?<guid>[0-9a-zA-Z]{6}))\.(?<type>lua|xml)$') {
            if ($file.Name -match '\.(lua|ttslua|xml)$') {
                $warnings.Add("$(Get-ShortPath $file.FullName) was not sent. Its name must be like Name.a1b2c3.lua or Name.a1b2c3.xml")
            }
            continue
        }
        $guid = if ($Matches.guid) { $Matches.guid } else { '-1' }
        $type = if ($Matches.type -eq 'xml') { 'Xml' } else { 'Lua' }
        if (-not $builds.Contains($guid)) { $builds[$guid] = @{ Name = $Matches.name; Guid = $guid } }
        if ($builds[$guid]["${type}File"]) {
            Stop-Push "Two $type files for the same script:`n    $(Get-ShortPath $builds[$guid]["${type}File"])`n    $(Get-ShortPath $file.FullName)`nIf the object was renamed in TTS, delete the file with the old name."
        }
        $builds[$guid]["${type}File"] = $file.FullName
    }

    foreach ($build in $builds.Values) {
        if ($build.LuaFile) { $build.Lua = Build-Lua $build.LuaFile }
        if ($build.XmlFile) { $build.Xml = Build-Xml $build.XmlFile $searchFolders @() }
    }
    $warnings | Select-Object -Unique | ForEach-Object { Write-Host "Warning: $_" -ForegroundColor Yellow }

    # Built files only ever go in the TEMP folder, never in a repo.
    $work = Join-Path ([IO.Path]::GetTempPath()) $(if ($BuildOnly) { "push-to-tts\$modName" } else { 'push-to-tts-' + [guid]::NewGuid() })
    if ($BuildOnly -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse }
    [void](New-Item -ItemType Directory -Path $work -Force)
    if ($BuildOnly) {
        foreach ($build in $builds.Values) {
            $base = Join-Path $work $(if ($build.Guid -eq '-1') { 'Global' } else { "$($build.Name).$($build.Guid)" })
            if ($build.Lua) { [IO.File]::WriteAllText("$base.lua", $build.Lua.Script, $utf8) }
            if ($build.XmlFile) { [IO.File]::WriteAllText("$base.xml", $build.Xml, $utf8) }
        }
        Write-Host "Built $($builds.Count) script(s), not sent. They are in $work"
        return
    }

    $tts = Join-Path $env:USERPROFILE '.tts\tts.exe'
    if (-not (Test-Path -LiteralPath $tts)) { Stop-Push "Can't find $tts. Open TTS 2.0 once and it will be created." }
    [Console]::OutputEncoding = $utf8
    $status = Invoke-Tts @('status')
    if (-not $status.ready) { Stop-Push "TTS isn't ready ($($status.phase)). Open a table first." }

    # Check every script before changing any of them.
    $commands = @($builds.Values | ForEach-Object { @{ command = 'scripts.get'; arguments = @{ guid = $_.Guid } } })
    $replies = @(Invoke-TtsBatch $commands @('--continue-on-error'))
    $n = 0
    foreach ($build in $builds.Values) {
        $reply = $replies[$n++]
        if ($reply.error.code -eq 'object_not_found') {
            $file = if ($build.LuaFile) { $build.LuaFile } else { $build.XmlFile }
            Stop-Push "$(Get-ShortPath $file): nothing on the open table has the GUID $($build.Guid). Nothing was sent."
        }
        if (-not $reply.result) { Stop-Push "TTS: $($reply.error.message) Nothing was sent." }
        $build.Game = $reply.result
    }
    if (-not $Force -and -not (Test-SameMod $builds['-1'].Game.script $builds['-1'].Lua)) {
        Stop-Push "The open table's Global script doesn't look like $modName, so nothing was sent.`nIf it is the right table, run this again with -Force."
    }

    $commands = @(foreach ($build in $builds.Values) {
        $new = @{ guid = $build.Guid; revision = $build.Game.revision }
        if ($build.Lua) { $new.script = $build.Lua.Script }
        if ($build.XmlFile) { $new.ui = $build.Xml }
        elseif (([string]$build.Game.ui -replace '<!--[\s\S]*?-->', '').Trim()) {
            Write-Host "Note: $($build.Name) has a UI in the game but no XML file here, so its UI was left alone." -ForegroundColor Yellow
        }
        @{ command = 'scripts.set'; arguments = $new }
    })
    $commands += @{ command = 'events.read'; arguments = @{ limit = 1 } }
    $commands += @{ command = 'scripts.reload'; arguments = @{} }
    $replies = @(Invoke-TtsBatch $commands @())
    $failed = $replies | Where-Object { $_.error } | Select-Object -First 1
    if ($failed) { Stop-Push "TTS stopped part way: $($failed.error.message)`nThe table was not restarted. Fix the problem and run this again." }
    $cursor = $replies[-2].result.latestCursor
    [void](Invoke-Tts @('wait', 'table-changed', '--after-table', $status.tableId, '--seconds', '25'))
    Write-Host "Sent $($builds.Count) script(s) from $modName to TTS. The game hasn't been saved." -ForegroundColor Green

    # Show what the scripts print, and any errors, while the table starts up.
    Start-Sleep -Milliseconds 1500
    foreach ($entry in (Invoke-Tts @('events', '--after', "$cursor", '--types', 'lua.print', 'lua.error')).events) {
        if ($entry.type -eq 'lua.error') {
            Write-Host "Lua error: $(Get-ErrorSource $entry.data)$($entry.data.error)" -ForegroundColor Red
            $exitCode = 1
        }
        else { Write-Host "  $($entry.data.message)" }
    }
}
catch [InvalidOperationException] {
    Write-Host $_.Exception.Message -ForegroundColor Red
    $exitCode = 1
}
finally {
    [Console]::OutputEncoding = $oldEncoding
    if ($work -and -not $BuildOnly -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse }
}
exit $exitCode
