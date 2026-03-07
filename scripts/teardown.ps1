# Teardown Azure Resources
# Usage: pwsh ./teardown.ps1 <resourceGroup>
param(
    [string]$ResourceGroup = "paai-rg-dev"
)

az group delete --name $ResourceGroup --yes --no-wait
