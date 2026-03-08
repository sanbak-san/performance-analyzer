/*
  Role Assignments Module — Performance Analyzer
  ===============================================
  Grants managed identity access for the AI analysis pipeline.

  Assignments:
    - Function App (analyze)  Log Analytics:    Reader              (query telemetry for analysis)
    - Function App (analyze)  App Insights:     Monitoring Reader   (query_resource() classic tables)
    - Function App (analyze)  OpenAI:           Cognitive Services User (call GPT with managed identity)
    - Function App (analyze)  Storage:          Blob Data Contributor (write analysis reports to blob)
*/

@description('Name of the Log Analytics workspace.')
param logAnalyticsName string

@description('Name of the Storage Account.')
param storageAccountName string

@description('Name of the Application Insights component.')
param appInsightsName string

@description('Name of the Azure OpenAI resource.')
param openaiName string

@description('Principal ID of the Function App (analyze) managed identity.')
param functionAppPrincipalId string

@description('Resource ID of the Function App (analyze). Used for deterministic GUID names.')
param functionAppResourceId string

// ---------------------------------------------------------------------------
// Existing resource references
// ---------------------------------------------------------------------------

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2021-06-01' existing = {
  name: logAnalyticsName
}

resource storageAccount 'Microsoft.Storage/storageAccounts@2022-09-01' existing = {
  name: storageAccountName
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

resource openai 'Microsoft.CognitiveServices/accounts@2023-05-01' existing = {
  name: openaiName
}

// ---------------------------------------------------------------------------
// Function App (analyze): Log Analytics Reader
// Allows the analyzer function to query trace data via the Logs Query API.
// ---------------------------------------------------------------------------

resource funcLogAnalyticsReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionAppResourceId, logAnalytics.id, 'log-analytics-reader')
  scope: logAnalytics
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '73c42c96-874c-492b-b04d-ab87d138a893')
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------------------
// Function App (analyze): Monitoring Reader on Application Insights
// Required for query_resource() to query classic App Insights tables.
// ---------------------------------------------------------------------------

resource funcAppInsightsMonitoringReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionAppResourceId, appInsights.id, 'monitoring-reader')
  scope: appInsights
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '43d0d8ad-25c7-4714-9337-8ba259a9fe05')
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------------------
// Function App (analyze): Cognitive Services User on Azure OpenAI
// Minimum permission needed to call Azure OpenAI with a managed identity token.
// ---------------------------------------------------------------------------

resource funcOpenaiUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionAppResourceId, openai.id, 'cognitive-services-user')
  scope: openai
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'a97b65f3-24c7-4388-baec-2e87135dc908')
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------------------
// Function App (analyze): Storage Blob Data Contributor
// Allows the analyzer function to write analysis reports to the analysis container.
// ---------------------------------------------------------------------------

resource funcStorageBlobContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionAppResourceId, storageAccount.id, 'storage-blob-data-contributor')
  scope: storageAccount
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}