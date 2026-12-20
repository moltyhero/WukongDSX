$ErrorActionPreference = 'Stop'

$projectPath = Join-Path $PSScriptRoot 'bridge\WukongDSX.Bridge.csproj'
$publishPath = Join-Path $PSScriptRoot 'bridge\bin\Release\net8.0\win-x64\publish'
$modPath = Join-Path $PSScriptRoot 'WukongDSX'
$publishedBridge = Join-Path $publishPath 'WukongDSX.Bridge.exe'

& dotnet publish $projectPath --configuration Release --runtime win-x64 `
    -p:SelfContained=false -p:PublishSingleFile=true -o $publishPath
if ($LASTEXITCODE -ne 0) {
    throw "Bridge publish failed with exit code $LASTEXITCODE."
}
if (-not (Test-Path -LiteralPath $publishedBridge -PathType Leaf)) {
    throw "Published bridge executable not found: $publishedBridge"
}

Copy-Item -LiteralPath $publishedBridge `
    -Destination (Join-Path $modPath 'WukongDSX.Bridge.exe') -Force
Write-Host "Built mod package. Copy '$modPath' into the game's UE4SS Mods folder."
