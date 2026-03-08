# Deploy Performance Analyzer
# Prerequisite: azure-shared-infra AND apim-data-collector must be deployed first.
#
# Usage:
#   pwsh ./deploy.ps1 [-ResourceGroup <rg>] [-Location <location>] [-Env <env>] [-Prefix <prefix>]
param(
    [string]$ResourceGroup      = "paai-rg-dev",
    [string]$Location           = "westeurope",
    [string]$Env                = "dev",
    [string]$Prefix             = "paai",
    [string]$StorageAccountName = "paaistsdev"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Write-Host "==> Creating resource group '$ResourceGroup' (no-op if it already exists)..."
az group create --name $ResourceGroup --location $Location | Out-Null

# --- Validate that shared infrastructure is already deployed ---
Write-Host "==> Validating shared infrastructure in '$ResourceGroup'..."
$sharedChecks = @(
    @{ name = "$Prefix-apim-$Env"; type = "Microsoft.ApiManagement/service";              display = "APIM" },
    @{ name = "$Prefix-appi-$Env"; type = "Microsoft.Insights/components";                display = "Application Insights" },
    @{ name = "$Prefix-law-$Env";  type = "Microsoft.OperationalInsights/workspaces";     display = "Log Analytics" }
)
foreach ($check in $sharedChecks) {
    az resource show --resource-group $ResourceGroup --name $check.name --resource-type $check.type --query name -o tsv --only-show-errors 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "$($check.display) '$($check.name)' not found in '$ResourceGroup'. Deploy azure-shared-infra first: pwsh <azure-shared-infra>/scripts/deploy.ps1"
    }
}
Write-Host "==> Shared infrastructure validated."

# --- Bicep deployment ---
Write-Host "==> Deploying Bicep template..."
$templateFile = Join-Path $PSScriptRoot "../infra/main.bicep"
$deployJson = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file $templateFile `
    --parameters "env=$Env" "prefix=$Prefix" "storageAccountName=$StorageAccountName" `
    --query "properties.outputs" `
    --output json `
    --only-show-errors
if ($LASTEXITCODE -ne 0) { throw "Bicep deployment failed (exit $LASTEXITCODE). Check the Azure Portal for deployment details." }

$deployOutput = $deployJson | ConvertFrom-Json
if (-not $deployOutput -or -not $deployOutput.PSObject.Properties['functionAppName']) {
    throw "Deployment returned no outputs. Raw response: $deployJson"
}

$funcName           = $deployOutput.functionAppName.value
$storageAccountName = $deployOutput.storageAccountName.value

Write-Host "==> Deployed: FuncApp=$funcName  Storage=$storageAccountName"

# --- Publish Function App code (Python, Linux Consumption) ---
Write-Host "==> Publishing Function App code (analyze)..."
$funcAppSrcPath = (Resolve-Path (Join-Path $PSScriptRoot "../src/functionapp")).Path
Push-Location $funcAppSrcPath
func azure functionapp publish $funcName --python 2>&1 | Tee-Object -Variable funcPublishOutput | Select-String -Pattern 'Deployment successful|ERROR|error' | ForEach-Object { Write-Host $_ }
Pop-Location
if ($LASTEXITCODE -ne 0) { throw "Function App publish failed (exit $LASTEXITCODE)." }
Write-Host "==> Function App published."

Write-Host ""
Write-Host "=== Performance Analyzer deployment complete ==="
Write-Host "Function App : $funcName"
Write-Host "The analyzer runs every hour, queries Log Analytics, and writes reports to the 'analysis' blob container."