/*
  Logic App Standard Module
  ==========================
  Deploys a Logic App Standard (WS1) site with its dedicated Workflow Standard App Service Plan.
  Hosts a single stateful workflow "collect-and-transform" that:
    1. Receives an HTTP request with a validated JSON body ({ source, payload })
    2. POSTs the body to the Function App transform endpoint
    3. Parses and returns the enriched response, or surfaces a structured error
*/

@description('Azure region for the Logic App and its plan.')
param location string

@description('Name of the Logic App Standard site resource.')
param logicAppName string

@description('Full URL of the Function App transform endpoint (e.g. https://<funcName>.azurewebsites.net/api/transform).')
param functionAppTransformUrl string

@description('Storage account connection string used by the Logic App Standard runtime for state, leases, and content share.')
@secure()
param storageConnectionString string

@description('Application Insights instrumentation key for distributed tracing of workflow executions.')
param appInsightsInstrumentationKey string

// Logic App Standard requires a dedicated Workflow Standard App Service Plan
var planName = '${logicAppName}-plan'

resource logicAppPlan 'Microsoft.Web/serverfarms@2022-09-01' = {
  name: planName
  location: location
  sku: {
    name: 'WS1'
    tier: 'WorkflowStandard'
  }
  kind: 'functionapp'
}

resource logicApp 'Microsoft.Web/sites@2022-09-01' = {
  name: logicAppName
  location: location
  kind: 'functionapp,workflowapp'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    serverFarmId: logicAppPlan.id
    siteConfig: {
      appSettings: [
        // Logic App Standard runtime identity
        { name: 'APP_KIND',                                     value: 'workflowapp' }
        // Storage (key-based — required by Logic App Standard runtime)
        { name: 'AzureWebJobsStorage',                          value: storageConnectionString }
        { name: 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING',     value: storageConnectionString }
        { name: 'WEBSITE_CONTENTSHARE',                         value: logicAppName }
        // Runtime version
        { name: 'FUNCTIONS_EXTENSION_VERSION',                  value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME',                     value: 'node' }
        { name: 'WEBSITE_NODE_DEFAULT_VERSION',                  value: '~18' }
        // Observability
        { name: 'APPINSIGHTS_INSTRUMENTATIONKEY',               value: appInsightsInstrumentationKey }
        // Workflow management API — needed for callback URL retrieval and portal UX
        { name: 'WORKFLOWS_SUBSCRIPTION_ID',                    value: subscription().subscriptionId }
        { name: 'WORKFLOWS_RESOURCE_GROUP_NAME',                value: resourceGroup().name }
        { name: 'WORKFLOWS_LOCATION_NAME',                      value: location }
      ]
    }
  }
}

// Stateful workflow: collect-and-transform
// Inline definition — receives data, calls the transform Function, returns enriched result
resource collectAndTransformWorkflow 'Microsoft.Web/sites/workflows@2022-09-01' = {
  parent: logicApp
  name: 'collect-and-transform'
  properties: {
    files: {
      'workflow.json': {
        definition: {
          '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
          contentVersion: '1.0.0.0'
          parameters: {}
          triggers: {
            HTTP_Request: {
              type: 'Request'
              kind: 'Http'
              inputs: {
                schema: {
                  type: 'object'
                  required: [ 'source', 'payload' ]
                  properties: {
                    source: {
                      type: 'string'
                      description: 'Identifier of the source system sending data'
                    }
                    payload: {
                      type: 'object'
                      description: 'Raw data payload to be collected and transformed'
                    }
                  }
                }
              }
            }
          }
          actions: {
            Transform_Payload: {
              type: 'Http'
              runAfter: {}
              inputs: {
                method: 'POST'
                uri: functionAppTransformUrl
                headers: {
                  'Content-Type': 'application/json'
                }
                body: '@triggerBody()'
              }
            }
            Check_Transform_Status: {
              type: 'If'
              runAfter: {
                Transform_Payload: [ 'Succeeded' ]
              }
              expression: {
                and: [
                  {
                    equals: [ '@outputs(\'Transform_Payload\')[\'statusCode\']', 200 ]
                  }
                ]
              }
              actions: {
                Parse_Transform_Response: {
                  type: 'ParseJson'
                  runAfter: {}
                  inputs: {
                    content: '@body(\'Transform_Payload\')'
                    schema: {
                      type: 'object'
                      properties: {
                        source: { type: 'string' }
                        payload: { type: 'object' }
                        processedAt: { type: 'string' }
                        version: { type: 'string' }
                        status: { type: 'string' }
                        blobPath: { type: 'string' }
                      }
                    }
                  }
                }
                Return_Success: {
                  type: 'Response'
                  kind: 'Http'
                  runAfter: {
                    Parse_Transform_Response: [ 'Succeeded' ]
                  }
                  inputs: {
                    statusCode: 200
                    body: '@body(\'Parse_Transform_Response\')'
                    headers: { 'Content-Type': 'application/json' }
                  }
                }
              }
              else: {
                actions: {
                  Return_Transform_Error: {
                    type: 'Response'
                    kind: 'Http'
                    runAfter: {}
                    inputs: {
                      statusCode: 502
                      body: {
                        error: 'Transform step failed'
                        statusCode: '@outputs(\'Transform_Payload\')[\'statusCode\']'
                        details: '@body(\'Transform_Payload\')'
                      }
                      headers: { 'Content-Type': 'application/json' }
                    }
                  }
                }
              }
            }
            Return_Request_Error: {
              type: 'Response'
              kind: 'Http'
              runAfter: {
                Transform_Payload: [ 'Failed', 'TimedOut' ]
              }
              inputs: {
                statusCode: 500
                body: {
                  error: 'Failed to reach transform service'
                  details: '@result(\'Transform_Payload\')'
                }
                headers: { 'Content-Type': 'application/json' }
              }
            }
          }
          outputs: {}
        }
        kind: 'Stateful'
      }
    }
  }
}

@description('Name of the deployed Logic App Standard site.')
output logicAppName string = logicApp.name

@description('Principal ID of the Logic App system-assigned managed identity.')
output logicAppPrincipalId string = logicApp.identity.principalId

@description('Resource ID of the Logic App Standard site.')
output logicAppResourceId string = logicApp.id
