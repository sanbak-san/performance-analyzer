import os
from azure.identity import DefaultAzureCredential
from azure.monitor.query import LogsQueryClient
import pandas as pd

# Set up credentials and client
credential = DefaultAzureCredential()
client = LogsQueryClient(credential)

# Replace with your Log Analytics workspace ID
LOG_ANALYTICS_WORKSPACE_ID = os.environ.get('LOG_ANALYTICS_WORKSPACE_ID', 'replace-with-workspace-id')

# Example Kusto query for APIM performance
query = """
AzureDiagnostics
| where ResourceType == "APIMService"
| summarize count() by bin(TimeGenerated, 1h)
"""

response = client.query_workspace(
    workspace_id=LOG_ANALYTICS_WORKSPACE_ID,
    query=query,
    timespan=None
)

if response.status == 'Success':
    df = pd.DataFrame([row for row in response.tables[0].rows], columns=[col.name for col in response.tables[0].columns])
    print(df.head())
else:
    print(f"Query failed: {response.status}")
